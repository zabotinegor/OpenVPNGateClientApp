package com.yahorzabotsin.openvpnclientgate.core.net.device

import com.yahorzabotsin.openvpnclientgate.core.net.AppRequestSigner
import com.yahorzabotsin.openvpnclientgate.core.net.AppRequestSignerTest
import com.yahorzabotsin.openvpnclientgate.core.net.InMemoryServerWaitStore
import com.yahorzabotsin.openvpnclientgate.core.net.ServerClock
import com.yahorzabotsin.openvpnclientgate.core.net.ServerWait
import com.yahorzabotsin.openvpnclientgate.core.net.addAppRequestSigning
import com.yahorzabotsin.openvpnclientgate.core.net.addServerWait
import okhttp3.OkHttpClient
import okhttp3.Request
import okhttp3.mockwebserver.Dispatcher
import okhttp3.mockwebserver.MockResponse
import okhttp3.mockwebserver.MockWebServer
import okhttp3.mockwebserver.RecordedRequest
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Before
import org.junit.Test
import java.time.Instant
import java.util.concurrent.CountDownLatch
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicInteger

/** The shared client, the real device check and a server that refuses requests without a token. */
class DeviceTokenRenewalClientTest {

    private class Keys : DeviceKeys {
        override fun create(alias: String, challenge: ByteArray) = listOf(byteArrayOf(1))
        override fun sign(alias: String, data: ByteArray) = byteArrayOf(2)
        override fun delete(alias: String) = Unit
        override fun exists(alias: String) = true
    }

    private class Store : DeviceTokenStore {
        @Volatile
        var token: DeviceToken? = null
        override fun load() = token
        override fun save(token: DeviceToken) {
            this.token = token
        }

        override fun clear() {
            token = null
        }

        @Volatile
        override var retryNotBeforeMs = 0L
    }

    private val server = MockWebServer()
    private val store = Store()
    private val apiAttempts = AtomicInteger()
    private val challenges = AtomicInteger()
    private var expectedRefusals = CountDownLatch(1)
    private var attestDelayMs = 0L
    private var routesKnown = true
    private var challengeRefused = false
    private var tokensAccepted = true
    private var acceptedStatus = 200
    private val now = Instant.parse("2026-01-01T00:00:00Z").toEpochMilli()

    @Before
    fun setUp() {
        server.dispatcher = object : Dispatcher() {
            override fun dispatch(request: RecordedRequest): MockResponse {
                val path = request.path.orEmpty()
                if (path.startsWith("/api/v1/app-device/")) {
                    if (!routesKnown) return MockResponse().setResponseCode(404)
                    if (challengeRefused) return refusal()
                    if (path.endsWith("challenge")) {
                        challenges.incrementAndGet()
                        return MockResponse().setBody("""{"challenge":"AAAA"}""")
                    }
                    expectedRefusals.await(5, TimeUnit.SECONDS)
                    return MockResponse()
                        .setHeadersDelay(attestDelayMs, TimeUnit.MILLISECONDS)
                        .setBody("""{"token":"t1","expiresAt":"2026-01-02T00:00:00Z"}""")
                }
                apiAttempts.incrementAndGet()
                if (request.getHeader("X-App-Device-Token") != null && tokensAccepted) {
                    return MockResponse().setResponseCode(acceptedStatus).setBody("ok")
                }
                expectedRefusals.countDown()
                return refusal()
            }
        }
        server.start()
    }

    @After
    fun tearDown() = server.shutdown()

    private fun refusal() = MockResponse().setResponseCode(403)
        .setHeader("Content-Type", "application/problem+json")
        .setBody("""{"code":"app_device"}""")

    private fun client(renewWaitMs: Long = 5_000, wait: ServerWait? = null): OkHttpClient {
        lateinit var client: OkHttpClient
        val clock = ServerClock { now }
        val device = DeviceAttestation(
            challengeUrl = server.url("/api/v1/app-device/challenge"),
            attestUrl = server.url("/api/v1/app-device/attest"),
            client = { client },
            keys = Keys(),
            store = store,
            clock = clock,
            deviceTimeMs = { now },
            renewWaitMs = renewWaitMs,
            isMainThread = { false }
        )
        val signer = AppRequestSigner.create(
            AppRequestSignerTest.TEST_KEY_ID,
            AppRequestSignerTest.TEST_KEY
        )!!
        client = OkHttpClient.Builder()
            .addAppRequestSigning(server.url("/"), signer, clock, { 1L }, device)
            .apply { if (wait != null) addServerWait(wait) }
            .build()
        return client
    }

    private fun OkHttpClient.get(): Pair<Int, String> =
        newCall(Request.Builder().url(server.url("/api/v2/servers")).build()).execute()
            .use { it.code to it.body!!.string() }

    private val original = 403 to """{"code":"app_device"}"""

    @Test
    fun `callers refused at the same moment share one exchange and each sends once more`() {
        val callers = 8
        expectedRefusals = CountDownLatch(callers)
        val client = client()
        val pool = Executors.newFixedThreadPool(callers)

        val answers = try {
            List(callers) { pool.submit<Pair<Int, String>> { client.get() } }
                .map { it.get(20, TimeUnit.SECONDS) }
        } finally {
            pool.shutdownNow()
        }

        assertEquals(List(callers) { 200 to "ok" }, answers)
        assertEquals(1, challenges.get())
        assertEquals(callers * 2, apiAttempts.get())
    }

    @Test
    fun `an exchange that takes too long leaves the original refusal`() {
        attestDelayMs = 2_000

        assertEquals(original, client(renewWaitMs = 100).get())
        assertEquals(1, apiAttempts.get())
    }

    @Test
    fun `a server without the device routes changes nothing`() {
        routesKnown = false
        val client = client()

        assertEquals(original, client.get())
        assertEquals(original, client.get())
        assertEquals(2, apiAttempts.get())
    }

    @Test
    fun `a new token that is refused too is dropped without a third attempt`() {
        tokensAccepted = false
        val client = client()

        assertEquals(original, client.get())
        assertEquals(2, apiAttempts.get())
        assertNull(store.token)

        assertEquals(original, client.get())
        assertEquals(3, apiAttempts.get())
        assertEquals(1, challenges.get())
    }

    @Test
    fun `one call sends at most four requests when the repeat is told to wait`() {
        acceptedStatus = 429
        val client = client(wait = ServerWait(server.url("/"), InMemoryServerWaitStore()) { now })

        assertEquals(429, client.get().first)
        // The request, the two steps of the exchange and one repeat.
        assertEquals(4, server.requestCount)

        repeat(3) { assertEquals(429, client.get().first) }
        assertEquals(4, server.requestCount)
    }

    @Test(timeout = 4_000)
    fun `a refused exchange request does not wait for its own exchange`() {
        challengeRefused = true

        assertEquals(original, client(renewWaitMs = 60_000).get())
        assertEquals(1, apiAttempts.get())
    }
}
