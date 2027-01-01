package com.yahorzabotsin.openvpnclientgate.core.servers

import android.content.Context
import com.yahorzabotsin.openvpnclientgate.core.net.PreferencesServerWaitStore
import com.yahorzabotsin.openvpnclientgate.core.net.ServerWait
import com.yahorzabotsin.openvpnclientgate.core.net.addServerWait
import com.yahorzabotsin.openvpnclientgate.core.settings.LanguageOption
import com.yahorzabotsin.openvpnclientgate.core.settings.ServerSource
import com.yahorzabotsin.openvpnclientgate.core.settings.UserSettings
import com.yahorzabotsin.openvpnclientgate.core.settings.UserSettingsStore
import com.yahorzabotsin.openvpnclientgate.core.ui.main.DefaultMainSelectionInteractor
import java.io.File
import java.io.IOException
import org.junit.Rule
import kotlinx.coroutines.withTimeout
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.async
import kotlinx.coroutines.CoroutineStart
import com.yahorzabotsin.openvpnclientgate.vpn.VpnConnectionStateProvider
import com.yahorzabotsin.openvpnclientgate.vpn.ConnectionState
import com.yahorzabotsin.openvpnclientgate.core.ui.serverlist.ServerListViewModel
import com.yahorzabotsin.openvpnclientgate.core.ui.serverlist.ServerListEffect
import com.yahorzabotsin.openvpnclientgate.core.ui.serverlist.ServerListAction
import com.yahorzabotsin.openvpnclientgate.core.ui.serverlist.DefaultServerListLogger
import com.yahorzabotsin.openvpnclientgate.core.ui.about.MainDispatcherRule
import kotlinx.coroutines.runBlocking
import okhttp3.OkHttpClient
import okhttp3.ResponseBody
import okhttp3.ResponseBody.Companion.toResponseBody
import okhttp3.mockwebserver.MockResponse
import okhttp3.mockwebserver.MockWebServer
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import retrofit2.Retrofit
import retrofit2.converter.gson.GsonConverterFactory

/** VPN Gate standing in for a server that asks to wait, without becoming the chosen source. */
@RunWith(RobolectricTestRunner::class)
class StandInSourceTest {

    private val server = MockWebServer()
    private val context: Context = RuntimeEnvironment.getApplication()
    private var now = 1_900_000_000_000L
    private lateinit var repository: ServersV2Repository

    @get:Rule
    val mainDispatcher = MainDispatcherRule()

    private val disconnected = object : VpnConnectionStateProvider {
        override val state = MutableStateFlow(ConnectionState.DISCONNECTED)
        override fun isConnected() = false
    }

    private var vpnGateCalls = 0
    private var vpnGateDown = false
    private var vpnGate = newVpnGate()

    private fun newVpnGate() = ServerRepository(object : VpnServersApi {
        override suspend fun getServers(url: String): ResponseBody {
            vpnGateCalls++
            if (vpnGateDown) throw IOException("down")
            val row = "name,192.0.2.1,1,10,100,Japan,JP,1,1,1,1,log,op,msg,config"
            return "*vpn_servers\n#HostName\n$row\n".toResponseBody()
        }
    })

    @Before
    fun setUp() {
        clear()
        server.start()
        UserSettingsStore.save(context, UserSettings(language = LanguageOption.ENGLISH))
        startProcess()
    }

    @After
    fun tearDown() {
        server.shutdown()
        clear()
    }

    private fun clear() {
        listOf(
            "user_settings", "server_cache", "servers_v2_cache", "vpn_selection_prefs", "server_wait"
        ).forEach {
            context.getSharedPreferences(it, Context.MODE_PRIVATE).edit().clear().commit()
        }
        context.cacheDir.listFiles()?.forEach { it.deleteRecursively() }
    }

    /** New objects over what is stored on the device. */
    private fun startProcess() {
        val wait = ServerWait(server.url("/"), PreferencesServerWaitStore(context)) { now }
        repository = ServersV2Repository(
            Retrofit.Builder()
                .baseUrl(server.url("/"))
                .client(OkHttpClient.Builder().addServerWait(wait).build())
                .addConverterFactory(GsonConverterFactory.create())
                .build()
                .create(ServersV2Api::class.java)
        )
    }

    private fun sync(cacheOnly: Boolean = false) = runBlocking {
        DefaultServerSelectionSyncCoordinator(
            context,
            vpnGate,
            SelectedCountryServerSync(context, vpnGate),
            DefaultServersV2SyncCoordinator(repository)
        ).sync(forceRefresh = true, cacheOnly = cacheOnly)
    }

    private fun refusal(status: Int, retryAfter: String?) =
        MockResponse().setResponseCode(status)
            .apply { if (retryAfter != null) setHeader("Retry-After", retryAfter) }

    private fun countries() = MockResponse().setBody(COUNTRY_JSON)

    private fun chosen() = UserSettingsStore.load(context).serverSource

    private fun shown() = UserSettingsStore.shownSource(context)

    /** Runs [check] on a clean device for both statuses, with and without `Retry-After`. */
    private fun forEachRefusal(check: (MockResponse) -> Unit) {
        for (status in listOf(429, 503)) {
            for (retryAfter in listOf("120", null)) {
                clear()
                UserSettingsStore.save(context, UserSettings(language = LanguageOption.ENGLISH))
                startProcess()
                check(refusal(status, retryAfter))
            }
        }
    }

    @Test
    fun `a stored list stays and nothing stands in`() = forEachRefusal { refused ->
        server.enqueue(countries())
        sync()
        context.getSharedPreferences("servers_v2_cache", Context.MODE_PRIVATE).edit().clear().commit()
        server.enqueue(refused)

        assertEquals(emptyList<Server>(), sync())

        assertEquals(ServerSource.DEFAULT_V2, chosen())
        assertEquals(ServerSource.DEFAULT_V2, shown())
    }

    @Test
    fun `a list stored only in another language lets VPN Gate stand in`() =
        forEachRefusal { refused ->
            server.enqueue(countries())
            sync()
            UserSettingsStore.save(context, UserSettings(language = LanguageOption.RUSSIAN))
            server.enqueue(refused)

            val servers = sync()

            assertEquals(listOf("192.0.2.1"), servers.map { it.ip })
            assertEquals(ServerSource.DEFAULT_V2, chosen())
            assertEquals(ServerSource.VPNGATE, shown())
        }

    @Test
    fun `a sync answered by the stored list counts as a failed fetch`() {
        server.enqueue(countries())
        sync()
        assertEquals(0L, repository.listFetchFailures)
        server.enqueue(refusal(500, null))

        sync()

        assertEquals(1L, repository.listFetchFailures)
        assertEquals(ServerSource.DEFAULT_V2, chosen())
    }

    @Test
    fun `only a non-empty list the screens can read counts as stored`() = runBlocking {
        val coordinator = DefaultServersV2SyncCoordinator(repository)
        val current = File(context.cacheDir, "v2_countries_en.json")
        File(context.cacheDir, "v2_countries_ru.json").writeText(COUNTRY_JSON)
        assertEquals(false, coordinator.hasStoredList(context))
        for (unreadable in listOf("[]", "", "not json")) {
            current.writeText(unreadable)
            assertEquals(false, coordinator.hasStoredList(context))
        }
        current.writeText(COUNTRY_JSON)
        assertEquals(true, coordinator.hasStoredList(context))
    }

    @Test
    fun `the legacy list counts as stored and is what the screens then read`() = runBlocking {
        File(context.cacheDir, "v2_countries.json").writeText(COUNTRY_JSON)

        assertEquals(true, DefaultServersV2SyncCoordinator(repository).hasStoredList(context))

        val read = repository.getCountries(context, cacheOnly = true)
        assertEquals(listOf("JP"), read.map { it.code })
    }

    @Test
    fun `with nothing stored VPN Gate stands in and is not saved`() = forEachRefusal { refused ->
        server.enqueue(refused)

        val servers = sync()

        assertEquals(listOf("192.0.2.1"), servers.map { it.ip })
        assertEquals(ServerSource.DEFAULT_V2, chosen())
        assertEquals(ServerSource.VPNGATE, shown())
        runBlocking {
            val list = DefaultServerListInteractor(context, vpnGate, repository)
            assertEquals(false, list.isDefaultV2Source())
            assertEquals(listOf("192.0.2.1"), list.getServers(false, false).map { it.ip })
            val main = DefaultMainSelectionInteractor(context, vpnGate, repository)
            assertEquals("config", main.loadInitialSelection(cacheOnly = false)?.config)
        }
    }

    @Test
    fun `the server is asked again after the wait`() = forEachRefusal { refused ->
        server.enqueue(refused)
        sync()
        val sent = server.requestCount
        now += 59_000
        sync()
        assertEquals(sent, server.requestCount)
        assertEquals(ServerSource.VPNGATE, shown())

        now += 61_000
        server.enqueue(countries())
        sync()

        assertEquals(ServerSource.DEFAULT_V2, chosen())
        assertEquals(ServerSource.DEFAULT_V2, shown())
    }

    @Test
    fun `after a restart the wait holds and the stand-in is still shown`() =
        forEachRefusal { refused ->
            server.enqueue(refused)
            sync()
            val sent = server.requestCount

            startProcess()

            assertEquals(ServerSource.VPNGATE, shown())
            sync(cacheOnly = true)
            assertEquals(ServerSource.VPNGATE, shown())
            sync()
            assertEquals(sent, server.requestCount)
            assertEquals(ServerSource.DEFAULT_V2, chosen())
            assertEquals(ServerSource.VPNGATE, shown())
        }

    @Test
    fun `our server chosen by hand stays chosen`() = forEachRefusal { refused ->
        UserSettingsStore.saveServerSource(context, ServerSource.VPNGATE)
        sync()
        UserSettingsStore.saveServerSource(context, ServerSource.DEFAULT_V2)
        server.enqueue(refused)

        sync()

        assertEquals(ServerSource.DEFAULT_V2, chosen())
    }

    @Test
    fun `VPN Gate chosen by hand never asks our server`() {
        UserSettingsStore.saveServerSource(context, ServerSource.VPNGATE)

        sync()

        assertEquals(0, server.requestCount)
        assertEquals(ServerSource.VPNGATE, chosen())
    }

    @Test
    fun `a choice by hand ends the stand-in`() {
        server.enqueue(refusal(503, null))
        sync()

        UserSettingsStore.saveServerSource(context, ServerSource.DEFAULT_V2)

        assertEquals(ServerSource.DEFAULT_V2, shown())
    }

    @Test
    fun `a sync that does not ask the server leaves the stand-in`() {
        server.enqueue(refusal(503, null))
        sync()

        sync(cacheOnly = true)

        assertEquals(ServerSource.VPNGATE, shown())
    }

    @Test
    fun `a later failure that reaches neither keeps the stand-in`() {
        server.enqueue(refusal(429, "120"))
        sync()
        now += 121_000
        server.enqueue(refusal(500, null))
        vpnGateDown = true

        sync()

        assertEquals(ServerSource.DEFAULT_V2, chosen())
        assertEquals(ServerSource.VPNGATE, shown())
    }

    @Test
    fun `a cache-only success does not end the stand-in`() {
        server.enqueue(refusal(503, null))
        sync()
        File(context.cacheDir, "v2_countries_en.json").writeText("[]")

        sync(cacheOnly = true)

        assertEquals(ServerSource.VPNGATE, shown())
    }

    @Test
    fun `a server picked from stand-in rows after the server returned keeps its config`() {
        server.enqueue(refusal(503, null))
        sync()
        val screen = DefaultCountryServersInteractor(context, vpnGate, repository)
        val rows = runBlocking { screen.getServersForCountry("Japan", "JP", cacheOnly = false) }
        now += 61_000
        server.enqueue(countries())
        sync()

        val result = runBlocking { screen.resolveSelection("Japan", "JP", rows, rows.first()) }

        assertEquals("config", result.config)
    }

    @Test
    fun `a country tapped in a stand-in list after the server returned still opens`() {
        server.enqueue(refusal(503, null))
        sync()
        val list = ServerListViewModel(
            DefaultServerListInteractor(context, vpnGate, repository),
            disconnected,
            DefaultServerListLogger(),
            DefaultFavoritesCountryStore(context)
        )
        val loaded = runBlocking { withTimeout(10_000) { list.state.first { !it.isLoading } } }
        now += 61_000
        server.enqueue(countries())
        sync()

        val effect = runBlocking {
            val first = async(start = CoroutineStart.UNDISPATCHED) {
                list.effects.first { it !is ServerListEffect.FocusFirstItem }
            }
            list.onAction(ServerListAction.CountrySelected(loaded.countries.single().country))
            withTimeout(10_000) { first.await() }
        }

        assertEquals("config", (effect as ServerListEffect.FinishWithSelection).result.config)
    }

    @Test
    fun `a refresh asked by a screen during the stand-in reaches VPN Gate`() {
        server.enqueue(refusal(503, null))
        sync()
        val before = vpnGateCalls

        runBlocking { vpnGate.getServers(context, forceRefresh = true) }

        assertEquals(before + 1, vpnGateCalls)
    }

    @Test
    fun `any other failure saves VPN Gate as before`() {
        server.enqueue(refusal(500, null))

        sync()

        assertEquals(ServerSource.VPNGATE, chosen())
    }

    private companion object {
        const val COUNTRY_JSON = """[{"code":"JP","name":"Japan","serverCount":1}]"""
    }
}
