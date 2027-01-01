package com.yahorzabotsin.openvpnclientgate.core.servers.sse

import com.yahorzabotsin.openvpnclientgate.core.servers.Server
import com.yahorzabotsin.openvpnclientgate.core.servers.ServerSelectionSyncCoordinator
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.awaitCancellation
import kotlinx.coroutines.runBlocking
import okhttp3.OkHttpClient
import okhttp3.mockwebserver.MockResponse
import okhttp3.mockwebserver.MockWebServer
import okhttp3.mockwebserver.SocketPolicy
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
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
    private var syncFailure: Exception? = null
    private var onSync: () -> Unit = {}
    private var fetchFailures = 0L
    private var now = 0L

    private val coordinator = object : ServerSelectionSyncCoordinator {
        override suspend fun sync(
            forceRefresh: Boolean,
            cacheOnly: Boolean,
            clearCacheBeforeRefresh: Boolean
        ): List<Server> {
            refreshes.add(forceRefresh)
            onSync()
            syncFailure?.let { throw it }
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
                // The catch-up of a skipped refresh is not due within these tests.
                if (ms == SseServerEventsClient.OPEN_REFRESH_INTERVAL_MS) awaitCancellation()
                if (ms != JITTER_MS && ++reconnects >= connections) awaitCancellation()
            }
        ).also { it.start() }
    }

    /** A connection opening at [atMs] without a stream; returns whether it forced the refresh. */
    private fun openAt(opened: SseServerEventsClient, atMs: Long): Boolean {
        now = atMs
        runBlocking { runCatching { opened.refreshAfterOpen() } }
        return refreshes.next()!!
    }

    private fun unstarted() = SseServerEventsClient(
        okHttpClient = OkHttpClient(),
        syncCoordinator = coordinator,
        sseUrlsProvider = { listOf(server.url("/events").toString()) },
        random = { 0.0 },
        nowMs = { now },
        sleep = {}
    )

    private fun <T> LinkedBlockingQueue<T>.next(): T? = poll(5, TimeUnit.SECONDS)

    @Test
    fun `a reconnect always waits and forces no second refresh`() {
        repeat(3) { server.enqueue(stream()) }

        start(connections = 3)

        val seen = List(6) { waits.next()!! }
            .filter { it != SseServerEventsClient.OPEN_REFRESH_INTERVAL_MS }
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

    @Test
    fun `the reconnect wait doubles with every failure up to the cap`() {
        repeat(9) { server.enqueue(MockResponse().setResponseCode(500)) }

        start(connections = 8)

        val full = listOf(5L, 10L, 20L, 40L, 80L, 160L, 300L, 300L).map { it * 1_000 }
        assertEquals(full.map { it * 3 / 4 }, List(8) { waits.next()!! })
    }

    @Test
    fun `a forced refresh that failed is tried again after a minute and no sooner`() {
        val opened = unstarted()
        syncFailure = java.io.IOException("lost")

        assertEquals(true, openAt(opened, 0L))
        assertEquals(false, openAt(opened, RETRY_MS - 1))
        assertEquals(true, openAt(opened, RETRY_MS))
        assertEquals(false, openAt(opened, RETRY_MS + 1))

        syncFailure = null
        assertEquals(true, openAt(opened, 2 * RETRY_MS))
        assertEquals(false, openAt(opened, 3 * RETRY_MS))
        assertEquals(true, openAt(opened, 2 * RETRY_MS + SseServerEventsClient.OPEN_REFRESH_INTERVAL_MS))
    }

    @Test
    fun `a forced refresh that was cancelled is tried again after a minute`() {
        val opened = unstarted()
        syncFailure = CancellationException("stopped")

        assertEquals(true, openAt(opened, 0L))
        assertEquals(true, openAt(opened, RETRY_MS))
    }

    /** The pauses of a client from [waitingClient], each lasting until the test ends it. */
    private val pauses = LinkedBlockingQueue<Pair<Long, CompletableDeferred<Unit>>>()
    private var listWaitUntil = 0L

    /** A started client whose stream never answers, so the test alone opens connections. */
    private fun waitingClient(): SseServerEventsClient {
        server.enqueue(MockResponse().setSocketPolicy(SocketPolicy.NO_RESPONSE))
        return SseServerEventsClient(
            okHttpClient = OkHttpClient(),
            syncCoordinator = coordinator,
            sseUrlsProvider = { listOf(server.url("/events").toString()) },
            listWaitRemainingMs = { maxOf(0L, listWaitUntil - now) },
            listFetchFailures = { fetchFailures },
            random = { 0.0 },
            nowMs = { now },
            sleep = { ms ->
                if (ms > 0L) {
                    val end = CompletableDeferred<Unit>()
                    pauses.add(ms to end)
                    end.await()
                }
            }
        ).also {
            client = it
            it.start()
        }
    }

    /** Lets the pause end at the time it was meant to. */
    private fun Pair<Long, CompletableDeferred<Unit>>.elapse(from: Long) {
        now = from + first
        second.complete(Unit)
    }

    private fun noRefresh() = assertNull(refreshes.poll(300, TimeUnit.MILLISECONDS))

    @Test
    fun `skipped refreshes are caught up once at the end of the interval`() {
        val opened = waitingClient()
        assertEquals(true, openAt(opened, 0L))
        assertEquals(false, openAt(opened, 1_000L))
        val pause = pauses.next()!!
        assertEquals(INTERVAL_MS - 1_000L, pause.first)
        assertEquals(false, openAt(opened, 2_000L))

        pause.elapse(from = 1_000L)

        assertEquals(true, refreshes.next())
        noRefresh()
        assertNull(pauses.poll())
        // The catch-up is a forced refresh of its own and starts the next interval.
        assertEquals(false, openAt(opened, INTERVAL_MS + 1_000L))
        assertEquals(INTERVAL_MS - 1_000L, pauses.next()!!.first)
    }

    @Test
    fun `stopping the client cancels the waiting catch-up`() {
        val opened = waitingClient()
        openAt(opened, 0L)
        openAt(opened, 1_000L)
        val pause = pauses.next()!!

        opened.stop()
        pause.elapse(from = 1_000L)

        noRefresh()
    }

    @Test
    fun `no catch-up follows a forced refresh that succeeded meanwhile`() {
        val opened = waitingClient()
        openAt(opened, 0L)
        openAt(opened, 1_000L)
        val pause = pauses.next()!!
        assertEquals(true, openAt(opened, INTERVAL_MS))

        pause.elapse(from = 1_000L)

        noRefresh()
        assertNull(pauses.poll())
    }

    @Test
    fun `a forced refresh that failed meanwhile does not replace the catch-up`() {
        val opened = waitingClient()
        openAt(opened, 0L)
        openAt(opened, 1_000L)
        val pause = pauses.next()!!
        syncFailure = java.io.IOException("lost")
        assertEquals(true, openAt(opened, INTERVAL_MS))
        syncFailure = null

        pause.elapse(from = 1_000L)
        val retry = pauses.next()!!
        assertEquals(RETRY_MS, retry.first)
        retry.elapse(from = INTERVAL_MS)

        assertEquals(true, refreshes.next())
    }

    @Test
    fun `the catch-up waits as long as the server asks for on the lists`() {
        val opened = waitingClient()
        openAt(opened, 0L)
        listWaitUntil = 2 * INTERVAL_MS
        openAt(opened, 1_000L)
        val pause = pauses.next()!!
        assertEquals(2 * INTERVAL_MS - 1_000L, pause.first)
        // Asked again while it was waiting.
        listWaitUntil = 3 * INTERVAL_MS

        pause.elapse(from = 1_000L)
        val longer = pauses.next()!!
        assertEquals(INTERVAL_MS, longer.first)
        noRefresh()
        longer.elapse(from = 2 * INTERVAL_MS)

        assertEquals(true, refreshes.next())
    }

    /** The sync returns normally, from stored lists, while the server has just asked to wait. */
    private fun refuseNextSync() {
        onSync = {
            fetchFailures++
            listWaitUntil = now + 2 * INTERVAL_MS
            onSync = {}
        }
    }

    @Test
    fun `a forced refresh refused meanwhile does not replace the catch-up`() {
        val opened = waitingClient()
        openAt(opened, 0L)
        openAt(opened, 1_000L)
        val pause = pauses.next()!!
        refuseNextSync()
        assertEquals(true, openAt(opened, INTERVAL_MS))

        pause.elapse(from = 1_000L)
        val rest = pauses.next()!!
        assertEquals(2 * INTERVAL_MS, rest.first)
        noRefresh()
        rest.elapse(from = INTERVAL_MS)

        assertEquals(true, refreshes.next())
    }

    @Test
    fun `a refused catch-up waits as asked and is made again`() {
        val opened = waitingClient()
        openAt(opened, 0L)
        openAt(opened, 1_000L)
        val pause = pauses.next()!!
        refuseNextSync()

        pause.elapse(from = 1_000L)
        assertEquals(true, refreshes.next())
        val again = pauses.next()!!
        assertEquals(2 * INTERVAL_MS, again.first)
        noRefresh()
        again.elapse(from = INTERVAL_MS)

        assertEquals(true, refreshes.next())
        assertNull(pauses.poll(300, TimeUnit.MILLISECONDS))
    }

    @Test
    fun `a catch-up answered by stored lists is made again an interval later`() {
        val opened = waitingClient()
        openAt(opened, 0L)
        openAt(opened, 1_000L)
        val pause = pauses.next()!!
        onSync = {
            fetchFailures++
            onSync = {}
        }

        pause.elapse(from = 1_000L)
        assertEquals(true, refreshes.next())
        val again = pauses.next()!!
        assertEquals(INTERVAL_MS, again.first)
        again.elapse(from = INTERVAL_MS)

        assertEquals(true, refreshes.next())
        assertNull(pauses.poll(300, TimeUnit.MILLISECONDS))
    }

    private companion object {
        const val INTERVAL_MS = SseServerEventsClient.OPEN_REFRESH_INTERVAL_MS
        const val RETRY_MS = SseServerEventsClient.OPEN_RETRY_INTERVAL_MS
        const val JITTER_MS = SseServerEventsClient.EVENT_JITTER_MS / 2
        const val BACKOFF_MS = SseServerEventsClient.INITIAL_BACKOFF_MS * 3 / 4
    }
}
