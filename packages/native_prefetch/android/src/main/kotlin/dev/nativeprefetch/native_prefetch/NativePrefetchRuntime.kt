package dev.nativeprefetch.native_prefetch

import android.content.Context
import androidx.work.Constraints
import androidx.work.ExistingPeriodicWorkPolicy
import androidx.work.NetworkType
import androidx.work.PeriodicWorkRequestBuilder
import androidx.work.WorkManager
import java.io.File
import java.util.concurrent.TimeUnit

/**
 * Process-wide singleton wiring split storage roots, Tink vault, single-flight
 * [AuthRefreshCoordinator], [NativePrefetchEngine], and `WorkManager` scheduling.
 *
 * Used identically by foreground [NativePrefetchPlugin] and zero-engine background
 * [NativePrefetchPushWorker] / [NativePrefetchPeriodicWorker].
 */
class NativePrefetchRuntime private constructor(
    private val appContext: Context,
) {
    val diskStore: NpfDiskStore
    val vault: NativePrefetchVault
    val authCoordinator: AuthRefreshCoordinator
    val engine: NativePrefetchEngine

    init {
        val configRoot = File(appContext.noBackupFilesDir, "native_prefetch/config")
        val cacheRoot = File(appContext.cacheDir, "native_prefetch")
        diskStore = NpfDiskStore(configRoot = configRoot, cacheRoot = cacheRoot)
        diskStore.ensureDirectories()
        vault = NativePrefetchVault(
            diskStore = diskStore,
            aeadProvider = AndroidTinkAeadProvider(appContext),
        )
        authCoordinator = AuthRefreshCoordinator(
            vault = vault,
            diskStore = diskStore,
        )
        engine = NativePrefetchEngine(
            diskStore = diskStore,
            vault = vault,
            authCoordinator = authCoordinator,
        )
    }

    /**
     * Reconciles `WorkManager` periodic schedules against `manifest.json`
     * (`docs/SPEC.md` §2.2 & §7.3).
     */
    fun reconcilePeriodicSchedule() {
        val workManager = WorkManager.getInstance(appContext)
        val manifest = diskStore.readManifest()
        val scheduled = manifest?.endpoints?.filter { it.trigger == "scheduled" }.orEmpty()

        if (scheduled.isEmpty()) {
            workManager.cancelUniqueWork(PERIODIC_WORK_NAME)
            return
        }

        val minIntervalMinutes = scheduled
            .mapNotNull { it.intervalSeconds }
            .minOrNull()
            ?.let { (it / 60L).coerceAtLeast(15L) }
            ?: 15L

        val constraints = Constraints.Builder()
            .setRequiredNetworkType(NetworkType.CONNECTED)
            .setRequiresBatteryNotLow(true)
            .build()

        val request = PeriodicWorkRequestBuilder<NativePrefetchPeriodicWorker>(
            minIntervalMinutes,
            TimeUnit.MINUTES,
        )
            .setConstraints(constraints)
            .build()

        workManager.enqueueUniquePeriodicWork(
            PERIODIC_WORK_NAME,
            ExistingPeriodicWorkPolicy.UPDATE,
            request,
        )
    }

    fun cancelAllWork() {
        WorkManager.getInstance(appContext).cancelUniqueWork(PERIODIC_WORK_NAME)
    }

    companion object {
        const val PERIODIC_WORK_NAME: String = "dev.nativeprefetch.periodic_prefetch"

        @Volatile
        private var instance: NativePrefetchRuntime? = null

        fun getInstance(context: Context): NativePrefetchRuntime {
            instance?.let { return it }
            return synchronized(this) {
                instance ?: NativePrefetchRuntime(context.applicationContext).also {
                    instance = it
                }
            }
        }
    }
}
