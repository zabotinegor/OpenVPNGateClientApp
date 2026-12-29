package com.yahorzabotsin.openvpnclientgate.core.net.device

import com.yahorzabotsin.openvpnclientgate.core.net.ServerClock
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import okhttp3.OkHttpClient
import okhttp3.mockwebserver.MockResponse
import okhttp3.mockwebserver.MockWebServer
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config
import java.time.Instant

@RunWith(RobolectricTestRunner::class)
@Config(manifest = Config.NONE)
class DeviceAttestationTest {

    private class FakeKeys : DeviceKeys {
        val created = mutableListOf<String>()
        val alive = mutableSetOf<String>()
        var createError: Throwable? = null
        var signError: Throwable? = null
        var chain = listOf(byteArrayOf(1, 2), byteArrayOf(3))

        override fun create(alias: String, challenge: ByteArray): List<ByteArray> {
            createError?.let { throw it }
            created += alias
            alive += alias
            return chain
        }

        override fun sign(alias: String, data: ByteArray): ByteArray {
            signError?.let { throw it }
            return byteArrayOf(-5, -1)
        }

        override fun delete(alias: String) {
            alive -= alias
        }

        override fun exists(alias: String) = alias in alive
    }

    private class FakeStore : DeviceTokenStore {
        var token: DeviceToken? = null
        override fun load() = token
        override fun save(token: DeviceToken) {
            this.token = token
        }

        override fun clear() {
            token = null
        }

        override var retryNotBeforeMs = 0L
    }

    private val server = MockWebServer()
    private val keys = FakeKeys()
    private val store = FakeStore()
    private var nowMs = Instant.parse("2026-01-01T00:00:00Z").toEpochMilli()

    @Before
    fun setUp() = server.start()

    @After
    fun tearDown() = server.shutdown()

    // Unconfined: the background exchange finishes before proofFor returns, so no waiting is needed.
    private fun attestation() = DeviceAttestation(
        challengeUrl = server.url("/api/v1/app-device/challenge"),
        attestUrl = server.url("/api/v1/app-device/attest"),
        client = { OkHttpClient() },
        keys = keys,
        store = store,
        clock = ServerClock { nowMs },
        scope = CoroutineScope(Dispatchers.Unconfined),
        deviceTimeMs = { nowMs },
        isMainThread = { false }
    )

    private fun DeviceAttestation.refused(sent: DeviceProof?, canRepeat: Boolean = true) =
        onRefused(server.url("/api/v2/servers"), sent, canRepeat)

    private fun DeviceAttestation.proof() = proofFor(server.url("/api/v2/servers"), byteArrayOf(0))

    private fun keep(token: String) {
        store.token = DeviceToken(token, "app_device_key_a", nowMs, nowMs + 24 * HOUR)
        keys.alive += "app_device_key_a"
    }

    private fun enqueueExchange(token: String, expiresAt: String) {
        server.enqueue(MockResponse().setBody("""{"challenge":"-_8","expiresAt":"2026-01-01T00:05:00Z"}"""))
        server.enqueue(MockResponse().setBody("""{"token":"$token","expiresAt":"$expiresAt"}"""))
    }

    @Test
    fun `exchange stores a token and later requests carry it`() {
        enqueueExchange("t1", "2026-01-02T00:00:00+00:00")
        val attestation = attestation()

        attestation.proof()
        val proof = attestation.proof()!!

        assertEquals("t1", proof.token)
        assertEquals("-_8", proof.signature)
        val challenge = server.takeRequest()
        assertEquals("POST", challenge.method)
        assertEquals(0L, challenge.bodySize)
        assertEquals(
            """{"challenge":"-_8","certificateChain":["AQI=","Aw=="]}""",
            server.takeRequest().body.readUtf8()
        )
        assertEquals(2, server.requestCount)
    }

    @Test
    fun `the exchange routes themselves get no device headers and start nothing`() {
        assertNull(attestation().proofFor(server.url("/api/v1/app-device/challenge"), byteArrayOf(0)))
        assertEquals(0, server.requestCount)
    }

    @Test
    fun `token is renewed before its end with a second key`() {
        enqueueExchange("t1", "2026-01-02T00:00:00Z")
        val attestation = attestation()
        attestation.proof()

        nowMs += 20 * HOUR
        enqueueExchange("t2", "2026-01-03T00:00:00Z")
        attestation.proof()

        assertEquals("t2", attestation.proof()!!.token)
        assertEquals(2, keys.created.distinct().size)
        assertEquals(setOf(keys.created.last()), keys.alive)
    }

    @Test
    fun `failed renewal keeps the old token until it ends`() {
        enqueueExchange("t1", "2026-01-02T00:00:00Z")
        val attestation = attestation()
        attestation.proof()

        nowMs += 20 * HOUR
        server.enqueue(MockResponse().setResponseCode(500))
        assertEquals("t1", attestation.proof()!!.token)
        assertEquals("t1", attestation.proof()!!.token)

        nowMs += 5 * HOUR
        server.enqueue(MockResponse().setResponseCode(500))
        assertNull(attestation.proof())
    }

    @Test
    fun `stored token is used after a restart without a new exchange`() {
        keep("old")
        val attestation = attestation()
        attestation.proof()

        assertEquals("old", attestation.proof()!!.token)
        assertEquals(0, server.requestCount)
    }

    @Test
    fun `a server without the routes is asked again only after a long pause`() {
        server.enqueue(MockResponse().setResponseCode(404))
        val attestation = attestation()

        assertNull(attestation.proof())
        nowMs += 23 * HOUR
        assertNull(attestation.proof())
        assertNull(attestation().proof())
        assertEquals(1, server.requestCount)

        nowMs += 2 * HOUR
        server.enqueue(MockResponse().setResponseCode(404))
        attestation.proof()
        assertEquals(2, server.requestCount)
    }

    @Test
    fun `every failure of the exchange is silent and pauses`() {
        val challenge = """{"challenge":"AAAA"}"""
        val cases: Map<String, () -> Unit> = mapOf(
            "server error" to { server.enqueue(MockResponse().setResponseCode(503)) },
            "redirect" to { server.enqueue(MockResponse().setResponseCode(302).setHeader("Location", "/x")) },
            "not json" to { server.enqueue(MockResponse().setBody("<html>")) },
            "no challenge" to { server.enqueue(MockResponse().setBody("{}")) },
            "keystore exception" to {
                keys.createError = IllegalStateException()
                server.enqueue(MockResponse().setBody(challenge))
            },
            "keystore error" to {
                keys.createError = NoSuchMethodError()
                server.enqueue(MockResponse().setBody(challenge))
            },
            "no certificate chain" to {
                keys.chain = emptyList()
                server.enqueue(MockResponse().setBody(challenge))
            },
            "refused" to {
                server.enqueue(MockResponse().setBody(challenge))
                server.enqueue(MockResponse().setResponseCode(422))
            },
            "bad expiry" to {
                server.enqueue(MockResponse().setBody(challenge))
                server.enqueue(MockResponse().setBody("""{"token":"t","expiresAt":"soon"}"""))
            },
            "token not usable in a header" to {
                server.enqueue(MockResponse().setBody(challenge))
                server.enqueue(MockResponse().setBody("""{"token":"a\nb","expiresAt":"2026-01-02T00:00:00Z"}"""))
            }
        )
        for ((name, prepare) in cases) {
            store.retryNotBeforeMs = 0L
            keys.createError = null
            keys.chain = listOf(byteArrayOf(1))
            prepare()
            val attestation = attestation()

            assertNull(name, attestation.proof())
            assertNull(name, attestation.proof())
            assertNull(name, store.token)
            assertTrue(name, keys.alive.isEmpty())
            assertTrue(name, store.retryNotBeforeMs > nowMs)
        }
    }

    @Test
    fun `unreachable server is silent`() {
        server.shutdown()

        assertNull(attestation().proof())
        assertTrue(store.retryNotBeforeMs > nowMs)
    }

    @Test
    fun `key that cannot sign drops the token and pauses`() {
        keep("old")
        keys.signError = IllegalStateException()
        val attestation = attestation()

        attestation.proof()
        assertNull(attestation.proof())
        assertNull(attestation.proof())

        assertNull(store.token)
        assertEquals(0, server.requestCount)
    }

    @Test
    fun `refused token is dropped and no exchange follows at once`() {
        keep("old")
        val attestation = attestation()
        attestation.proof()
        assertNotNull(attestation.proof())

        assertFalse(attestation.refused(DeviceProof("an earlier token", "s")))
        assertNotNull(attestation.proof())

        assertFalse(attestation.refused(attestation.proof()))
        assertFalse(attestation.refused(null))

        assertNull(attestation.proof())
        assertNull(store.token)
        assertEquals(0, server.requestCount)
    }

    @Test
    fun `a keystore error while signing does not reach the request`() {
        keep("old")
        keys.signError = NoSuchMethodError()
        val attestation = attestation()

        attestation.proof()
        assertNull(attestation.proof())
        assertNull(store.token)
    }

    @Test
    fun `token restored without its key is replaced without a pause`() {
        store.token = DeviceToken("restored", "app_device_key_a", nowMs, nowMs + 24 * HOUR)
        store.retryNotBeforeMs = nowMs + HOUR
        enqueueExchange("t1", "2026-01-02T00:00:00Z")
        val attestation = attestation()

        attestation.proof()

        assertEquals("t1", attestation.proof()!!.token)
    }

    @Test
    fun `refusal of a request without a token runs the exchange before it returns`() {
        val attestation = attestation()
        enqueueExchange("t1", "2026-01-02T00:00:00Z")

        assertTrue(attestation.refused(null))

        assertEquals("t1", attestation.proof()!!.token)
        assertEquals(2, server.requestCount)
    }

    @Test
    fun `refusal of an expired token renews it without the long pause`() {
        enqueueExchange("t1", "2026-01-02T00:00:00Z")
        val attestation = attestation()
        attestation.proof()
        val sent = attestation.proof()!!

        nowMs += 25 * HOUR
        enqueueExchange("t2", "2026-01-04T00:00:00Z")

        assertTrue(attestation.refused(sent))
        assertEquals("t2", attestation.proof()!!.token)
        assertEquals(4, server.requestCount)
    }

    @Test
    fun `no repeat when the exchange fails or is paused`() {
        val attestation = attestation()
        server.enqueue(MockResponse().setResponseCode(503))

        assertFalse(attestation.refused(null))
        assertFalse(attestation.refused(null))
        assertEquals(1, server.requestCount)
    }

    @Test
    fun `a request that cannot be repeated and an exchange route start nothing`() {
        val attestation = attestation()

        assertFalse(attestation.refused(null, canRepeat = false))
        assertFalse(attestation.onRefused(server.url("/api/v1/app-device/attest"), null, true))
        assertEquals(0, server.requestCount)
    }

    @Test
    fun `the main thread never waits`() {
        keep("old")
        val onMain = DeviceAttestation(
            challengeUrl = server.url("/api/v1/app-device/challenge"),
            attestUrl = server.url("/api/v1/app-device/attest"),
            client = { OkHttpClient() },
            keys = keys,
            store = store,
            clock = ServerClock { nowMs },
            scope = CoroutineScope(Dispatchers.Unconfined),
            deviceTimeMs = { nowMs }
        )

        assertFalse(onMain.refused(null))
        assertEquals(0, server.requestCount)
    }

    private companion object {
        const val HOUR = 60L * 60 * 1000
    }
}
