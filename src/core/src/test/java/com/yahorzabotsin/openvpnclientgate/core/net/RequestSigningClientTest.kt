package com.yahorzabotsin.openvpnclientgate.core.net

import com.yahorzabotsin.openvpnclientgate.core.net.device.DeviceCredentialProvider
import com.yahorzabotsin.openvpnclientgate.core.net.device.DeviceProof
import okhttp3.HttpUrl
import okhttp3.OkHttpClient
import okhttp3.Request
import okhttp3.RequestBody
import okhttp3.mockwebserver.MockResponse
import okhttp3.mockwebserver.MockWebServer
import okhttp3.mockwebserver.RecordedRequest
import okio.BufferedSink
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Before
import org.junit.Test

class RequestSigningClientTest {

    private val primary = MockWebServer()
    private val other = MockWebServer()
    private var deviceTimeMs = AppRequestSignerTest.TEST_TIME * 1000
    private val clock = ServerClock { deviceTimeMs }
    private val signer = AppRequestSigner.create(AppRequestSignerTest.TEST_KEY_ID, AppRequestSignerTest.TEST_KEY)!!
    private val refusedTokens = mutableListOf<String>()
    private var proof: DeviceProof? = null
    private var repeatAfterDeviceRefusal = false
    private val consulted = mutableListOf<Boolean>()
    private val device = object : DeviceCredentialProvider {
        override fun proofFor(url: HttpUrl, text: ByteArray): DeviceProof? = proof
        override fun onRefused(url: HttpUrl, sent: DeviceProof?, canRepeat: Boolean): Boolean {
            sent?.let { refusedTokens += it.token }
            consulted += canRepeat
            return canRepeat && repeatAfterDeviceRefusal
        }
    }

    @Before
    fun setUp() {
        primary.start()
        other.start()
    }

    @After
    fun tearDown() {
        primary.shutdown()
        other.shutdown()
    }

    private fun client(): OkHttpClient = OkHttpClient.Builder()
        .addAppRequestSigning(primary.url("/"), signer, clock, { AppRequestSignerTest.TEST_BUILD }, device)
        .build()

    private fun get(url: HttpUrl) = client().newCall(Request.Builder().url(url).build()).execute()

    private fun problem(code: String, status: Int = 403, date: String? = null): MockResponse {
        val response = MockResponse().setResponseCode(status)
            .setHeader("Content-Type", "application/problem+json")
            .setBody("""{"code":"$code"}""")
        if (date != null) response.setHeader("Date", date)
        return response
    }

    private fun RecordedRequest.appHeaders() = headers.names().filter { it.startsWith("X-App-") }

    @Test
    fun `after a clock repeat that is told to wait nothing more is sent`() {
        val wait = ServerWait(primary.url("/"), InMemoryServerWaitStore()) { deviceTimeMs }
        val waiting = client().newBuilder().addServerWait(wait).build()
        primary.enqueue(problem("app_time", date = "Thu, 01 Jan 2026 01:00:00 GMT"))
        primary.enqueue(MockResponse().setResponseCode(429).setHeader("Retry-After", "30"))
        val request = Request.Builder().url(primary.url("/a")).build()

        assertEquals(429, waiting.newCall(request).execute().use { it.code })
        assertEquals(429, waiting.newCall(request).execute().use { it.code })
        assertEquals(2, primary.requestCount)
    }

    @Test
    fun `request to the primary server is signed over the wire path`() {
        primary.enqueue(MockResponse())
        get(primary.url("/api/v2/servers?countryCode=JP&page=1")).close()

        val sent = primary.takeRequest()
        assertEquals("test-1", sent.getHeader("X-App-Key"))
        assertEquals("1234", sent.getHeader("X-App-Build"))
        assertEquals("1767225600", sent.getHeader("X-App-Time"))
        assertEquals("511bsZvkBy_98o5OLZvBnOX_jD5r7Nv4-iEBlMULvfo", sent.getHeader("X-App-Sign"))
        assertNull(sent.getHeader("X-App-Device-Token"))
    }

    @Test
    fun `device headers are added when a proof is ready`() {
        proof = DeviceProof("token-1", "signature-1")
        primary.enqueue(MockResponse())
        get(primary.url("/a")).close()

        val sent = primary.takeRequest()
        assertEquals("token-1", sent.getHeader("X-App-Device-Token"))
        assertEquals("signature-1", sent.getHeader("X-App-Device-Sign"))
    }

    @Test
    fun `another host is never signed, not even with headers set by the caller`() {
        other.enqueue(MockResponse())
        client().newCall(
            Request.Builder().url(other.url("/a")).header("X-App-Sign", "stale").build()
        ).execute().close()

        assertEquals(emptyList<String>(), other.takeRequest().appHeaders())
    }

    @Test
    fun `redirect to another host carries no signature`() {
        proof = DeviceProof("token-1", "signature-1")
        primary.enqueue(MockResponse().setResponseCode(302).setHeader("Location", other.url("/b")))
        other.enqueue(MockResponse())
        get(primary.url("/a")).close()

        assertEquals(6, primary.takeRequest().appHeaders().size)
        assertEquals(emptyList<String>(), other.takeRequest().appHeaders())
    }

    @Test
    fun `redirect on the primary server is signed for the new path`() {
        primary.enqueue(MockResponse().setResponseCode(302).setHeader("Location", "/b"))
        primary.enqueue(MockResponse())
        get(primary.url("/a")).close()

        val first = primary.takeRequest().getHeader("X-App-Sign")
        val second = primary.takeRequest()
        val expected = signer.sign(
            AppRequestSigner.signedText("GET", primary.url("/b"), AppRequestSignerTest.TEST_TIME, 1234L)
        )
        assertEquals(expected, second.getHeader("X-App-Sign"))
        assert(first != expected)
    }

    @Test
    fun `clock refusal is corrected from the Date header and repeated once`() {
        primary.enqueue(problem("app_time", date = "Thu, 01 Jan 2026 01:00:00 GMT"))
        primary.enqueue(problem("app_time", date = "Thu, 01 Jan 2026 01:00:00 GMT"))
        primary.enqueue(MockResponse())

        val response = get(primary.url("/a"))

        assertEquals(403, response.code)
        assertEquals("""{"code":"app_time"}""", response.body!!.string())
        assertEquals(2, primary.requestCount)
        assertEquals("1767225600", primary.takeRequest().getHeader("X-App-Time"))
        assertEquals("1767229200", primary.takeRequest().getHeader("X-App-Time"))
    }

    @Test
    fun `repeated request succeeds after the correction`() {
        primary.enqueue(problem("app_time", status = 404, date = "Thu, 01 Jan 2026 01:00:00 GMT"))
        primary.enqueue(MockResponse().setBody("ok"))

        assertEquals("ok", get(primary.url("/a")).body!!.string())
    }

    @Test
    fun `other refusals are final`() {
        proof = DeviceProof("token-1", "signature-1")
        for (code in listOf("app_signature", "app_unsigned", "app_unreleased_build", "app_device")) {
            primary.enqueue(problem(code, date = "Thu, 01 Jan 2026 01:00:00 GMT"))
            get(primary.url("/a")).close()
        }

        assertEquals(4, primary.requestCount)
        assertEquals(listOf("token-1"), refusedTokens)
    }

    @Test
    fun `clock refusal of another host is ignored`() {
        other.enqueue(problem("app_time", date = "Thu, 01 Jan 2026 01:00:00 GMT"))
        get(other.url("/a")).close()

        assertEquals(1, other.requestCount)
        assertEquals(deviceTimeMs, clock.nowMs())
    }

    @Test
    fun `clock and device refusals together cause at most two attempts`() {
        repeatAfterDeviceRefusal = true
        val time = problem("app_time", date = "Thu, 01 Jan 2026 01:00:00 GMT")
        for ((first, second) in listOf(time to problem("app_device"), problem("app_device") to time)) {
            val before = primary.requestCount
            primary.enqueue(first)
            primary.enqueue(second)

            assertEquals(403, get(primary.url("/a")).code)
            assertEquals(before + 2, primary.requestCount)
        }
    }

    @Test
    fun `a body that can be sent only once is not repeated`() {
        repeatAfterDeviceRefusal = true
        val once = object : RequestBody() {
            override fun contentType() = null
            override fun isOneShot() = true
            override fun writeTo(sink: BufferedSink) {
                sink.writeUtf8("x")
            }
        }
        for (code in listOf("app_time", "app_device")) {
            primary.enqueue(problem(code, date = "Thu, 01 Jan 2026 01:00:00 GMT"))
            client().newCall(Request.Builder().url(primary.url("/a")).post(once).build())
                .execute().close()
        }

        assertEquals(2, primary.requestCount)
        assertEquals(listOf(false), consulted)
    }

    @Test
    fun `device refusal of another host, also after a redirect, is ignored`() {
        repeatAfterDeviceRefusal = true
        other.enqueue(problem("app_device"))
        get(other.url("/a")).close()
        primary.enqueue(MockResponse().setResponseCode(302).setHeader("Location", other.url("/b")))
        other.enqueue(problem("app_device"))
        get(primary.url("/a")).close()

        assertEquals(1, primary.requestCount)
        assertEquals(2, other.requestCount)
        assertEquals(emptyList<Boolean>(), consulted)
    }

    @Test
    fun `server that ignores the headers gets one request and the same answer`() {
        primary.enqueue(MockResponse().setResponseCode(403).setBody("plain"))
        val response = get(primary.url("/a"))

        assertEquals(403, response.code)
        assertEquals("plain", response.body!!.string())
        assertEquals(1, primary.requestCount)
    }

    @Test
    fun `unknown app build sends no signature`() {
        primary.enqueue(MockResponse())
        OkHttpClient.Builder()
            .addAppRequestSigning(primary.url("/"), signer, clock, { 0L }, device)
            .build()
            .newCall(Request.Builder().url(primary.url("/a")).build()).execute().close()

        assertEquals(emptyList<String>(), primary.takeRequest().appHeaders())
    }
}
