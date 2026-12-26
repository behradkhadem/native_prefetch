/// Data models and exceptions for `NPF1` cache entries (`docs/SPEC.md` §4).
library;

import 'dart:typed_data';

import 'package:meta/meta.dart';

import '../policy/prefetch_policy.dart';

/// Thrown when an `.npf` file fails magic, header, JSON, or AES-GCM AEAD checks.
class NpfCorruptOrTamperedException implements Exception {
  const NpfCorruptOrTamperedException(this.message, [this.cause]);

  final String message;
  final Object? cause;

  @override
  String toString() => cause == null
      ? 'NpfCorruptOrTamperedException: $message'
      : 'NpfCorruptOrTamperedException: $message ($cause)';
}

/// Thrown when an encrypted `.npf` entry is decoded without an in-memory DEK.
///
/// Foreground adapters catch this to trigger one lazy `attach()` call after
/// Flutter hot-restart.
class NpfMissingDekException implements Exception {
  const NpfMissingDekException([
    this.message = 'Encrypted NPF1 entry cannot be decrypted without a DEK.',
  ]);

  final String message;

  @override
  String toString() => 'NpfMissingDekException: $message';
}

/// Metadata header persisted as UTF-8 JSON inside every `NPF1` file (`docs/SPEC.md` §4.2).
@immutable
class NpfMetadata {
  const NpfMetadata({
    this.v = 1,
    required this.endpointId,
    required this.userScope,
    required this.method,
    required this.normalizedUrl,
    required this.statusCode,
    required this.headers,
    this.etag,
    this.lastModified,
    required this.fetchedAtMs,
    required this.expiresAtMs,
    required this.source,
  });

  final int v;
  final String endpointId;
  final String userScope;
  final String method;
  final String normalizedUrl;
  final int statusCode;

  /// Lowercased ASCII header names mapped to multi-value string lists.
  final Map<String, List<String>> headers;
  final String? etag;
  final String? lastModified;

  /// UTC epoch milliseconds when the response was fetched.
  final int fetchedAtMs;

  /// UTC epoch milliseconds when the entry expires.
  final int expiresAtMs;

  /// Execution context wire label (`ios_nse`, `android_push`, `foreground`, etc.).
  final String source;

  /// Whether this entry is expired at [nowMs].
  bool isExpired(int nowMs) => expiresAtMs <= nowMs;

  /// Elapsed whole seconds since `fetchedAtMs`, clamped at `>= 0`.
  int ageSeconds(int nowMs) {
    final int deltaMs = nowMs - fetchedAtMs;
    return deltaMs <= 0 ? 0 : deltaMs ~/ 1000;
  }

  /// Parses [source] into a known [NativePrefetchSource] if recognized.
  NativePrefetchSource? get sourceEnum {
    for (final NativePrefetchSource candidate in NativePrefetchSource.values) {
      if (candidate.wireValue == source) {
        return candidate;
      }
    }
    return null;
  }

  Map<String, Object?> toJson() {
    final Map<String, List<String>> normalizedHeaders = <String, List<String>>{};
    for (final MapEntry<String, List<String>> entry in headers.entries) {
      normalizedHeaders[entry.key.toLowerCase()] = List<String>.unmodifiable(
        entry.value,
      );
    }
    return <String, Object?>{
      'v': v,
      'endpointId': endpointId,
      'userScope': userScope,
      'method': method,
      'normalizedUrl': normalizedUrl,
      'statusCode': statusCode,
      'headers': normalizedHeaders,
      if (etag != null) 'etag': etag,
      if (lastModified != null) 'lastModified': lastModified,
      'fetchedAtMs': fetchedAtMs,
      'expiresAtMs': expiresAtMs,
      'source': source,
    };
  }

  factory NpfMetadata.fromJson(Map<String, Object?> json) {
    final Object? version = json['v'];
    if (version is! int || version != 1) {
      throw NpfCorruptOrTamperedException(
        'Unsupported or missing NPF metadata version: $version',
      );
    }

    final Object? endpointId = json['endpointId'];
    final Object? userScope = json['userScope'];
    final Object? method = json['method'];
    final Object? normalizedUrl = json['normalizedUrl'];
    final Object? statusCode = json['statusCode'];
    final Object? rawHeaders = json['headers'];
    final Object? fetchedAtMs = json['fetchedAtMs'];
    final Object? expiresAtMs = json['expiresAtMs'];
    final Object? source = json['source'];

    if (endpointId is! String ||
        userScope is! String ||
        method is! String ||
        normalizedUrl is! String ||
        statusCode is! int ||
        rawHeaders is! Map<Object?, Object?> ||
        fetchedAtMs is! int ||
        expiresAtMs is! int ||
        source is! String) {
      throw const NpfCorruptOrTamperedException(
        'NPF metadata JSON is missing required fields or has invalid types.',
      );
    }

    final Map<String, List<String>> parsedHeaders = <String, List<String>>{};
    for (final MapEntry<Object?, Object?> entry in rawHeaders.entries) {
      final Object? key = entry.key;
      final Object? val = entry.value;
      if (key is! String || val is! List<Object?>) {
        throw const NpfCorruptOrTamperedException(
          'NPF metadata headers must map strings to string lists.',
        );
      }
      final List<String> values = <String>[];
      for (final Object? item in val) {
        if (item is! String) {
          throw const NpfCorruptOrTamperedException(
            'NPF metadata header values must be strings.',
          );
        }
        values.add(item);
      }
      parsedHeaders[key.toLowerCase()] = List<String>.unmodifiable(values);
    }

    final Object? etag = json['etag'];
    final Object? lastModified = json['lastModified'];
    if ((etag != null && etag is! String) ||
        (lastModified != null && lastModified is! String)) {
      throw const NpfCorruptOrTamperedException(
        'NPF metadata etag/lastModified must be strings when present.',
      );
    }

    return NpfMetadata(
      v: version,
      endpointId: endpointId,
      userScope: userScope,
      method: method,
      normalizedUrl: normalizedUrl,
      statusCode: statusCode,
      headers: Map<String, List<String>>.unmodifiable(parsedHeaders),
      etag: etag as String?,
      lastModified: lastModified as String?,
      fetchedAtMs: fetchedAtMs,
      expiresAtMs: expiresAtMs,
      source: source,
    );
  }
}

/// Decoded `.npf` cache entry returned to foreground adapters.
@immutable
class NpfEntry {
  const NpfEntry({
    required this.cacheKey,
    required this.metadata,
    required this.bodyBytes,
    required this.isEncrypted,
    required this.totalFileBytes,
  });

  final String cacheKey;
  final NpfMetadata metadata;
  final Uint8List bodyBytes;
  final bool isEncrypted;
  final int totalFileBytes;
}

/// Outcome of reading an `.npf` entry from disk.
enum NpfReadStatus {
  /// Valid, fresh entry returned.
  hit,

  /// Entry file does not exist.
  miss,

  /// Entry exists and decoded cleanly, but `expiresAtMs <= nowMs`.
  expired,

  /// File failed magic, length, JSON, or AES-256-GCM AEAD verification.
  corruptOrTampered,

  /// Entry is encrypted (`flag 0x0001`), but no DEK was provided.
  missingDek,
}

/// Structured result of [NpfCacheStore.readEntry] / [NpfCacheStore.consumeOnce].
@immutable
class NpfReadResult {
  const NpfReadResult({
    required this.status,
    this.entry,
    this.errorDetail,
  });

  final NpfReadStatus status;
  final NpfEntry? entry;
  final String? errorDetail;

  bool get isHit => status == NpfReadStatus.hit && entry != null;
}

/// Lightweight metadata-only summary of an `.npf` entry for debug inspection.
@immutable
class NpfEntrySummary {
  const NpfEntrySummary({
    required this.cacheKey,
    required this.metadata,
    required this.isEncrypted,
    required this.totalFileBytes,
  });

  final String cacheKey;
  final NpfMetadata metadata;
  final bool isEncrypted;
  final int totalFileBytes;
}

/// Per-host `Retry-After` circuit-breaker entry from `backoff.json`.
@immutable
class BackoffHostState {
  const BackoffHostState({
    required this.host,
    required this.backoffUntilMs,
    required this.reasonStatus,
  });

  final String host;
  final int backoffUntilMs;
  final int reasonStatus;

  bool isActive(int nowMs) => backoffUntilMs > nowMs;
}
