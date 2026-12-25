/// Global configuration and endpoint manifest contracts.
library;

import 'package:meta/meta.dart';

/// Global runtime configuration persisted in `manifest.json`.
@immutable
class NativePrefetchConfig {
  const NativePrefetchConfig({
    this.maxCacheSizeMb = 50,
    this.allowTokenRefreshInExtension = false,
    this.enableDebugLogs = false,
  });

  /// Maximum purgeable cache directory budget in megabytes.
  final int maxCacheSizeMb;

  /// Whether iOS `UNNotificationServiceExtension` is allowed to run OAuth2
  /// token refresh on 401. Defaults to `false` to prevent cross-process refresh
  /// token races.
  final bool allowTokenRefreshInExtension;

  /// Whether PII-redacted diagnostic logs should be emitted aggressively.
  final bool enableDebugLogs;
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
  scheduled,
  onPush,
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
}
