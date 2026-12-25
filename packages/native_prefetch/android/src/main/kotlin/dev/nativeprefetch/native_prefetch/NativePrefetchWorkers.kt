package dev.nativeprefetch.native_prefetch

import android.content.Context
import androidx.work.CoroutineWorker
import androidx.work.WorkerParameters

/**
 * Expedited `WorkManager` worker executing push-triggered prefetch payloads
 * completely in pure Kotlin without booting a FlutterEngine (`docs/SPEC.md` §7.3).
 */
class NativePrefetchPushWorker(
    appContext: Context,
    params: WorkerParameters,
) : CoroutineWorker(appContext, params) {

    override suspend fun doWork(): Result {
        val payloadJson = inputData.getString(KEY_PAYLOAD_JSON)
        if (payloadJson.isNullOrBlank()) {
            return Result.success()
        }
        return try {
            val runtime = NativePrefetchRuntime.getInstance(applicationContext)
            runtime.engine.executePushPayload(
                payloadJson = payloadJson,
                source = "android_push",
            )
            Result.success()
        } catch (_: Exception) {
            // Never crash or infinitely retry malformed push work.
            Result.success()
        }
    }

    companion object {
        const val KEY_PAYLOAD_JSON: String = "native_prefetch_payload_json"
    }
}

/**
 * Periodic `WorkManager` worker executing `trigger == "scheduled"` endpoints
 * with bounded concurrency (`Semaphore(permits = 3)`) (`docs/SPEC.md` §7.3).
 */
class NativePrefetchPeriodicWorker(
    appContext: Context,
    params: WorkerParameters,
) : CoroutineWorker(appContext, params) {

    override suspend fun doWork(): Result {
        return try {
            val runtime = NativePrefetchRuntime.getInstance(applicationContext)
            runtime.engine.executeScheduledEndpoints(source = "android_wm")
            Result.success()
        } catch (_: Exception) {
            Result.retry()
        }
    }
}
