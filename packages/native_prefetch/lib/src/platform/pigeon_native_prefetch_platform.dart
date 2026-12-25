/// Default [NativePrefetchPlatform] implementation backed by Pigeon.
library;

import '../../native_prefetch_platform_interface.dart';
import 'native_prefetch_api.g.dart';

/// Pigeon-backed implementation of [NativePrefetchPlatform].
class PigeonNativePrefetchPlatform extends NativePrefetchPlatform {
  PigeonNativePrefetchPlatform({NativePrefetchHostApi? api})
    : _api = api ?? NativePrefetchHostApi();

  final NativePrefetchHostApi _api;

  @override
  Future<AttachResult> attach(AttachRequest request) => _api.attach(request);

  @override
  Future<void> configure(ConfigureRequest request) => _api.configure(request);

  @override
  Future<void> setDefaultHeaders(Map<String, String> headers) =>
      _api.setDefaultHeaders(headers);

  @override
  Future<void> setUserScope(String? userScope) => _api.setUserScope(userScope);

  @override
  Future<void> setStaticAuthHeaders(Map<String, String> headers) =>
      _api.setStaticAuthHeaders(headers);

  @override
  Future<void> setManagedAuth(ManagedAuthRequest request) =>
      _api.setManagedAuth(request);

  @override
  Future<AuthSnapshotMessage> getAuthSnapshot() => _api.getAuthSnapshot();

  @override
  Future<AuthSnapshotMessage> refreshAccessToken(int expectedGeneration) =>
      _api.refreshAccessToken(expectedGeneration);

  @override
  Future<void> writeEntry(WriteEntryRequest request) =>
      _api.writeEntry(request);

  @override
  Future<void> clearAll() => _api.clearAll();

  @override
  Future<PrefetchStatsMessage> getStats() => _api.getStats();

  @override
  Future<List<PrefetchLogEntryMessage>> getRecentLogs(int limit) =>
      _api.getRecentLogs(limit);

  @override
  Future<PrefetchTriggerResultMessage> triggerManualPrefetch(
    String endpointId,
    Map<String, String> params,
  ) => _api.triggerManualPrefetch(endpointId, params);
}
