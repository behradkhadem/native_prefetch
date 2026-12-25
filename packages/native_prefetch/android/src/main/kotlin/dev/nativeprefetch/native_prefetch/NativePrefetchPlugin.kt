package dev.nativeprefetch.native_prefetch

import io.flutter.embedding.engine.plugins.FlutterPlugin

/**
 * Android Flutter plugin entry point for `native_prefetch`.
 *
 * Phase 1 binds the generated Pigeon [NativePrefetchHostApi] with stubs.
 * Full Android native engine, Tink vault, AuthRefreshCoordinator, FCM receiver,
 * and WorkManager scheduling are implemented in Phase 2.
 */
class NativePrefetchPlugin : FlutterPlugin, NativePrefetchHostApi {
    private var binding: FlutterPlugin.FlutterPluginBinding? = null

    override fun onAttachedToEngine(flutterPluginBinding: FlutterPlugin.FlutterPluginBinding) {
        binding = flutterPluginBinding
        NativePrefetchHostApi.setUp(flutterPluginBinding.binaryMessenger, this)
    }

    override fun onDetachedFromEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        NativePrefetchHostApi.setUp(binding.binaryMessenger, null)
        this.binding = null
    }

    private fun <T> notImplemented(method: String, callback: (Result<T>) -> Unit) {
        callback(
            Result.failure(
                NativePrefetchFlutterError(
                    "UNIMPLEMENTED",
                    "Android native implementation for '$method' is scheduled for Phase 2.",
                    null,
                ),
            ),
        )
    }

    override fun attach(request: AttachRequest, callback: (Result<AttachResult>) -> Unit) =
        notImplemented("attach", callback)

    override fun configure(request: ConfigureRequest, callback: (Result<Unit>) -> Unit) =
        notImplemented("configure", callback)

    override fun setDefaultHeaders(headers: Map<String, String>, callback: (Result<Unit>) -> Unit) =
        notImplemented("setDefaultHeaders", callback)

    override fun setUserScope(userScope: String?, callback: (Result<Unit>) -> Unit) =
        notImplemented("setUserScope", callback)

    override fun setStaticAuthHeaders(
        headers: Map<String, String>,
        callback: (Result<Unit>) -> Unit,
    ) = notImplemented("setStaticAuthHeaders", callback)

    override fun setManagedAuth(request: ManagedAuthRequest, callback: (Result<Unit>) -> Unit) =
        notImplemented("setManagedAuth", callback)

    override fun getAuthSnapshot(callback: (Result<AuthSnapshotMessage>) -> Unit) =
        notImplemented("getAuthSnapshot", callback)

    override fun refreshAccessToken(
        expectedGeneration: Long,
        callback: (Result<AuthSnapshotMessage>) -> Unit,
    ) = notImplemented("refreshAccessToken", callback)

    override fun writeEntry(request: WriteEntryRequest, callback: (Result<Unit>) -> Unit) =
        notImplemented("writeEntry", callback)

    override fun clearAll(callback: (Result<Unit>) -> Unit) =
        notImplemented("clearAll", callback)

    override fun getStats(callback: (Result<PrefetchStatsMessage>) -> Unit) =
        notImplemented("getStats", callback)

    override fun getRecentLogs(
        limit: Long,
        callback: (Result<List<PrefetchLogEntryMessage>>) -> Unit,
    ) = notImplemented("getRecentLogs", callback)

    override fun triggerManualPrefetch(
        endpointId: String,
        params: Map<String, String>,
        callback: (Result<PrefetchTriggerResultMessage>) -> Unit,
    ) = notImplemented("triggerManualPrefetch", callback)
}
