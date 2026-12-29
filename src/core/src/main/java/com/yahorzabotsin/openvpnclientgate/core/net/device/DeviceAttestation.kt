package com.yahorzabotsin.openvpnclientgate.core.net.device

import android.os.Looper
import com.google.gson.JsonArray
import com.google.gson.JsonObject
import com.google.gson.JsonParser
import com.yahorzabotsin.openvpnclientgate.core.logging.AppLog
import com.yahorzabotsin.openvpnclientgate.core.logging.LogTags
import com.yahorzabotsin.openvpnclientgate.core.net.AppRequestSigner
import com.yahorzabotsin.openvpnclientgate.core.net.ServerClock
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.launch
import okhttp3.HttpUrl
import okhttp3.MediaType.Companion.toMediaType
import okhttp3.OkHttpClient
import okhttp3.Request
import okhttp3.RequestBody
import okhttp3.RequestBody.Companion.toRequestBody
import okio.ByteString.Companion.decodeBase64
import okio.ByteString.Companion.toByteString
import java.time.OffsetDateTime
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit

/**
 * The device check: a key in the Android keystore is attested to the server, which answers with a
 * token. Later requests are additionally signed with that key.
 *
 * The exchange runs in the background and every failure is silent: requests go on without the
 * device headers, and the next exchange waits for a long pause. Only a request that the server
 * refused for the lack of a token waits for the exchange, and not for long.
 *
 * @param client supplies the shared client; it is a supplier because that client uses this class.
 */
class DeviceAttestation(
    private val challengeUrl: HttpUrl,
    private val attestUrl: HttpUrl,
    private val client: () -> OkHttpClient,
    private val keys: DeviceKeys,
    private val store: DeviceTokenStore,
    private val clock: ServerClock,
    // Its own thread allowance: request threads of the IO dispatcher may all be waiting for it.
    private val scope: CoroutineScope =
        CoroutineScope(SupervisorJob() + Dispatchers.IO.limitedParallelism(1)),
    private val deviceTimeMs: () -> Long = System::currentTimeMillis,
    private val renewWaitMs: Long = RENEW_WAIT_MS,
    private val isMainThread: () -> Boolean = {
        Looper.myLooper().let { it != null && it == Looper.getMainLooper() }
    }
) : DeviceCredentialProvider {

    private val lock = Any()

    /** Open while a refresh runs; guarded by [lock]. */
    private var running: CountDownLatch? = null

    @Volatile
    private var loaded = false

    @Volatile
    private var current: DeviceToken? = null

    override fun proofFor(url: HttpUrl, text: ByteArray): DeviceProof? {
        // The exchange itself carries no device headers and must not start another exchange.
        if (isExchange(url)) return null
        val token = current
        if (!loaded || token == null || clock.nowMs() >= renewAtMs(token)) refreshInBackground()
        if (token == null || clock.nowMs() >= token.expiresAtMs) return null
        return try {
            DeviceProof(
                token = token.token,
                signature = AppRequestSigner.base64Url(keys.sign(token.keyAlias, text)),
                expiresAtMs = token.expiresAtMs
            )
        } catch (e: Throwable) {
            // Throwable for the same reason as in refreshInBackground: this runs on a request thread.
            AppLog.w(TAG, "Device key is not usable (${e.javaClass.simpleName})")
            // A keystore that creates keys but cannot use them must not repeat the exchange at once.
            // A token replaced meanwhile is not a failure: its old key is simply gone.
            if (forget(token.token)) pause(FAILURE_PAUSE_MS)
            null
        }
    }

    override fun onRefused(url: HttpUrl, sent: DeviceProof?, canRepeat: Boolean): Boolean {
        // A refused exchange request must not wait for the exchange it belongs to.
        if (isExchange(url)) return false
        if (sent != null && clock.nowMs() < sent.expiresAtMs) {
            if (forget(sent.token)) pause(FAILURE_PAUSE_MS)
            return false
        }
        return canRepeat && renewNow()
    }

    private fun isExchange(url: HttpUrl) =
        url.encodedPath == challengeUrl.encodedPath || url.encodedPath == attestUrl.encodedPath

    /** Waits for the one running refresh. True when a token that has not expired is then held. */
    private fun renewNow(): Boolean {
        if (isMainThread()) return false
        if (hasValidToken()) return true
        val done = refreshInBackground()
        try {
            if (!done.await(renewWaitMs, TimeUnit.MILLISECONDS)) return false
        } catch (e: InterruptedException) {
            Thread.currentThread().interrupt()
            return false
        }
        return hasValidToken()
    }

    private fun hasValidToken(): Boolean {
        val token = current ?: return false
        return clock.nowMs() < token.expiresAtMs
    }

    private fun renewAtMs(token: DeviceToken): Long {
        val lifetime = (token.expiresAtMs - token.issuedAtMs).coerceAtLeast(0L)
        return token.expiresAtMs - lifetime / 5
    }

    /** Drops [token] if it is still the one in use. */
    private fun forget(token: String): Boolean = synchronized(lock) {
        if (current?.token != token) return false
        current = null
        runCatching { store.clear() }
        true
    }

    /** A restored backup brings the stored token to a device that does not have its key. */
    private fun loadStored() {
        val stored = store.load()
        if (stored != null && !keys.exists(stored.keyAlias)) {
            store.clear()
            store.retryNotBeforeMs = 0L
            return
        }
        synchronized(lock) { current = stored }
    }

    /** Starts a refresh unless one runs already; the result opens when that refresh ends. */
    private fun refreshInBackground(): CountDownLatch {
        val done = synchronized(lock) {
            running?.let { return it }
            CountDownLatch(1).also { running = it }
        }
        scope.launch {
            try {
                refresh()
            } catch (e: Throwable) {
                // Throwable: keystore implementations of some devices throw errors, not exceptions.
                AppLog.d(TAG, "Device check not completed (${e.javaClass.simpleName})")
                pause(FAILURE_PAUSE_MS)
            } finally {
                synchronized(lock) { running = null }
                done.countDown()
            }
        }
        return done
    }

    private fun refresh() {
        if (!loaded) {
            loadStored()
            loaded = true
        }
        val previous = current
        if (previous != null && clock.nowMs() < renewAtMs(previous)) return
        if (isPaused()) return
        exchange(previous)
    }

    private fun exchange(previous: DeviceToken?) {
        val challengeAnswer = post(challengeUrl, ByteArray(0).toRequestBody()) ?: return
        val challenge = challengeAnswer.get("challenge").asString
        val challengeBytes = requireNotNull(challenge.decodeBase64()).toByteArray()

        // A new key per exchange, under the other name, so the token in use keeps working.
        val alias = if (previous?.keyAlias == ALIAS_A) ALIAS_B else ALIAS_A
        var accepted = false
        try {
            val chain = keys.create(alias, challengeBytes)
            check(chain.isNotEmpty()) { "No certificate chain" }
            val body = JsonObject().apply {
                addProperty("challenge", challenge)
                add("certificateChain", JsonArray().apply {
                    chain.forEach { add(it.toByteString().base64()) }
                })
            }
            val answer = post(attestUrl, body.toString().toRequestBody(JSON)) ?: return
            val token = DeviceToken(
                token = answer.get("token").asString,
                keyAlias = alias,
                issuedAtMs = clock.nowMs(),
                expiresAtMs = OffsetDateTime.parse(answer.get("expiresAt").asString)
                    .toInstant().toEpochMilli()
            )
            check(token.token.isNotBlank() && token.token.all { it in ' '..'~' }) { "Bad token" }
            check(token.expiresAtMs > token.issuedAtMs) { "Token already expired" }
            synchronized(lock) {
                store.save(token)
                current = token
            }
            accepted = true
            // Keeps a very short token lifetime from turning into back-to-back exchanges.
            pause(MIN_EXCHANGE_INTERVAL_MS)
            previous?.let { runCatching { keys.delete(it.keyAlias) } }
        } finally {
            if (!accepted) runCatching { keys.delete(alias) }
        }
    }

    /** Returns null and starts the pause when the server does not answer with success. */
    private fun post(url: HttpUrl, body: RequestBody): JsonObject? {
        val exchangeClient = client().newBuilder()
            .followRedirects(false)
            .followSslRedirects(false)
            .build()
        exchangeClient.newCall(Request.Builder().url(url).post(body).build()).execute().use { response ->
            if (!response.isSuccessful) {
                AppLog.d(TAG, "Device check not available: status=${response.code}")
                pause(if (response.code == 404) UNKNOWN_ROUTE_PAUSE_MS else FAILURE_PAUSE_MS)
                return null
            }
            return JsonParser.parseString(response.peekBody(MAX_ANSWER_BYTES).string()).asJsonObject
        }
    }

    private fun pause(durationMs: Long) {
        runCatching { store.retryNotBeforeMs = deviceTimeMs() + durationMs }
    }

    private fun isPaused(): Boolean {
        val remaining = store.retryNotBeforeMs - deviceTimeMs()
        // A longer wait than any pause means the device clock was moved back.
        return remaining > 0 && remaining <= UNKNOWN_ROUTE_PAUSE_MS
    }

    companion object {
        private val TAG = LogTags.APP + ':' + "DeviceAttestation"
        private val JSON = "application/json".toMediaType()
        private const val ALIAS_A = "app_device_key_a"
        private const val ALIAS_B = "app_device_key_b"
        private const val MAX_ANSWER_BYTES = 64L * 1024

        /** The longest a refused request waits for the exchange. */
        val RENEW_WAIT_MS = TimeUnit.SECONDS.toMillis(10)
        val MIN_EXCHANGE_INTERVAL_MS = TimeUnit.MINUTES.toMillis(5)
        val FAILURE_PAUSE_MS = TimeUnit.HOURS.toMillis(6)
        val UNKNOWN_ROUTE_PAUSE_MS = TimeUnit.HOURS.toMillis(24)
    }
}
