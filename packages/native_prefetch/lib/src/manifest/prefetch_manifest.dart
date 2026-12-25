/// Global configuration, endpoint manifest, and diagnostic models (`docs/SPEC.md` §3.3 & §6).
library;

import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:meta/meta.dart';

import '../cache/jcs.dart';

/// Global runtime configuration persisted in `manifest.json`.
@immutable
class NativePrefetchConfig {
  const NativePrefetchConfig({
    this.maxCacheSizeMb = 50,
    this.allowTokenRefreshInExtension = false,
    this.enableDebugLogs = false,
    this.encryptBodiesAtRest = true,
  });

  /// Maximum purgeable cache directory budget in megabytes.
  final int maxCacheSizeMb;

  /// Whether iOS `UNNotificationServiceExtension` is allowed to run OAuth2
  /// token refresh on 401. Defaults to `false` to prevent cross-process refresh
  /// token races.
  final bool allowTokenRefreshInExtension;

  /// Whether PII-redacted diagnostic logs should be emitted aggressively.
  final bool enableDebugLogs;

  /// Whether `.npf` response bodies are encrypted at rest with AES-256-GCM.
  final bool encryptBodiesAtRest;

  Map<String, Object?> toJson() => <String, Object?>{
    'maxCacheSizeMb': maxCacheSizeMb,
    'allowTokenRefreshInExtension': allowTokenRefreshInExtension,
    'enableDebugLogs': enableDebugLogs,
    'encryptBodiesAtRest': encryptBodiesAtRest,
  };
}

/// HTTP methods supported by `native_prefetch`.
enum PrefetchHttpMethod {
  get('GET'),
  head('HEAD'),
  post('POST');

  const PrefetchHttpMethod(this.wireValue);

  final String wireValue;
}

/// Trigger type for a [PrefetchEndpoint].
enum PrefetchTriggerKind {
  scheduled('scheduled'),
  onPush('on_push');

  const PrefetchTriggerKind(this.wireValue);

  final String wireValue;
}

/// Declarative endpoint allowlist entry persisted in `manifest.json`.
@immutable
class PrefetchEndpoint {
  const PrefetchEndpoint._({
    required this.id,
    required this.method,
    required this.trigger,
    required this.urlTemplate,
    required this.ttl,
    this.interval,
    this.requiresAuth = false,
    this.varyHeaders = const <String>[],
    this.paramValidators = const <String, RegExp>{},
    this.bodyTemplate,
    this.jitter = Duration.zero,
    this.minRefreshGap = Duration.zero,
  });

  /// Periodic OS-scheduled `GET` endpoint (`WorkManager` / `BGAppRefreshTask`).
  factory PrefetchEndpoint.scheduled({
    required String id,
    required String url,
    required Duration interval,
    required Duration ttl,
    bool requiresAuth = false,
    List<String> varyHeaders = const <String>[],
    Duration jitter = Duration.zero,
    Duration minRefreshGap = Duration.zero,
  }) {
    return PrefetchEndpoint._(
      id: id,
      method: PrefetchHttpMethod.get,
      trigger: PrefetchTriggerKind.scheduled,
      urlTemplate: url,
      ttl: ttl,
      interval: interval,
      requiresAuth: requiresAuth,
      varyHeaders: varyHeaders,
      jitter: jitter,
      minRefreshGap: minRefreshGap,
    );
  }

  /// Push-triggered allowlisted `GET` URL template.
  factory PrefetchEndpoint.onPush({
    required String id,
    required String urlTemplate,
    required Duration ttl,
    Map<String, RegExp> paramValidators = const <String, RegExp>{},
    bool requiresAuth = false,
    List<String> varyHeaders = const <String>[],
    Duration jitter = Duration.zero,
    Duration minRefreshGap = Duration.zero,
  }) {
    return PrefetchEndpoint._(
      id: id,
      method: PrefetchHttpMethod.get,
      trigger: PrefetchTriggerKind.onPush,
      urlTemplate: urlTemplate,
      ttl: ttl,
      requiresAuth: requiresAuth,
      varyHeaders: varyHeaders,
      paramValidators: paramValidators,
      jitter: jitter,
      minRefreshGap: minRefreshGap,
    );
  }

  /// Push-triggered allowlisted `POST` JSON endpoint (canonicalized via RFC 8785 JCS).
  factory PrefetchEndpoint.onPushPost({
    required String id,
    required String urlTemplate,
    required Map<String, Object?> bodyTemplate,
    required Duration ttl,
    Map<String, RegExp> paramValidators = const <String, RegExp>{},
    bool requiresAuth = false,
    List<String> varyHeaders = const <String>[],
    Duration jitter = Duration.zero,
    Duration minRefreshGap = Duration.zero,
  }) {
    return PrefetchEndpoint._(
      id: id,
      method: PrefetchHttpMethod.post,
      trigger: PrefetchTriggerKind.onPush,
      urlTemplate: urlTemplate,
      ttl: ttl,
      requiresAuth: requiresAuth,
      varyHeaders: varyHeaders,
      paramValidators: paramValidators,
      bodyTemplate: bodyTemplate,
      jitter: jitter,
      minRefreshGap: minRefreshGap,
    );
  }

  final String id;
  final PrefetchHttpMethod method;
  final PrefetchTriggerKind trigger;
  final String urlTemplate;
  final Duration ttl;
  final Duration? interval;
  final bool requiresAuth;
  final List<String> varyHeaders;
  final Map<String, RegExp> paramValidators;
  final Map<String, Object?>? bodyTemplate;
  final Duration jitter;
  final Duration minRefreshGap;

  Map<String, Object?> toJson() {
    final List<String> sortedVary = List<String>.from(varyHeaders)..sort();
    final List<String> sortedValidatorKeys = paramValidators.keys.toList()
      ..sort();
    final Map<String, String> validatorsJson = <String, String>{
      for (final String k in sortedValidatorKeys)
        k: paramValidators[k]!.pattern,
    };

    return <String, Object?>{
      'id': id,
      'method': method.wireValue,
      'trigger': trigger.wireValue,
      'urlTemplate': urlTemplate,
      'ttlSeconds': ttl.inSeconds,
      'intervalSeconds': interval?.inSeconds,
      'requiresAuth': requiresAuth,
      'varyHeaders': sortedVary,
      'paramValidators': validatorsJson,
      'bodyTemplate': bodyTemplate,
      'jitterMs': jitter.inMilliseconds,
      'minRefreshGapSeconds': minRefreshGap.inSeconds,
    };
  }
}

/// Deterministic `manifest.json` builder and SHA-256 fingerprint generator.
abstract final class PrefetchManifestSerializer {
  static const int schemaVersion = 1;

  /// Builds the canonical `manifest.json` document and its deterministic
  /// `manifestSha256` hash (computed over the RFC 8785 JCS payload).
  static ({String manifestJson, String manifestSha256}) serialize({
    required NativePrefetchConfig config,
    required List<PrefetchEndpoint> endpoints,
    required String userScope,
  }) {
    final List<PrefetchEndpoint> sortedEndpoints =
        List<PrefetchEndpoint>.from(endpoints)
          ..sort((PrefetchEndpoint a, PrefetchEndpoint b) => a.id.compareTo(b.id));

    final Map<String, Object?> hashablePayload = <String, Object?>{
      'schemaVersion': schemaVersion,
      'config': config.toJson(),
      'userScope': userScope,
      'endpoints': sortedEndpoints
          .map((PrefetchEndpoint e) => e.toJson())
          .toList(growable: false),
    };

    final String canonicalPayload = JcsSerializer.canonicalize(hashablePayload);
    final String manifestSha256 = sha256
        .convert(utf8.encode(canonicalPayload))
        .toString();

    final Map<String, Object?> fullDocument = <String, Object?>{
      'schemaVersion': schemaVersion,
      'manifestSha256': manifestSha256,
      'config': config.toJson(),
      'userScope': userScope,
      'endpoints': sortedEndpoints
          .map((PrefetchEndpoint e) => e.toJson())
          .toList(growable: false),
    };

    return (
      manifestJson: jsonEncode(fullDocument),
      manifestSha256: manifestSha256,
    );
  }
}

/// Summary statistics for the shared `.npf` cache and backoff state.
@immutable
class PrefetchStats {
  const PrefetchStats({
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
@immutable
class PrefetchLogEntry {
  const PrefetchLogEntry({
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
@immutable
class PrefetchTriggerResult {
  const PrefetchTriggerResult({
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
