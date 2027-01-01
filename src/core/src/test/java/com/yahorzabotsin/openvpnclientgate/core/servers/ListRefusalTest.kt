package com.yahorzabotsin.openvpnclientgate.core.servers

import android.content.Context
import com.yahorzabotsin.openvpnclientgate.core.di.withListCache
import com.yahorzabotsin.openvpnclientgate.core.net.InMemoryServerWaitStore
import com.yahorzabotsin.openvpnclientgate.core.net.ServerWait
import com.yahorzabotsin.openvpnclientgate.core.net.addServerWait
import com.yahorzabotsin.openvpnclientgate.core.settings.LanguageOption
import com.yahorzabotsin.openvpnclientgate.core.settings.ServerSource
import com.yahorzabotsin.openvpnclientgate.core.settings.UserSettings
import com.yahorzabotsin.openvpnclientgate.core.settings.UserSettingsStore
import java.io.File
import java.io.IOException
import kotlinx.coroutines.runBlocking
import okhttp3.OkHttpClient
import okhttp3.ResponseBody
import okhttp3.mockwebserver.MockResponse
import okhttp3.mockwebserver.MockWebServer
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import retrofit2.Retrofit
import retrofit2.converter.gson.GsonConverterFactory

/** The country list against a server that refuses, and the conditional requests for it. */
@RunWith(RobolectricTestRunner::class)
class ListRefusalTest {

    private val server = MockWebServer()
    private val context: Context = RuntimeEnvironment.getApplication()
    private var fallbackCalls = 0
    private lateinit var repository: ServersV2Repository

    @Before
    fun setUp() {
        clear()
        server.start()
        UserSettingsStore.save(
            context,
            UserSettings(language = LanguageOption.ENGLISH, serverSource = ServerSource.DEFAULT_V2)
        )
        val api = Retrofit.Builder()
            .baseUrl(server.url("/"))
            .client(
                OkHttpClient.Builder()
                    .addServerWait(ServerWait(server.url("/"), InMemoryServerWaitStore()))
                    .build()
                    .withListCache(context.cacheDir)
            )
            .addConverterFactory(GsonConverterFactory.create())
            .build()
            .create(ServersV2Api::class.java)
        repository = ServersV2Repository(api)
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

    private fun sync() = runBlocking {
        val vpnGate = ServerRepository(object : VpnServersApi {
            override suspend fun getServers(url: String): ResponseBody {
                fallbackCalls++
                throw IOException("no fallback in this test")
            }
        })
        DefaultServerSelectionSyncCoordinator(
            context,
            vpnGate,
            SelectedCountryServerSync(context, vpnGate),
            DefaultServersV2SyncCoordinator(repository)
        ).sync(forceRefresh = true, cacheOnly = false)
    }

    private fun countries() = MockResponse()
        .setHeader("Content-Type", "application/json")
        .setHeader("Cache-Control", "private, max-age=60")
        .setHeader("ETag", "\"v1\"")
        .setBody("""[{"code":"JP","name":"Japan","serverCount":1}]""")

    private fun refusal(status: Int) = MockResponse().setResponseCode(status)

    private fun servers() = MockResponse()
        .setHeader("Content-Type", "application/json")
        .setHeader("Cache-Control", "private, max-age=60")
        .setHeader("ETag", "\"s1\"")
        .setBody("""{"items":[],"total":0}""")

    private fun storedSource() = UserSettingsStore.load(context).serverSource

    @Test
    fun `a 429 with a stored list keeps it and does not fall back`() {
        server.enqueue(countries())
        server.enqueue(refusal(429))
        sync()

        sync()

        assertEquals(0, fallbackCalls)
        assertEquals(ServerSource.DEFAULT_V2, storedSource())
    }

    @Test
    fun `a forced sync during a wait keeps the source and sends nothing`() {
        server.enqueue(countries())
        server.enqueue(refusal(429))
        sync()
        sync()

        // What a tap on the source switch runs.
        sync()

        assertEquals(2, server.requestCount)
        assertEquals(0, fallbackCalls)
        assertEquals(ServerSource.DEFAULT_V2, storedSource())
    }

    @Test
    fun `a 429 with a list stored only in another language falls back and saves nothing`() {
        File(context.cacheDir, "v2_countries_ru.json")
            .writeText("""[{"code":"JP","name":"Japan","serverCount":1}]""")
        server.enqueue(refusal(429))

        runCatching { sync() }

        assertEquals(1, fallbackCalls)
        assertEquals(ServerSource.DEFAULT_V2, storedSource())
    }

    @Test
    fun `a 429 with nothing stored falls back as before`() {
        server.enqueue(refusal(429))

        runCatching { sync() }

        assertEquals(1, fallbackCalls)
    }

    @Test
    fun `any other failure without a list for this language falls back as before`() {
        File(context.cacheDir, "v2_countries_ru.json").writeText("[]")
        for (status in listOf(500, 502)) {
            server.enqueue(refusal(status))
            runCatching { sync() }
        }

        assertEquals(2, fallbackCalls)
    }

    @Test
    fun `a 429 with only a stored selection falls back as no screen can list countries`() {
        SelectedCountryStore.saveSelection(context, "Japan", listOf(selected(id = 7)))
        server.enqueue(refusal(429))

        runCatching { sync() }

        assertEquals(1, fallbackCalls)
        assertEquals(ServerSource.DEFAULT_V2, storedSource())
    }

    private fun selected(id: Int) = Server(
        lineIndex = 0, name = "s", city = "Tokyo", country = Country("Japan", "JP"), ping = 0,
        signalStrength = SignalStrength.WEAK, ip = "192.0.2.1", score = 0, speed = 0L,
        numVpnSessions = 0, uptime = 0L, totalUsers = 0L, totalTraffic = 0L, logType = "",
        operator = "", message = "", configData = "config", id = id
    )

    @Test
    fun `a server page is asked for with its validator`() = runBlocking {
        server.enqueue(servers())
        server.enqueue(MockResponse().setResponseCode(304).setHeader("ETag", "\"s1\""))

        repository.getServersPage(context, "JP", 0, 50, pagingSessionId = "one")
        repository.getServersPage(context, "JP", 0, 50, pagingSessionId = "two")

        assertNull(server.takeRequest().getHeader("If-None-Match"))
        assertEquals("\"s1\"", server.takeRequest().getHeader("If-None-Match"))
    }

    @Test
    fun `a stored list is asked for with its validator and used on 304`() = runBlocking {
        server.enqueue(countries())
        server.enqueue(MockResponse().setResponseCode(304).setHeader("ETag", "\"v1\""))

        val first = repository.getCountries(context, forceRefresh = true)
        val second = repository.getCountries(context, forceRefresh = true)

        assertEquals(first, second)
        assertNull(server.takeRequest().getHeader("If-None-Match"))
        assertEquals("\"v1\"", server.takeRequest().getHeader("If-None-Match"))
    }
}
