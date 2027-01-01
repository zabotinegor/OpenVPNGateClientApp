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

    private val vpnGate = ServerRepository(object : VpnServersApi {
        override suspend fun getServers(url: String): ResponseBody {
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
        UserSettingsStore.showStandInSource(false)
        listOf(
            "user_settings", "server_cache", "servers_v2_cache", "vpn_selection_prefs", "server_wait"
        ).forEach {
            context.getSharedPreferences(it, Context.MODE_PRIVATE).edit().clear().commit()
        }
        context.cacheDir.listFiles()?.forEach { it.deleteRecursively() }
    }

    /** New objects and no memory of a stand-in, over what is stored on the device. */
    private fun startProcess() {
        UserSettingsStore.showStandInSource(false)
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

    private fun countries() = MockResponse()
        .setBody("""[{"code":"JP","name":"Japan","serverCount":1}]""")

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
    fun `a list stored in another language keeps VPN Gate out`() = forEachRefusal { refused ->
        File(context.cacheDir, "v2_countries_ru.json").writeText("[]")
        server.enqueue(refused)

        assertEquals(emptyList<Server>(), sync())

        assertEquals(ServerSource.DEFAULT_V2, chosen())
        assertEquals(ServerSource.DEFAULT_V2, shown())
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
    fun `after a restart the wait holds and the chosen source is still ours`() =
        forEachRefusal { refused ->
            server.enqueue(refused)
            sync()
            val sent = server.requestCount

            startProcess()

            assertEquals(ServerSource.DEFAULT_V2, shown())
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
    fun `any other failure saves VPN Gate as before`() {
        server.enqueue(refusal(500, null))

        sync()

        assertEquals(ServerSource.VPNGATE, chosen())
    }
}
