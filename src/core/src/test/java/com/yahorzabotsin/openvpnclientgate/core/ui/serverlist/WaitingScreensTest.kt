package com.yahorzabotsin.openvpnclientgate.core.ui.serverlist

import android.content.Context
import com.yahorzabotsin.openvpnclientgate.core.R
import com.yahorzabotsin.openvpnclientgate.core.net.InMemoryServerWaitStore
import com.yahorzabotsin.openvpnclientgate.core.net.ServerWait
import com.yahorzabotsin.openvpnclientgate.core.net.addServerWait
import com.yahorzabotsin.openvpnclientgate.core.servers.DefaultCountryServersInteractor
import com.yahorzabotsin.openvpnclientgate.core.servers.DefaultFavoritesCountryStore
import com.yahorzabotsin.openvpnclientgate.core.servers.DefaultFavoritesServerStore
import com.yahorzabotsin.openvpnclientgate.core.servers.DefaultServerListInteractor
import com.yahorzabotsin.openvpnclientgate.core.servers.ServerRepository
import com.yahorzabotsin.openvpnclientgate.core.servers.ServersV2Api
import com.yahorzabotsin.openvpnclientgate.core.servers.ServersV2Repository
import com.yahorzabotsin.openvpnclientgate.core.servers.VpnServersApi
import com.yahorzabotsin.openvpnclientgate.core.settings.LanguageOption
import com.yahorzabotsin.openvpnclientgate.core.settings.ServerSource
import com.yahorzabotsin.openvpnclientgate.core.settings.UserSettings
import com.yahorzabotsin.openvpnclientgate.core.settings.UserSettingsStore
import com.yahorzabotsin.openvpnclientgate.core.ui.about.MainDispatcherRule
import com.yahorzabotsin.openvpnclientgate.core.ui.common.text.UiText
import com.yahorzabotsin.openvpnclientgate.vpn.ConnectionState
import com.yahorzabotsin.openvpnclientgate.vpn.VpnConnectionStateProvider
import java.io.IOException
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.flow.take
import kotlinx.coroutines.flow.toList
import kotlinx.coroutines.launch
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeout
import okhttp3.OkHttpClient
import okhttp3.ResponseBody
import okhttp3.mockwebserver.MockResponse
import okhttp3.mockwebserver.MockWebServer
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Before
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import retrofit2.Retrofit
import retrofit2.converter.gson.GsonConverterFactory

/** What a tap on a list shows while the server has asked to wait. */
@RunWith(RobolectricTestRunner::class)
class WaitingScreensTest {

    @get:Rule
    val mainDispatcher = MainDispatcherRule()

    private val server = MockWebServer()
    private val context: Context = RuntimeEnvironment.getApplication()
    private lateinit var repository: ServersV2Repository

    private val vpnGate = ServerRepository(object : VpnServersApi {
        override suspend fun getServers(url: String): ResponseBody = throw IOException("unused")
    })

    private val disconnected = object : VpnConnectionStateProvider {
        override val state = MutableStateFlow(ConnectionState.DISCONNECTED)
        override fun isConnected() = false
    }

    @Before
    fun setUp() {
        clear()
        server.start()
        UserSettingsStore.save(
            context,
            UserSettings(language = LanguageOption.ENGLISH, serverSource = ServerSource.DEFAULT_V2)
        )
        val client = OkHttpClient.Builder()
            .addServerWait(ServerWait(server.url("/"), InMemoryServerWaitStore()))
            .build()
        repository = ServersV2Repository(
            Retrofit.Builder()
                .baseUrl(server.url("/"))
                .client(client)
                .addConverterFactory(GsonConverterFactory.create())
                .build()
                .create(ServersV2Api::class.java)
        )
    }

    @After
    fun tearDown() {
        server.shutdown()
        clear()
    }

    private fun clear() {
        listOf("user_settings", "server_cache", "servers_v2_cache", "vpn_selection_prefs").forEach {
            context.getSharedPreferences(it, Context.MODE_PRIVATE).edit().clear().commit()
        }
        context.cacheDir.listFiles()?.forEach { it.deleteRecursively() }
    }

    /** Leaves the country list route waiting, after one stored answer when [stored]. */
    private fun startWait(stored: Boolean) = runBlocking {
        if (stored) {
            server.enqueue(
                MockResponse().setBody("""[{"code":"JP","name":"Japan","serverCount":1}]""")
            )
            repository.getCountries(context, forceRefresh = true)
        }
        server.enqueue(MockResponse().setResponseCode(429).setHeader("Retry-After", "600"))
        runCatching { repository.getCountries(context, forceRefresh = true) }
        // The cached copy is now too old to be used without asking.
        context.getSharedPreferences("servers_v2_cache", Context.MODE_PRIVATE).edit().clear().commit()
    }

    private fun countryList() = ServerListViewModel(
        DefaultServerListInteractor(context, vpnGate, repository),
        disconnected,
        DefaultServerListLogger(),
        DefaultFavoritesCountryStore(context)
    )

    private fun ServerListViewModel.loaded() = runBlocking {
        withTimeout(TIMEOUT_MS) { state.first { !it.isLoading } }
    }

    @Test
    fun `the country list shows the stored countries and sends nothing`() {
        startWait(stored = true)
        val before = server.requestCount

        val state = countryList().loaded()

        assertEquals(listOf("Japan"), state.countries.map { it.country.name })
        assertEquals(before, server.requestCount)
    }

    @Test
    fun `the country list with nothing stored stays empty as on any failed load`() {
        startWait(stored = false)
        val before = server.requestCount

        val state = countryList().loaded()

        assertEquals(emptyList<String>(), state.countries.map { it.country.name })
        assertEquals(before, server.requestCount)
    }

    @Test
    fun `opening a country with nothing stored shows the usual error`() {
        startWait(stored = false)
        openingJapanShowsTheError()
    }

    @Test
    fun `a wait on the server list itself shows the usual error`() {
        runBlocking {
            server.enqueue(
                MockResponse().setBody("""[{"code":"JP","name":"Japan","serverCount":1}]""")
            )
            repository.getCountries(context, forceRefresh = true)
            server.enqueue(MockResponse().setResponseCode(429).setHeader("Retry-After", "600"))
            runCatching { repository.getServersPage(context, "JP", 0, 50, pagingSessionId = "earlier") }
        }
        assertEquals(2, server.requestCount)
        openingJapanShowsTheError()
    }

    private fun openingJapanShowsTheError() = runBlocking {
        val before = server.requestCount
        val screen = CountryServersViewModel(
            DefaultCountryServersInteractor(context, vpnGate, repository),
            disconnected,
            DefaultCountryServersLogger(),
            DefaultFavoritesServerStore(context)
        )
        val effects = mutableListOf<CountryServersEffect>()
        val job = launch(start = CoroutineStart.UNDISPATCHED) {
            screen.effects.take(1).toList(effects)
        }

        screen.onAction(CountryServersAction.Initialize("Japan", "JP", 50))
        withTimeout(TIMEOUT_MS) { job.join() }

        assertEquals(
            CountryServersEffect.ShowSnackbar(UiText.Res(R.string.error_getting_servers)),
            effects.single()
        )
        assertEquals(before, server.requestCount)
    }

    private companion object {
        const val TIMEOUT_MS = 10_000L
    }
}
