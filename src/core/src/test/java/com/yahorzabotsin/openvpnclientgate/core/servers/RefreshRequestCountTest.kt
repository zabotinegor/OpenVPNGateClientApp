package com.yahorzabotsin.openvpnclientgate.core.servers

import android.content.Context
import androidx.work.testing.TestListenableWorkerBuilder
import com.yahorzabotsin.openvpnclientgate.core.servers.refresh.ServerRefreshWorker
import com.yahorzabotsin.openvpnclientgate.core.servers.sse.SseServerEventsClient
import com.yahorzabotsin.openvpnclientgate.core.settings.LanguageOption
import com.yahorzabotsin.openvpnclientgate.core.settings.ServerSource
import com.yahorzabotsin.openvpnclientgate.core.settings.UserSettings
import com.yahorzabotsin.openvpnclientgate.core.settings.UserSettingsStore
import com.yahorzabotsin.openvpnclientgate.core.ui.splash.DefaultSplashServerPreloadInteractor
import java.io.IOException
import kotlinx.coroutines.runBlocking
import okhttp3.OkHttpClient
import okhttp3.ResponseBody
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import org.koin.core.context.startKoin
import org.koin.core.context.stopKoin
import org.koin.dsl.module
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment

/** How many requests one refresh of the lists makes, for each way a refresh starts. */
@RunWith(RobolectricTestRunner::class)
class RefreshRequestCountTest {

    private val context: Context = RuntimeEnvironment.getApplication()
    private val api = CountingApi()
    private val repository = ServersV2Repository(api)
    private val v2Sync = DefaultServersV2SyncCoordinator(repository)
    private val vpnGate = ServerRepository(object : VpnServersApi {
        override suspend fun getServers(url: String): ResponseBody = throw IOException("not used")
    })
    private val sync = DefaultServerSelectionSyncCoordinator(
        context, vpnGate, SelectedCountryServerSync(context, vpnGate), v2Sync
    )

    @Before
    fun setUp() {
        clear()
        useLanguage(LanguageOption.ENGLISH)
        SelectedCountryStore.saveSelection(
            context,
            "Japan",
            listOf(
                Server(
                    lineIndex = 0, name = "a", city = "", country = Country("Japan", "JP"), ping = 0,
                    signalStrength = SignalStrength.WEAK, ip = "192.0.2.1", score = 0, speed = 0,
                    numVpnSessions = 0, uptime = 0, totalUsers = 0, totalTraffic = 0, logType = "",
                    operator = "", message = "", configData = "config"
                )
            )
        )
    }

    @After
    fun tearDown() {
        runCatching { stopKoin() }
        clear()
    }

    @Test
    fun `a launch asks once across the splash and the main screen`() = runBlocking {
        DefaultSplashServerPreloadInteractor(sync, v2Sync, context).preloadServers(cacheOnly = false)
        sync.sync(forceRefresh = false, cacheOnly = false)

        assertRequests(countries = 1, servers = 1)
    }

    @Test
    fun `a launch with expired lists asks once`() = runBlocking {
        storeLists()
        expireStoredLists()

        sync.sync(forceRefresh = false, cacheOnly = false)

        assertRequests(countries = 1, servers = 1)
    }

    @Test
    fun `an opened event stream asks once`() = runBlocking {
        storeLists()

        SseServerEventsClient(OkHttpClient(), sync, sseUrlsProvider = { emptyList() }).refreshAfterOpen()

        assertRequests(countries = 1, servers = 1)
    }

    @Test
    fun `the background refresh asks once`() = runBlocking {
        storeLists()
        startKoin { modules(module { single<ServerSelectionSyncCoordinator> { sync } }) }

        TestListenableWorkerBuilder<ServerRefreshWorker>(context).build().doWork()

        assertRequests(countries = 1, servers = 1)
    }

    // The same call serves the servers-changed event, the delayed catch-up and a change of source.
    @Test
    fun `a forced refresh asks once`() = runBlocking {
        storeLists()

        sync.sync(forceRefresh = true, cacheOnly = false)

        assertRequests(countries = 1, servers = 1)
    }

    @Test
    fun `a refresh that clears the stored lists asks once`() = runBlocking {
        storeLists()

        sync.sync(forceRefresh = false, cacheOnly = false, clearCacheBeforeRefresh = true)

        assertRequests(countries = 1, servers = 1)
    }

    @Test
    fun `a refresh right after another one asks again`() = runBlocking {
        storeLists()

        sync.sync(forceRefresh = true, cacheOnly = false)
        sync.sync(forceRefresh = true, cacheOnly = false)

        assertRequests(countries = 2, servers = 2)
    }

    @Test
    fun `a language change between the two steps asks again in the new language`() = runBlocking {
        storeLists()
        api.onCountries = {
            api.onCountries = null
            useLanguage(LanguageOption.RUSSIAN)
        }

        sync.sync(forceRefresh = true, cacheOnly = false)

        assertEquals(listOf("en", "ru"), api.countryLocales)
        assertEquals("Japan-ru", SelectedCountryStore.getSelectedCountry(context))
    }

    @Test
    fun `a failed forced request with a stored list is not sent again`() = runBlocking {
        storeLists()
        api.failCountries = true

        sync.sync(forceRefresh = true, cacheOnly = false)

        assertRequests(countries = 1, servers = 1)
    }

    @Test
    fun `a failed request for an expired list is not sent again`() = runBlocking {
        storeLists()
        expireStoredLists()
        api.failCountries = true

        sync.sync(forceRefresh = false, cacheOnly = false)

        assertRequests(countries = 1, servers = 1)
    }

    @Test
    fun `a failed request without a stored list is not sent again`() = runBlocking {
        api.failCountries = true

        runCatching { sync.sync(forceRefresh = true, cacheOnly = false) }

        assertRequests(countries = 1, servers = 0)
    }

    /** Leaves both lists stored, as an earlier refresh does, and starts counting from zero. */
    private suspend fun storeLists() {
        sync.sync(forceRefresh = true, cacheOnly = false)
        api.countryLocales.clear()
        api.serverRequests = 0
    }

    private fun expireStoredLists() {
        val prefs = context.getSharedPreferences("servers_v2_cache", Context.MODE_PRIVATE)
        prefs.edit().apply { prefs.all.keys.forEach { putLong(it, 1L) } }.commit()
    }

    private fun useLanguage(language: LanguageOption) {
        UserSettingsStore.save(
            context,
            UserSettings(language = language, serverSource = ServerSource.DEFAULT_V2)
        )
    }

    private fun assertRequests(countries: Int, servers: Int) {
        assertEquals("country list requests", countries, api.countryLocales.size)
        assertEquals("server list requests", servers, api.serverRequests)
    }

    private fun clear() {
        listOf("user_settings", "server_cache", "servers_v2_cache", "vpn_selection_prefs").forEach {
            context.getSharedPreferences(it, Context.MODE_PRIVATE).edit().clear().commit()
        }
        context.cacheDir.listFiles()?.forEach { it.deleteRecursively() }
    }

    private class CountingApi : ServersV2Api {
        val countryLocales = mutableListOf<String>()
        var serverRequests = 0
        var failCountries = false
        var onCountries: (() -> Unit)? = null

        override suspend fun getCountries(locale: String): List<CountryV2> {
            countryLocales += locale
            onCountries?.invoke()
            if (failCountries) throw IOException("down")
            return listOf(CountryV2(code = "JP", name = "Japan-$locale", serverCount = 1))
        }

        override suspend fun getServers(
            locale: String,
            countryCode: String,
            isActive: Boolean,
            skip: Int,
            take: Int
        ): ServersPageResponse {
            serverRequests++
            return ServersPageResponse(
                items = listOf(
                    ServerV2(ip = "192.0.2.1", countryCode = "JP", countryName = "Japan", configData = "config")
                ),
                total = 1
            )
        }
    }
}
