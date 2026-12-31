package com.yahorzabotsin.openvpnclientgate.core.net

import okhttp3.HttpUrl
import okhttp3.OkHttpClient
import okhttp3.Protocol
import okhttp3.Request
import okhttp3.RequestBody.Companion.toRequestBody
import okhttp3.Response
import okhttp3.mockwebserver.MockResponse
import okhttp3.mockwebserver.MockWebServer
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test

class ServerWaitTest {

    private val primary = MockWebServer()
    private val other = MockWebServer()
    private val store = InMemoryServerWaitStore()
    private var now = START
    private lateinit var wait: ServerWait
    private lateinit var client: OkHttpClient

    @Before
    fun setUp() {
        primary.start()
        other.start()
        wait = ServerWait(primary.url("/"), store) { now }
        client = OkHttpClient.Builder().addServerWait(wait).build()
    }

    @After
    fun tearDown() {
        primary.shutdown()
        other.shutdown()
    }

    private fun get(url: HttpUrl) =
        client.newCall(Request.Builder().url(url).build()).execute().use { it.code }

    private fun refusal(status: Int, retryAfter: String?) = MockResponse().setResponseCode(status)
        .apply { if (retryAfter != null) setHeader("Retry-After", retryAfter) }

    /** The wait, in seconds, that one refusal with [retryAfter] leads to. */
    private fun waitAfter(retryAfter: String?, status: Int = 429, date: String? = null): Long {
        store.remove("GET /a")
        primary.enqueue(refusal(status, retryAfter).apply { if (date != null) setHeader("Date", date) })
        get(primary.url("/a"))
        return wait.remainingMs("GET", primary.url("/a")) / 1000
    }

    @Test
    fun `no request of a waiting route is sent until the wait ends`() {
        for (status in listOf(429, 503)) {
            val url = primary.url("/s$status?page=1")
            val before = primary.requestCount
            primary.enqueue(refusal(status, "30"))
            primary.enqueue(MockResponse())

            assertEquals(status, get(url))
            now += 29_999
            assertEquals(status, get(url))
            assertEquals(status, get(primary.url("/s$status?page=2")))
            assertEquals(before + 1, primary.requestCount)

            now += 1
            assertEquals(200, get(url))
            assertEquals(before + 2, primary.requestCount)
        }
    }

    @Test
    fun `an answer given while waiting says how long is left`() {
        primary.enqueue(refusal(429, "30"))
        get(primary.url("/a"))
        now += 10_500

        client.newCall(Request.Builder().url(primary.url("/a")).build()).execute().use {
            assertEquals(429, it.code)
            assertEquals("20", it.header("Retry-After"))
        }
    }

    @Test
    fun `other routes, methods and hosts are not held back`() {
        primary.enqueue(refusal(429, "30"))
        get(primary.url("/a"))
        primary.enqueue(MockResponse())
        primary.enqueue(MockResponse())
        other.enqueue(refusal(429, "30"))
        other.enqueue(MockResponse())

        assertEquals(200, get(primary.url("/b")))
        val post = Request.Builder().url(primary.url("/a")).post("".toRequestBody()).build()
        assertEquals(200, client.newCall(post).execute().use { it.code })
        assertEquals(429, get(other.url("/a")))
        assertEquals(200, get(other.url("/a")))
    }

    @Test
    fun `numbers in a path are one route`() {
        primary.enqueue(refusal(429, "30"))

        get(primary.url("/api/v2/servers/1/probe"))

        assertEquals(429, get(primary.url("/api/v2/servers/2/probe")))
        assertEquals(1, primary.requestCount)
    }

    @Test
    fun `retry-after is read as seconds or as a date and kept within its bounds`() {
        assertEquals(120L, waitAfter("120"))
        assertEquals(ServerWait.MIN_WAIT_SECONDS, waitAfter("0"))
        assertEquals(ServerWait.MAX_WAIT_SECONDS, waitAfter("86400"))
        assertEquals(ServerWait.MAX_WAIT_SECONDS, waitAfter("99999999999999999999999"))
        for (broken in listOf(null, "", "-5", "1.5", "soon")) {
            assertEquals("for $broken", ServerWait.DEFAULT_WAIT_SECONDS, waitAfter(broken))
        }
        // The device clock is years away; the server's own Date is what counts.
        val serverNow = "Thu, 01 Jan 2026 00:00:00 GMT"
        assertEquals(90L, waitAfter("Thu, 01 Jan 2026 00:01:30 GMT", date = serverNow))
        assertEquals(
            ServerWait.MIN_WAIT_SECONDS,
            waitAfter("Wed, 31 Dec 2025 00:00:00 GMT", date = serverNow)
        )
        assertEquals(
            ServerWait.MAX_WAIT_SECONDS,
            waitAfter("Fri, 01 Jan 2100 00:00:00 GMT", status = 503, date = serverNow)
        )
    }

    @Test
    fun `the HTTP client does not repeat a 503 at once`() {
        primary.enqueue(refusal(503, "0"))
        primary.enqueue(MockResponse())

        assertEquals(503, get(primary.url("/a")))
        assertEquals(1, primary.requestCount)
    }

    @Test
    fun `a wait outlives the client and ends when the device clock is moved back`() {
        primary.enqueue(refusal(429, "600"))
        get(primary.url("/a"))

        val restarted = ServerWait(primary.url("/"), store) { now }
        assertTrue(restarted.remainingMs("GET", primary.url("/a")) > 0)

        now -= 2 * 3600 * 1000L
        assertEquals(0L, restarted.remainingMs("GET", primary.url("/a")))
    }

    @Test
    fun `a server that refuses nothing is asked as before`() {
        repeat(3) { primary.enqueue(MockResponse()) }
        primary.enqueue(refusal(500, "30"))
        primary.enqueue(MockResponse())

        repeat(3) { assertEquals(200, get(primary.url("/a"))) }
        assertEquals(500, get(primary.url("/a")))
        assertEquals(200, get(primary.url("/a")))
        assertEquals(5, primary.requestCount)
    }

    @Test
    fun `a shorter answer arriving at the same moment does not replace a longer wait`() {
        lateinit var guarded: ServerWait
        var other: Thread? = null
        val interleaving = object : ServerWaitStore by store {
            override fun read(route: String): ServerWaitEntry? {
                val seen = store.read(route)
                if (other == null) {
                    // Runs the longer answer between this read and the write that follows it.
                    val thread = Thread { guarded.record(answer("3600")) }
                    other = thread
                    thread.start()
                    while (thread.state != Thread.State.BLOCKED &&
                        thread.state != Thread.State.TERMINATED
                    ) {
                        Thread.yield()
                    }
                }
                return seen
            }
        }
        guarded = ServerWait(primary.url("/"), interleaving) { now }
        guarded.record(answer("60"))
        other!!.join()
        assertEquals(3_600_000L, guarded.remainingMs("GET", primary.url("/a")))
    }

    private fun answer(retryAfter: String) = Response.Builder()
        .request(Request.Builder().url(primary.url("/a")).build())
        .protocol(Protocol.HTTP_1_1)
        .code(429)
        .message("refused")
        .header("Retry-After", retryAfter)
        .build()

    private companion object {
        const val START = 1_900_000_000_000L
    }
}
