package com.yahorzabotsin.openvpnclientgate.core.servers.probe

import android.content.Context
import androidx.work.CoroutineWorker
import androidx.work.WorkerParameters
import com.yahorzabotsin.openvpnclientgate.core.logging.AppLog
import com.yahorzabotsin.openvpnclientgate.core.logging.LogTags
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.delay
import org.koin.core.context.GlobalContext
import java.io.IOException
import kotlin.random.Random

/**
 * WorkManager [CoroutineWorker] that issues POST /api/v2/servers/{id}/probe.
 *
 * HTTP response mapping:
 * - 202 Accepted     → [Result.success()]
 * - 403 / 404 / 422  → [Result.failure()] (non-retryable; server rejected the request)
 * - 429, 5xx, any other status, network error → [Result.retry()] with exponential backoff,
 *   until [MAX_ATTEMPTS] attempts were made, then [Result.failure()]
 * - DI unavailable   → [Result.failure()] (permanent config error; retrying cannot help)
 */
class ProbeRequestWorker(
    appContext: Context,
    params: WorkerParameters
) : CoroutineWorker(appContext, params) {

    internal var sleep: suspend (Long) -> Unit = { delay(it) }
    internal var random: () -> Double = Random::nextDouble

    override suspend fun doWork(): Result {
        val serverId = inputData.getInt(KEY_SERVER_ID, INVALID_SERVER_ID)
        if (serverId == INVALID_SERVER_ID) {
            AppLog.e(TAG, "ProbeRequestWorker started without a valid serverId — failing permanently")
            return Result.failure()
        }

        val probeApi = runCatching {
            GlobalContext.get().get<ProbeApi>()
        }.getOrElse { error ->
            AppLog.e(TAG, "Failed to resolve ProbeApi from Koin — permanent configuration error", error)
            return Result.failure()
        }

        // WorkManager's backoff has no jitter of its own.
        if (runAttemptCount > 0) sleep((random() * RETRY_JITTER_MS).toLong())

        return try {
            val response = probeApi.probe(serverId)
            val code = response.code()
            when {
                code == HTTP_ACCEPTED -> {
                    AppLog.i(TAG, "Probe succeeded: serverId=$serverId, status=$code")
                    Result.success()
                }
                code == HTTP_TOO_MANY_REQUESTS -> {
                    AppLog.w(TAG, "Probe rate-limited: serverId=$serverId, status=$code — scheduling retry")
                    retryWithinLimit(serverId)
                }
                code == HTTP_FORBIDDEN || code == HTTP_NOT_FOUND || code == HTTP_UNPROCESSABLE_ENTITY -> {
                    AppLog.w(TAG, "Probe rejected permanently: serverId=$serverId, status=$code")
                    Result.failure()
                }
                else -> {
                    AppLog.w(TAG, "Probe received unexpected status: serverId=$serverId, status=$code — scheduling retry")
                    retryWithinLimit(serverId)
                }
            }
        } catch (e: IOException) {
            AppLog.w(TAG, "Probe network error: serverId=$serverId — scheduling retry", e)
            retryWithinLimit(serverId)
        } catch (e: CancellationException) {
            throw e
        } catch (e: Exception) {
            AppLog.w(TAG, "Probe unexpected error: serverId=$serverId — scheduling retry", e)
            retryWithinLimit(serverId)
        }
    }

    private fun retryWithinLimit(serverId: Int): Result {
        if (runAttemptCount + 1 < MAX_ATTEMPTS) return Result.retry()
        AppLog.w(TAG, "Probe given up after $MAX_ATTEMPTS attempts: serverId=$serverId")
        return Result.failure()
    }

    companion object {
        private val TAG = LogTags.APP + ':' + "ProbeRequestWorker"

        const val KEY_SERVER_ID = "probe_server_id"
        const val INVALID_SERVER_ID = -1
        const val MAX_ATTEMPTS = 5
        internal const val RETRY_JITTER_MS = 15_000L

        private const val HTTP_ACCEPTED = 202
        private const val HTTP_TOO_MANY_REQUESTS = 429
        private const val HTTP_FORBIDDEN = 403
        private const val HTTP_NOT_FOUND = 404
        private const val HTTP_UNPROCESSABLE_ENTITY = 422
    }
}
