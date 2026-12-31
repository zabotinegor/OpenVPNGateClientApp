package com.yahorzabotsin.openvpnclientgate.core.servers.sse

import com.yahorzabotsin.openvpnclientgate.core.servers.Server
import com.yahorzabotsin.openvpnclientgate.core.servers.ServerSelectionSyncCoordinator
import kotlinx.coroutines.awaitCancellation
import okhttp3.OkHttpClient
import okhttp3.mockwebserver.MockResponse
import okhttp3.mockwebserver.MockWebServer
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import java.util.concurrent.LinkedBlockingQueue
import java.util.concurrent.TimeUnit

/** The waits of the event stream, recorded instead of slept. */
@RunWith(RobolectricTestRunner::class)
class SseServerEventsWaitTest {

    private val server = MockWebServer()
    private val waits = LinkedBlockingQueue<Long>()
    private val refreshes = LinkedBlockingQueue<Boolean>()
    private var client: SseServerEventsClient? = null

    private val coordinator = object : ServerSelectionSyncCoordinator {
        override suspend fun sync(
            forceRefresh: Boolean,
            cacheOnly: Boolean,
            clearCacheBeforeRefresh: Boolean
        ): List<Server> {
            refreshes.add(forceRefresh)
            return emptyList()
        }

        override suspend fun syncSelectedCountryServersForRelocalization(
            forceRefresh: Boolean,
            cacheOnly: Boolean
        ) = Unit
    }

    @Before
    fun setUp() = server.start()

    @After
    fun tearDown() {
        client?.stop()
        server.shutdown()
    }

    private fun stream(body: String = ": keep\n\n") = MockResponse()
        .setHeader("Content-Type", "text/event-stream")
        .setBody(body)

    /** Starts a client whose clock stands still and whose waits end at once, except the last. */
    private fun start(
        connections: Int,
        askedMs: (String) -> Long = { 0L }
    ) {
        var reconnects = 0
        client = SseServerEventsClient(
            okHttpClient = OkHttpClient(),
            syncCoordinator = coordinator,
            sseUrlsProvider = { listOf(server.url("/events").toString()) },
            stableConnectionResetDelayMs = 0L,
            debounceMs = 1L,
            waitRemainingMs = askedMs,
            random = { 0.5 },
            nowMs = { 0L },
            sleep = { ms ->
                waits.add(ms)
                // Reconnect waits differ from the jitter before a refresh.
                if (ms != JITTER_MS && ++reconnects >= connections) awaitCancellation()
            }
        ).also { it.start() }
    }

    private fun <T> LinkedBlockingQueue<T>.next(): T? = poll(5, TimeUnit.SECONDS)

    @Test
    fun `a reconnect always waits and forces no second refresh`() {
        repeat(3) { server.enqueue(stream()) }

        start(connections = 3)

        val seen = List(5) { waits.next()!! }
        // Three waits before reconnecting, each after a connection that had been stable.
        assertEquals(List(3) { BACKOFF_MS }, seen.filter { it != JITTER_MS })
        // Only the second and third connection wait before their refresh.
        assertEquals(2, seen.count { it == JITTER_MS })
        assertEquals(listOf(true, false, false), List(3) { refreshes.next() }.sortedByDescending { it })
        assertEquals(3, server.requestCount)
    }

    @Test
    fun `a change event waits a random moment before the refresh`() {
        server.enqueue(stream("event: servers-changed\ndata: {}\n\n"))

        start(connections = 1)

        assertEquals(listOf(BACKOFF_MS, JITTER_MS).sorted(), List(2) { waits.next()!! }.sorted())
        assertEquals(listOf(true, true), List(2) { refreshes.next() })
    }

    @Test
    fun `the stream is not opened before a wait the server asked for ends`() {
        start(connections = 1, askedMs = { 120_000L })

        assertEquals(120_000L + JITTER_MS, waits.next())
        assertEquals(0, server.requestCount)
    }

    private companion object {
        const val JITTER_MS = SseServerEventsClient.EVENT_JITTER_MS / 2
        const val BACKOFF_MS = SseServerEventsClient.INITIAL_BACKOFF_MS * 3 / 4
    }
}
