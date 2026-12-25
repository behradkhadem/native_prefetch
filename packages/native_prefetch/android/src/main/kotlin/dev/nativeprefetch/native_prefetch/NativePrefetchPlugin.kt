package dev.nativeprefetch.native_prefetch

import android.content.Context
import android.os.Handler
import android.os.Looper
import io.flutter.embedding.engine.plugins.FlutterPlugin
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.launch

/**
 * Android Flutter plugin entry point for `native_prefetch`.
 *
 * Binds all 13 Pigeon [NativePrefetchHostApi] methods to [NativePrefetchRuntime],
 * running storage, crypto, and network work off the main thread on [Dispatchers.IO]
 * and dispatching Pigeon callbacks back on the Android main looper.
 */
class NativePrefetchPlugin : FlutterPlugin, NativePrefetchHostApi {
    private var appContext: Context? = null
    private var scope: CoroutineScope? = null
    private val mainHandler = Handler(Looper.getMainLooper())

    override fun onAttachedToEngine(flutterPluginBinding: FlutterPlugin.FlutterPluginBinding) {
        appContext = flutterPluginBinding.applicationContext
        scope = CoroutineScope(SupervisorJob() + Dispatchers.IO)
        NativePrefetchHostApi.setUp(flutterPluginBinding.binaryMessenger, this)
    }

    override fun onDetachedFromEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        NativePrefetchHostApi.setUp(binding.binaryMessenger, null)
        scope?.cancel()
        scope = null
        appContext = null
    }

    private fun requireRuntime(): NativePrefetchRuntime {
        val ctx = appContext ?: throw NativePrefetchFlutterError(
            "NOT_ATTACHED",
            "NativePrefetchPlugin is not attached to a FlutterEngine.",
            null,
        )
        return NativePrefetchRuntime.getInstance(ctx)
    }

    private fun <T> launchIo(
        callback: (Result<T>) -> Unit,
        block: suspend (NativePrefetchRuntime) -> T,
    ) {
        val currentScope = scope
        if (currentScope == null) {
            callback(
                Result.failure(
                    NativePrefetchFlutterError(
                        "NOT_ATTACHED",
                        "NativePrefetchPlugin is detached.",
                        null,
                    ),
                ),
            )
            return
        }
        currentScope.launch {
            val result = try {
                val rt = requireRuntime()
                Result.success(block(rt))
            } catch (e: NativePrefetchFlutterError) {
                Result.failure(e)
            } catch (e: Throwable) {
                Result.failure(
                    NativePrefetchFlutterError(
                        "NATIVE_ERROR",
                        e.message ?: e.javaClass.simpleName,
                        null,
                    ),
                )
            }
            mainHandler.post { callback(result) }
        }
    }

    override fun attach(request: AttachRequest, callback: (Result<AttachResult>) -> Unit) {
        launchIo(callback) { rt ->
            rt.diskStore.ensureDirectories()
            val dek = if (request.encryptBodiesAtRest) {
                rt.vault.getOrCreateDek()
            } else {
                null
            }
            AttachResult(
                cacheDirPath = rt.diskStore.cacheRoot.absolutePath,
                configDirPath = rt.diskStore.configRoot.absolutePath,
                unwrappedDekBytes = dek,
            )
        }
    }

    override fun configure(request: ConfigureRequest, callback: (Result<Unit>) -> Unit) {
        launchIo(callback) { rt ->
            val changed = rt.diskStore.writeManifestIfChanged(
                manifestJson = request.manifestJson,
                manifestSha256 = request.manifestSha256,
            )
            if (changed) {
                rt.reconcilePeriodicSchedule()
            }
        }
    }

    override fun setDefaultHeaders(headers: Map<String, String>, callback: (Result<Unit>) -> Unit) {
        launchIo(callback) { rt ->
            rt.diskStore.writeRuntimeHeaders(headers)
        }
    }

    override fun setUserScope(userScope: String?, callback: (Result<Unit>) -> Unit) {
        launchIo(callback) { rt ->
            rt.diskStore.updateUserScope(userScope)
        }
    }

    override fun setStaticAuthHeaders(
        headers: Map<String, String>,
        callback: (Result<Unit>) -> Unit,
    ) {
        launchIo(callback) { rt ->
            rt.vault.setStaticAuthHeaders(headers)
        }
    }

    override fun setManagedAuth(request: ManagedAuthRequest, callback: (Result<Unit>) -> Unit) {
        launchIo(callback) { rt ->
            rt.vault.setManagedAuth(
                ManagedAuthState(
                    accessToken = request.accessToken,
                    refreshUrl = request.refreshUrl,
                    refreshMethod = request.refreshMethod ?: "POST",
                    refreshBodyTemplateJson = request.refreshBodyTemplateJson,
                    refreshToken = request.refreshToken,
                    accessTokenJsonPath = request.accessTokenJsonPath ?: "access_token",
                    refreshTokenJsonPath = request.refreshTokenJsonPath ?: "refresh_token",
                ),
            )
        }
    }

    override fun getAuthSnapshot(callback: (Result<AuthSnapshotMessage>) -> Unit) {
        launchIo(callback) { rt ->
            val snap = rt.vault.getAuthSnapshot()
            AuthSnapshotMessage(
                accessToken = snap.accessToken,
                tokenGeneration = snap.tokenGeneration,
            )
        }
    }

    override fun refreshAccessToken(
        expectedGeneration: Long,
        callback: (Result<AuthSnapshotMessage>) -> Unit,
    ) {
        launchIo(callback) { rt ->
            val snap = rt.authCoordinator.refreshAccessToken(expectedGeneration)
            AuthSnapshotMessage(
                accessToken = snap.accessToken,
                tokenGeneration = snap.tokenGeneration,
            )
        }
    }

    override fun writeEntry(request: WriteEntryRequest, callback: (Result<Unit>) -> Unit) {
        launchIo(callback) { rt ->
            val manifest = rt.diskStore.readManifest()
            val encrypt = manifest?.config?.encryptBodiesAtRest ?: true
            val maxMb = manifest?.config?.maxCacheSizeMb ?: 50
            val dek = if (encrypt) rt.vault.getOrCreateDek() else null
            rt.diskStore.writeEntryRawMetadata(
                cacheKey = request.cacheKey,
                endpointId = request.endpointId,
                metadataJson = request.metadataJson,
                bodyBytes = request.bodyBytes,
                dekBytes = dek,
                maxCacheSizeMb = maxMb,
            )
        }
    }

    override fun clearAll(callback: (Result<Unit>) -> Unit) {
        launchIo(callback) { rt ->
            rt.cancelAllWork()
            rt.vault.clearAll()
            rt.diskStore.clearCacheAndBackoff()
        }
    }

    override fun getStats(callback: (Result<PrefetchStatsMessage>) -> Unit) {
        launchIo(callback) { rt ->
            rt.diskStore.getStats()
        }
    }

    override fun getRecentLogs(
        limit: Long,
        callback: (Result<List<PrefetchLogEntryMessage>>) -> Unit,
    ) {
        launchIo(callback) { rt ->
            rt.diskStore.readRecentLogs(limit.toInt()).map { rec ->
                PrefetchLogEntryMessage(
                    timestampMs = rec.timestampMs,
                    endpointId = rec.endpointId,
                    urlTemplateRedacted = rec.urlTemplateRedacted,
                    statusCode = rec.statusCode?.toLong(),
                    latencyMs = rec.latencyMs,
                    bodyBytes = rec.bodyBytes,
                    source = rec.source,
                    outcome = rec.outcome,
                    errorCode = rec.errorCode,
                )
            }
        }
    }

    override fun triggerManualPrefetch(
        endpointId: String,
        params: Map<String, String>,
        callback: (Result<PrefetchTriggerResultMessage>) -> Unit,
    ) {
        launchIo(callback) { rt ->
            val res = rt.engine.prefetchEndpoint(
                endpointId = endpointId,
                params = params,
                source = "foreground",
            )
            PrefetchTriggerResultMessage(
                endpointId = res.endpointId,
                outcome = res.outcome,
                statusCode = res.statusCode?.toLong(),
                errorCode = res.errorCode,
                latencyMs = res.latencyMs,
                bodyBytes = res.bodyBytes,
            )
        }
    }
}
