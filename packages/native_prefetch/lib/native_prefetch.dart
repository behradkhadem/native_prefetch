/// Zero-engine native background HTTP prefetching and atomic shared disk
/// caching for Flutter.
library;

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:meta/meta.dart';

import 'native_prefetch_platform_interface.dart';
import 'src/auth/auth_models.dart';
import 'src/cache/canonicalizer.dart';
import 'src/cache/npf_models.dart';
import 'src/cache/npf_store.dart';
import 'src/manifest/prefetch_manifest.dart';
import 'src/policy/prefetch_policy.dart';

export 'src/auth/auth_models.dart';
export 'src/cache/canonicalizer.dart';
export 'src/cache/jcs.dart';
export 'src/cache/npf_codec.dart';
export 'src/cache/npf_format.dart';
export 'src/cache/npf_models.dart';
export 'src/cache/npf_store.dart';
export 'src/manifest/prefetch_manifest.dart';
export 'src/policy/prefetch_policy.dart';
export 'src/ui/inspector_sheet.dart';

/// Main entry point for configuring and interacting with `native_prefetch`.
class NativePrefetch {
  NativePrefetch._();

  /// Header name used to pass a per-request [PrefetchPolicy] override.
  static const String policyHeader = NativePrefetchHeaders.policyHeader;

  static AttachRequest? _lastAttachRequest;
  static String? _cacheDirPath;
  static String? _configDirPath;
  static Uint8List? _unwrappedDekBytes;
  static NpfCacheStore? _store;
  static String _userScope = 'anonymous';
  static Map<String, String> _defaultHeaders = const <String, String>{};
  static Future<void>? _lazyReattachInFlight;

  /// Whether [attach] has completed and direct `dart:io` reads are ready.
  static bool get isAttached => _store != null;

  /// Current resolved `<cache_root>` path, if attached.
  static String? get cacheDirPath => _cacheDirPath;

  /// Current resolved `<config_root>` path, if attached.
  static String? get configDirPath => _configDirPath;

  /// Active user scope (`"anonymous"` or SHA-256 hex of `userId`).
  static String get userScope => _userScope;

  /// Synced default headers used for `varyHeaders` key parity.
  static Map<String, String> get defaultHeaders => _defaultHeaders;

  /// Direct `dart:io` cache store, available after [attach].
  static NpfCacheStore? get store => _store;

  /// Phase A1 critical-path startup (`docs/SPEC.md` §2.1, `< 3 ms`).
  ///
  /// Issues one lightweight Pigeon RPC returning `<cache_root>`, `<config_root>`,
  /// and the optional unwrapped AES-256-GCM DEK so foreground adapters can read
  /// `.npf` entries immediately via `dart:io`.
  static Future<void> attach({
    String? iosAppGroupId,
    String? iosKeychainAccessGroup,
    bool encryptBodiesAtRest = true,
  }) async {
    final AttachRequest request = AttachRequest(
      iosAppGroupId: iosAppGroupId,
      iosKeychainAccessGroup: iosKeychainAccessGroup,
      encryptBodiesAtRest: encryptBodiesAtRest,
    );
    _lastAttachRequest = request;

    final AttachResult result = await NativePrefetchPlatform.instance.attach(
      request,
    );
    _cacheDirPath = result.cacheDirPath;
    _configDirPath = result.configDirPath;
    _unwrappedDekBytes = result.unwrappedDekBytes;
    _store = NpfCacheStore(cacheDirPath: result.cacheDirPath);
  }

  /// Phase A2 deferred startup (`docs/SPEC.md` §2.2).
  ///
  /// Serializes [config] and [endpoints] deterministically and computes
  /// `manifestSha256`. If the persisted `<config_root>/manifest.json` already
  /// matches `manifestSha256`, skips native IPC and disk writes (no-op fast path).
  static Future<void> configure({
    required NativePrefetchConfig config,
    required List<PrefetchEndpoint> endpoints,
  }) async {
    final ({String manifestJson, String manifestSha256}) serialized =
        PrefetchManifestSerializer.serialize(
          config: config,
          endpoints: endpoints,
          userScope: _userScope,
        );

    final String? persistedHash = await _readPersistedManifestSha256();
    if (persistedHash == serialized.manifestSha256) {
      return;
    }

    await NativePrefetchPlatform.instance.configure(
      ConfigureRequest(
        manifestJson: serialized.manifestJson,
        manifestSha256: serialized.manifestSha256,
      ),
    );
  }

  /// Atomically persists `<config_root>/runtime_headers.json` so background
  /// native requests compute identical `varyHeaders` keys (`docs/SPEC.md` §2.3).
  static Future<void> setDefaultHeaders(Map<String, String> headers) async {
    _defaultHeaders = Map<String, String>.unmodifiable(headers);
    await NativePrefetchPlatform.instance.setDefaultHeaders(
      Map<String, String>.from(headers),
    );
  }

  /// Updates the active user scope (`"anonymous"` when null/empty, else
  /// `hex(SHA256(utf8(userId)))`).
  static Future<void> setUserScope(String? userId) async {
    final String scope = RequestCanonicalizer.hashUserScope(userId);
    _userScope = scope;
    await NativePrefetchPlatform.instance.setUserScope(scope);
  }

  /// Mode 1 auth: stores scoped static headers in Keychain / Tink vault.
  static Future<void> setStaticAuthHeaders(Map<String, String> headers) {
    return NativePrefetchPlatform.instance.setStaticAuthHeaders(
      Map<String, String>.from(headers),
    );
  }

  /// Mode 2 auth: stores managed OAuth2 bearer token + optional refresh config
  /// in Keychain / Tink vault and increments native `tokenGeneration`.
  static Future<void> setManagedAuth(AuthCredentials credentials) {
    final TokenRefreshConfig? refresh = credentials.refreshConfig;
    return NativePrefetchPlatform.instance.setManagedAuth(
      ManagedAuthRequest(
        accessToken: credentials.accessToken,
        refreshUrl: refresh?.url,
        refreshMethod: refresh?.method,
        refreshBodyTemplateJson: refresh == null
            ? null
            : jsonEncode(refresh.bodyTemplate),
        refreshToken: refresh?.refreshToken,
        accessTokenJsonPath: refresh?.accessTokenJsonPath,
        refreshTokenJsonPath: refresh?.refreshTokenJsonPath,
      ),
    );
  }

  /// Mode 2 auth: returns the current native vault access token & generation.
  static Future<AuthSnapshot> getAuthSnapshot() async {
    final AuthSnapshotMessage msg = await NativePrefetchPlatform.instance
        .getAuthSnapshot();
    return AuthSnapshot(
      accessToken: msg.accessToken,
      tokenGeneration: msg.tokenGeneration,
    );
  }

  /// Mode 2 auth: routes a `401` token refresh through native's single-flight
  /// `AuthRefreshCoordinator` with double-checked locking on [expectedGeneration].
  static Future<AuthSnapshot> refreshAccessToken({
    required int expectedGeneration,
  }) async {
    final AuthSnapshotMessage msg = await NativePrefetchPlatform.instance
        .refreshAccessToken(expectedGeneration);
    return AuthSnapshot(
      accessToken: msg.accessToken,
      tokenGeneration: msg.tokenGeneration,
    );
  }

  /// O(k) tag-based endpoint invalidation (`docs/SPEC.md` §4.4).
  ///
  /// Lists only `tags/<endpointId>/` and deletes matching entries without
  /// opening any `.npf` file.
  static Future<int> invalidateEndpoint(String endpointId) async {
    final NpfCacheStore? currentStore = _store;
    if (currentStore == null) {
      return 0;
    }
    return currentStore.invalidateEndpoint(endpointId);
  }

  /// Reads an `.npf` entry directly via `dart:io`, with hot-restart lazy DEK
  /// recovery (`docs/SPEC.md` §2.1): if an encrypted entry is encountered while
  /// the in-memory DEK is null, lazily re-invokes `attach()` once and retries.
  static Future<NpfReadResult> readCachedEntry(
    String cacheKey, {
    bool consumeOnce = false,
    bool allowExpired = false,
    int? nowMs,
  }) async {
    final NpfCacheStore? currentStore = _store;
    if (currentStore == null) {
      return const NpfReadResult(status: NpfReadStatus.miss);
    }

    NpfReadResult result = consumeOnce
        ? await currentStore.consumeOnce(
            cacheKey,
            dekBytes: _unwrappedDekBytes,
            nowMs: nowMs,
          )
        : await currentStore.readEntry(
            cacheKey,
            dekBytes: _unwrappedDekBytes,
            nowMs: nowMs,
            allowExpired: allowExpired,
          );

    if (result.status == NpfReadStatus.missingDek &&
        _unwrappedDekBytes == null &&
        _lastAttachRequest != null) {
      await _reattachOnce();
      final NpfCacheStore? refreshedStore = _store;
      if (refreshedStore != null && _unwrappedDekBytes != null) {
        result = consumeOnce
            ? await refreshedStore.consumeOnce(
                cacheKey,
                dekBytes: _unwrappedDekBytes,
                nowMs: nowMs,
              )
            : await refreshedStore.readEntry(
                cacheKey,
                dekBytes: _unwrappedDekBytes,
                nowMs: nowMs,
                allowExpired: allowExpired,
              );
      }
    }

    return result;
  }

  /// Optional guarded foreground write-through helper (wrapped in iOS
  /// `beginBackgroundTask` on native side).
  static Future<void> writeEntry({
    required String cacheKey,
    required NpfMetadata metadata,
    required Uint8List bodyBytes,
  }) {
    return NativePrefetchPlatform.instance.writeEntry(
      WriteEntryRequest(
        cacheKey: cacheKey,
        endpointId: metadata.endpointId,
        metadataJson: jsonEncode(metadata.toJson()),
        bodyBytes: bodyBytes,
      ),
    );
  }

  /// Wipes Keychain/Tink vault, deletes `entries/`, `tags/`, `logs/`,
  /// `backoff.json`, cancels OS schedules, and resets `tokenGeneration`.
  static Future<void> clearAll() async {
    _userScope = 'anonymous';
    _defaultHeaders = const <String, String>{};
    await NativePrefetchPlatform.instance.clearAll();
  }

  /// Returns cache entry count, total cache bytes, backoff host count, and
  /// last prefetch timestamp.
  static Future<PrefetchStats> getStats() async {
    final PrefetchStatsMessage msg = await NativePrefetchPlatform.instance
        .getStats();
    return PrefetchStats(
      entryCount: msg.entryCount,
      totalCacheBytes: msg.totalCacheBytes,
      backoffHostCount: msg.backoffHostCount,
      lastPrefetchTimestampMs: msg.lastPrefetchTimestampMs,
    );
  }

  /// Reads up to [limit] (max 200) PII-redacted diagnostic logs newest-first.
  static Future<List<PrefetchLogEntry>> getRecentLogs({int limit = 50}) async {
    final int clamped = limit.clamp(1, 200);
    final List<PrefetchLogEntryMessage> messages = await NativePrefetchPlatform
        .instance
        .getRecentLogs(clamped);
    return messages
        .map(
          (PrefetchLogEntryMessage m) => PrefetchLogEntry(
            timestampMs: m.timestampMs,
            endpointId: m.endpointId,
            urlTemplateRedacted: m.urlTemplateRedacted,
            statusCode: m.statusCode,
            latencyMs: m.latencyMs,
            bodyBytes: m.bodyBytes,
            source: m.source,
            outcome: m.outcome,
            errorCode: m.errorCode,
          ),
        )
        .toList(growable: false);
  }

  /// Invokes the native prefetch engine directly for debugging/inspector use.
  static Future<PrefetchTriggerResult> triggerManualPrefetch(
    String endpointId, {
    Map<String, String> params = const <String, String>{},
  }) async {
    final PrefetchTriggerResultMessage msg = await NativePrefetchPlatform
        .instance
        .triggerManualPrefetch(endpointId, Map<String, String>.from(params));
    return PrefetchTriggerResult(
      endpointId: msg.endpointId,
      outcome: msg.outcome,
      statusCode: msg.statusCode,
      errorCode: msg.errorCode,
      latencyMs: msg.latencyMs,
      bodyBytes: msg.bodyBytes,
    );
  }

  /// Lists metadata summaries of all `.npf` entries currently on disk
  /// (read-only `dart:io`, newest-first).
  static Future<List<NpfEntrySummary>> listCachedEntries() async {
    final NpfCacheStore? currentStore = _store;
    if (currentStore == null) {
      return const <NpfEntrySummary>[];
    }
    return currentStore.listEntrySummaries();
  }

  /// Reads per-host `Retry-After` backoff state from `<config_root>/backoff.json`
  /// (read-only `dart:io`).
  static Future<Map<String, BackoffHostState>> getBackoffHosts() async {
    final String? configDir = _configDirPath;
    if (configDir == null || configDir.isEmpty) {
      return const <String, BackoffHostState>{};
    }
    final String sep =
        configDir.endsWith('/') || configDir.endsWith(r'\')
            ? ''
            : Platform.pathSeparator;
    final File backoffFile = File('$configDir${sep}backoff.json');
    try {
      if (!await backoffFile.exists()) {
        return const <String, BackoffHostState>{};
      }
      final Object? decoded = jsonDecode(await backoffFile.readAsString());
      if (decoded is! Map<Object?, Object?>) {
        return const <String, BackoffHostState>{};
      }
      final Object? hostsObj = decoded['hosts'];
      if (hostsObj is! Map<Object?, Object?>) {
        return const <String, BackoffHostState>{};
      }
      final Map<String, BackoffHostState> result = <String, BackoffHostState>{};
      for (final MapEntry<Object?, Object?> entry in hostsObj.entries) {
        final Object? host = entry.key;
        final Object? value = entry.value;
        if (host is! String || value is! Map<Object?, Object?>) {
          continue;
        }
        final Object? until = value['backoffUntilMs'];
        final Object? status = value['reasonStatus'];
        if (until is int && status is int) {
          result[host] = BackoffHostState(
            host: host,
            backoffUntilMs: until,
            reasonStatus: status,
          );
        }
      }
      return result;
    } catch (_) {
      return const <String, BackoffHostState>{};
    }
  }

  /// Resets in-memory singleton state for unit tests.
  @visibleForTesting
  static void resetForTesting() {
    _lastAttachRequest = null;
    _cacheDirPath = null;
    _configDirPath = null;
    _unwrappedDekBytes = null;
    _store = null;
    _userScope = 'anonymous';
    _defaultHeaders = const <String, String>{};
    _lazyReattachInFlight = null;
  }

  /// Clears only the in-memory DEK to simulate a Flutter hot-restart in tests.
  @visibleForTesting
  static void clearDekForTesting() {
    _unwrappedDekBytes = null;
  }

  static Future<void> _reattachOnce() {
    final Future<void>? existing = _lazyReattachInFlight;
    if (existing != null) {
      return existing;
    }
    final AttachRequest? request = _lastAttachRequest;
    if (request == null) {
      return Future<void>.value();
    }
    final Future<void> future = () async {
      try {
        final AttachResult result = await NativePrefetchPlatform.instance
            .attach(request);
        _cacheDirPath = result.cacheDirPath;
        _configDirPath = result.configDirPath;
        _unwrappedDekBytes = result.unwrappedDekBytes;
        _store = NpfCacheStore(cacheDirPath: result.cacheDirPath);
      } finally {
        _lazyReattachInFlight = null;
      }
    }();
    _lazyReattachInFlight = future;
    return future;
  }

  static Future<String?> _readPersistedManifestSha256() async {
    final String? configDir = _configDirPath;
    if (configDir == null || configDir.isEmpty) {
      return null;
    }
    final String sep =
        configDir.endsWith('/') || configDir.endsWith(r'\')
            ? ''
            : Platform.pathSeparator;
    final File manifestFile = File('$configDir${sep}manifest.json');
    try {
      if (!await manifestFile.exists()) {
        return null;
      }
      final String raw = await manifestFile.readAsString();
      final Object? decoded = jsonDecode(raw);
      if (decoded is Map<Object?, Object?>) {
        final Object? sha = decoded['manifestSha256'];
        if (sha is String && sha.isNotEmpty) {
          return sha;
        }
      }
    } catch (_) {
      // Corrupt or unreadable manifest -> fall through to native configure().
    }
    return null;
  }
}
