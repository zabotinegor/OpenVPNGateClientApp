package com.yahorzabotsin.openvpnclientgate.core.servers.refresh

import android.content.Context
import androidx.work.CoroutineWorker
import androidx.work.WorkerParameters
import androidx.work.workDataOf
import com.yahorzabotsin.openvpnclientgate.core.logging.AppLog
import com.yahorzabotsin.openvpnclientgate.core.net.Backoff
import com.yahorzabotsin.openvpnclientgate.core.servers.ServerSelectionSyncCoordinator
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.delay
import org.koin.core.context.GlobalContext
import kotlin.random.Random

class ServerRefreshWorker(
    appContext: Context,
    params: WorkerParameters
) : CoroutineWorker(appContext, params) {

    internal var sleep: suspend (Long) -> Unit = { delay(it) }
    internal var random: () -> Double = Random::nextDouble

    override suspend fun doWork(): Result {
        val serverSyncCoordinator = runCatching {
            GlobalContext.get().get<ServerSelectionSyncCoordinator>()
        }.getOrElse { error ->
            AppLog.w(TAG, "Periodic refresh failed to resolve dependencies", error)
            return Result.retry()
        }

        val additionalRetryCount = inputData
            .getInt(KEY_ADDITIONAL_RETRY_COUNT, DEFAULT_ADDITIONAL_RETRY_COUNT)
            .coerceAtLeast(0)
        val attempts = additionalRetryCount + 1

        var lastError: Exception? = null
        repeat(attempts) { attemptIndex ->
            try {
                serverSyncCoordinator.sync(
                    forceRefresh = true,
                    cacheOnly = false,
                    clearCacheBeforeRefresh = false
                )
                AppLog.i(TAG, "Periodic server refresh completed")
                return Result.success()
            } catch (e: CancellationException) {
                throw e
            } catch (e: Exception) {
                lastError = e
                if (attemptIndex < attempts - 1) {
                    AppLog.w(
                        TAG,
                        "Periodic server refresh attempt ${attemptIndex + 1}/$attempts failed, retrying",
                        e
                    )
                    sleep(Backoff.delayMs(attemptIndex + 1, RETRY_BASE_MS, RETRY_CAP_MS, random))
                }
            }
        }

        if (lastError != null) {
            AppLog.w(TAG, "Periodic server refresh failed after attempts=$attempts", lastError)
        } else {
            AppLog.w(TAG, "Periodic server refresh failed after attempts=$attempts")
        }
        return Result.success()
    }

    companion object {
        private val TAG = com.yahorzabotsin.openvpnclientgate.core.logging.LogTags.APP + ':' + "ServerRefreshWorker"
        const val KEY_ADDITIONAL_RETRY_COUNT = "server_refresh_additional_retry_count"
        const val DEFAULT_ADDITIONAL_RETRY_COUNT = 2
        internal const val RETRY_BASE_MS = 10_000L
        internal const val RETRY_CAP_MS = 60_000L

        fun retryInputData(additionalRetryCount: Int) =
            workDataOf(KEY_ADDITIONAL_RETRY_COUNT to additionalRetryCount)
    }
}
