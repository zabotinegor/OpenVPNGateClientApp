package com.yahorzabotsin.openvpnclientgate.core.net

import android.content.Context
import okhttp3.HttpUrl
import okhttp3.Interceptor
import okhttp3.OkHttpClient
import okhttp3.Protocol
import okhttp3.Response
import okhttp3.ResponseBody.Companion.toResponseBody

/** Keeps the end of each wait, so that it also holds after the process was restarted. */
interface ServerWaitStore {
    fun read(route: String): ServerWaitEntry?
    fun write(route: String, entry: ServerWaitEntry)
    fun remove(route: String)
}

/** A wait the server asked for: the status that carried it and when it ends. */
data class ServerWaitEntry(val status: Int, val untilMs: Long)

class PreferencesServerWaitStore(context: Context) : ServerWaitStore {
    private val prefs by lazy { context.getSharedPreferences(PREFS, Context.MODE_PRIVATE) }

    override fun read(route: String): ServerWaitEntry? {
        val parts = prefs.getString(route, null)?.split(':') ?: return null
        val status = parts.getOrNull(0)?.toIntOrNull() ?: return null
        val until = parts.getOrNull(1)?.toLongOrNull() ?: return null
        return ServerWaitEntry(status, until)
    }

    override fun write(route: String, entry: ServerWaitEntry) {
        prefs.edit().putString(route, "${entry.status}:${entry.untilMs}").apply()
    }

    override fun remove(route: String) {
        prefs.edit().remove(route).apply()
    }

    private companion object {
        const val PREFS = "server_wait"
    }
}

/**
 * The waits the primary server asked for with 429 or 503, one per route. While a wait lasts, no
 * request of its route is sent. Nothing here ever sleeps.
 */
class ServerWait(
    private val primary: HttpUrl,
    private val store: ServerWaitStore,
    private val nowMs: () -> Long = System::currentTimeMillis
) {
    /** Keeps a read of a wait and the write or removal that follows it together. */
    private val lock = Any()

    /** The wait still running for this request, or null. */
    fun active(method: String, url: HttpUrl): ServerWaitEntry? {
        if (!url.hasSameOrigin(primary)) return null
        val route = route(method, url)
        synchronized(lock) {
            val entry = store.read(route) ?: return null
            val remaining = entry.untilMs - nowMs()
            // Longer than any wait can be means that the device clock was moved back.
            if (remaining <= 0 || remaining > MAX_WAIT_MS) {
                store.remove(route)
                return null
            }
            return entry
        }
    }

    fun remainingMs(method: String, url: HttpUrl): Long =
        active(method, url)?.let { it.untilMs - nowMs() } ?: 0L

    /**
     * Records the wait of a 429 or 503 answer of the primary server and returns it in whole
     * seconds; null for every other answer.
     */
    internal fun record(response: Response): Long? {
        val request = response.request
        if (response.code != 429 && response.code != 503) return null
        if (!request.url.hasSameOrigin(primary)) return null
        val seconds = waitSeconds(response)
        val until = nowMs() + seconds * 1000
        val route = route(request.method, request.url)
        synchronized(lock) {
            val known = store.read(route)?.untilMs ?: 0L
            // A shorter answer of a request that was already under way does not end a longer wait.
            if (until > known || known - nowMs() > MAX_WAIT_MS) {
                store.write(route, ServerWaitEntry(response.code, until))
            }
        }
        return seconds
    }

    /**
     * `Retry-After` in seconds, given as a number or an HTTP date. Absent, negative or unreadable:
     * [DEFAULT_WAIT_SECONDS]. Always within [MIN_WAIT_SECONDS] and [MAX_WAIT_SECONDS].
     */
    private fun waitSeconds(response: Response): Long {
        val value = response.header(RETRY_AFTER)?.trim().orEmpty()
        val seconds = when {
            value.isEmpty() -> null
            value.all { it in '0'..'9' } -> value.toLongOrNull() ?: MAX_WAIT_SECONDS
            else -> response.headers.getDate(RETRY_AFTER)?.let { date ->
                // Measured against the server's own clock when it says what that is.
                val from = response.headers.getDate("Date")?.time ?: nowMs()
                (date.time - from + 999) / 1000
            }
        }
        return (seconds ?: DEFAULT_WAIT_SECONDS).coerceIn(MIN_WAIT_SECONDS, MAX_WAIT_SECONDS)
    }

    private fun route(method: String, url: HttpUrl): String =
        method + " " + url.encodedPathSegments.joinToString("/", prefix = "/") { segment ->
            if (segment.isNotEmpty() && segment.all { it in '0'..'9' }) "*" else segment
        }

    companion object {
        const val DEFAULT_WAIT_SECONDS = 60L
        const val MIN_WAIT_SECONDS = 1L
        const val MAX_WAIT_SECONDS = 3600L
        private const val MAX_WAIT_MS = MAX_WAIT_SECONDS * 1000
        internal const val RETRY_AFTER = "Retry-After"
    }
}

/**
 * Installs the waits on the shared client. The application interceptor answers for a route that is
 * waiting, with the status the server gave, so callers treat it as that same answer. The network
 * interceptor reads every answer on the wire.
 */
fun OkHttpClient.Builder.addServerWait(wait: ServerWait): OkHttpClient.Builder = this
    .addInterceptor(Interceptor { chain ->
        val request = chain.request()
        val entry = wait.active(request.method, request.url)
            ?: return@Interceptor chain.proceed(request)
        val seconds = (wait.remainingMs(request.method, request.url) + 999) / 1000
        Response.Builder()
            .request(request)
            .protocol(Protocol.HTTP_1_1)
            .code(entry.status)
            .message("Waiting as the server asked")
            .header(ServerWait.RETRY_AFTER, seconds.toString())
            .body(ByteArray(0).toResponseBody())
            .build()
    })
    .addNetworkInterceptor(Interceptor { chain ->
        val response = chain.proceed(chain.request())
        val seconds = wait.record(response) ?: return@Interceptor response
        // The HTTP client repeats a 503 at once on `Retry-After: 0`; give it the bounded value.
        response.newBuilder().header(ServerWait.RETRY_AFTER, seconds.toString()).build()
    })
