/// Platform interface for `native_prefetch` (`docs/SPEC.md` §6).
library;

import 'package:plugin_platform_interface/plugin_platform_interface.dart';

import 'src/platform/native_prefetch_api.g.dart';
import 'src/platform/pigeon_native_prefetch_platform.dart';

export 'src/platform/native_prefetch_api.g.dart';

/// Abstract platform bridge implemented by [PigeonNativePrefetchPlatform] and
/// mockable in unit tests via `MockPlatformInterfaceMixin`.
abstract class NativePrefetchPlatform extends PlatformInterface {
  NativePrefetchPlatform() : super(token: _token);

  static final Object _token = Object();

  static NativePrefetchPlatform _instance = PigeonNativePrefetchPlatform();

  /// The default [NativePrefetchPlatform] instance (backed by Pigeon).
  static NativePrefetchPlatform get instance => _instance;

  static set instance(NativePrefetchPlatform instance) {
    PlatformInterface.verifyToken(instance, _token);
    _instance = instance;
  }

  Future<AttachResult> attach(AttachRequest request) {
    throw UnimplementedError('attach() has not been implemented.');
  }

  Future<void> configure(ConfigureRequest request) {
    throw UnimplementedError('configure() has not been implemented.');
  }

  Future<void> setDefaultHeaders(Map<String, String> headers) {
    throw UnimplementedError('setDefaultHeaders() has not been implemented.');
  }

  Future<void> setUserScope(String? userScope) {
    throw UnimplementedError('setUserScope() has not been implemented.');
  }

  Future<void> setStaticAuthHeaders(Map<String, String> headers) {
    throw UnimplementedError(
      'setStaticAuthHeaders() has not been implemented.',
    );
  }

  Future<void> setManagedAuth(ManagedAuthRequest request) {
    throw UnimplementedError('setManagedAuth() has not been implemented.');
  }

  Future<AuthSnapshotMessage> getAuthSnapshot() {
    throw UnimplementedError('getAuthSnapshot() has not been implemented.');
  }

  Future<AuthSnapshotMessage> refreshAccessToken(int expectedGeneration) {
    throw UnimplementedError('refreshAccessToken() has not been implemented.');
  }

  Future<void> writeEntry(WriteEntryRequest request) {
    throw UnimplementedError('writeEntry() has not been implemented.');
  }

  Future<void> clearAll() {
    throw UnimplementedError('clearAll() has not been implemented.');
  }

  Future<PrefetchStatsMessage> getStats() {
    throw UnimplementedError('getStats() has not been implemented.');
  }

  Future<List<PrefetchLogEntryMessage>> getRecentLogs(int limit) {
    throw UnimplementedError('getRecentLogs() has not been implemented.');
  }

  Future<PrefetchTriggerResultMessage> triggerManualPrefetch(
    String endpointId,
    Map<String, String> params,
  ) {
    throw UnimplementedError(
      'triggerManualPrefetch() has not been implemented.',
    );
  }
}
