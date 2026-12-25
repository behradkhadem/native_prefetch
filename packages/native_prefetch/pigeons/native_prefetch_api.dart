import 'package:pigeon/pigeon.dart';

@ConfigurePigeon(
  PigeonOptions(
    dartOut: 'lib/src/platform/native_prefetch_api.g.dart',
    dartOptions: DartOptions(),
    kotlinOut:
        'android/src/main/kotlin/dev/nativeprefetch/native_prefetch/NativePrefetchApi.g.kt',
    kotlinOptions: KotlinOptions(
      package: 'dev.nativeprefetch.native_prefetch',
      errorClassName: 'NativePrefetchFlutterError',
    ),
    swiftOut:
        'ios/native_prefetch/Sources/native_prefetch/NativePrefetchApi.g.swift',
    swiftOptions: SwiftOptions(
      errorClassName: 'NativePrefetchPigeonError',
    ),
  ),
)
/// Request payload for Phase A1 critical-path [NativePrefetchHostApi.attach].
class AttachRequest {
  AttachRequest({
    this.iosAppGroupId,
    this.iosKeychainAccessGroup,
    required this.encryptBodiesAtRest,
  });

  final String? iosAppGroupId;
  final String? iosKeychainAccessGroup;
  final bool encryptBodiesAtRest;
}

/// Result returned by [NativePrefetchHostApi.attach].
class AttachResult {
  AttachResult({
    required this.cacheDirPath,
    required this.configDirPath,
    this.unwrappedDekBytes,
  });

  final String cacheDirPath;
  final String configDirPath;
  final Uint8List? unwrappedDekBytes;
}

/// Request payload for Phase A2 [NativePrefetchHostApi.configure].
class ConfigureRequest {
  ConfigureRequest({
    required this.manifestJson,
    required this.manifestSha256,
  });

  final String manifestJson;
  final String manifestSha256;
}

/// Request payload for Mode 2 [NativePrefetchHostApi.setManagedAuth].
class ManagedAuthRequest {
  ManagedAuthRequest({
    required this.accessToken,
    this.refreshUrl,
    this.refreshMethod,
    this.refreshBodyTemplateJson,
    this.refreshToken,
    this.accessTokenJsonPath,
    this.refreshTokenJsonPath,
  });

  final String accessToken;
  final String? refreshUrl;
  final String? refreshMethod;
  final String? refreshBodyTemplateJson;
  final String? refreshToken;
  final String? accessTokenJsonPath;
  final String? refreshTokenJsonPath;
}

/// Snapshot of the Mode 2 native auth vault state.
class AuthSnapshotMessage {
  AuthSnapshotMessage({
    this.accessToken,
    required this.tokenGeneration,
  });

  final String? accessToken;
  final int tokenGeneration;
}

/// Guarded foreground write-through request (iOS `beginBackgroundTask`).
class WriteEntryRequest {
  WriteEntryRequest({
    required this.cacheKey,
    required this.endpointId,
    required this.metadataJson,
    required this.bodyBytes,
  });

  final String cacheKey;
  final String endpointId;
  final String metadataJson;
  final Uint8List bodyBytes;
}

/// Summary statistics for the shared `.npf` cache and backoff state.
class PrefetchStatsMessage {
  PrefetchStatsMessage({
    required this.entryCount,
    required this.totalCacheBytes,
    required this.backoffHostCount,
    this.lastPrefetchTimestampMs,
  });

  final int entryCount;
  final int totalCacheBytes;
  final int backoffHostCount;
  final int? lastPrefetchTimestampMs;
}

/// PII-redacted diagnostic log record from `logs/<timestamp>_<uuid>.json`.
class PrefetchLogEntryMessage {
  PrefetchLogEntryMessage({
    required this.timestampMs,
    required this.endpointId,
    required this.urlTemplateRedacted,
    this.statusCode,
    required this.latencyMs,
    required this.bodyBytes,
    required this.source,
    required this.outcome,
    this.errorCode,
  });

  final int timestampMs;
  final String endpointId;
  final String urlTemplateRedacted;
  final int? statusCode;
  final int latencyMs;
  final int bodyBytes;
  final String source;
  final String outcome;
  final String? errorCode;
}

/// Result of a manual debug prefetch trigger.
class PrefetchTriggerResultMessage {
  PrefetchTriggerResultMessage({
    required this.endpointId,
    required this.outcome,
    this.statusCode,
    this.errorCode,
    required this.latencyMs,
    required this.bodyBytes,
  });

  final String endpointId;
  final String outcome;
  final int? statusCode;
  final String? errorCode;
  final int latencyMs;
  final int bodyBytes;
}

/// Typed platform host API for `native_prefetch` (see `docs/SPEC.md` §6).
@HostApi()
abstract class NativePrefetchHostApi {
  @async
  AttachResult attach(AttachRequest request);

  @async
  void configure(ConfigureRequest request);

  @async
  void setDefaultHeaders(Map<String, String> headers);

  @async
  void setUserScope(String? userScope);

  @async
  void setStaticAuthHeaders(Map<String, String> headers);

  @async
  void setManagedAuth(ManagedAuthRequest request);

  @async
  AuthSnapshotMessage getAuthSnapshot();

  @async
  AuthSnapshotMessage refreshAccessToken(int expectedGeneration);

  @async
  void writeEntry(WriteEntryRequest request);

  @async
  void clearAll();

  @async
  PrefetchStatsMessage getStats();

  @async
  List<PrefetchLogEntryMessage> getRecentLogs(int limit);

  @async
  PrefetchTriggerResultMessage triggerManualPrefetch(
    String endpointId,
    Map<String, String> params,
  );
}
