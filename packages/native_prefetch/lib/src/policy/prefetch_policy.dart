/// Cache policies, trigger source labels, and diagnostic HTTP headers.
library;

/// Resolution policy used by foreground HTTP client adapters.
enum PrefetchPolicy {
  /// Return a fresh `.npf` entry immediately; fall back to network on miss/stale.
  cacheFirst('cacheFirst'),

  /// Return a fresh `.npf` entry and immediately unlink the entry and its tag.
  consumeOnce('consumeOnce'),

  /// Attempt network first; fall back to `.npf` cache on connection failure.
  networkFirst('networkFirst'),

  /// Resolve strictly from `.npf` cache without issuing a network request.
  cacheOnly('cacheOnly'),

  /// Bypass `.npf` cache completely.
  networkOnly('networkOnly');

  const PrefetchPolicy(this.wireValue);

  /// Canonical wire value for [NativePrefetchHeaders.policyHeader].
  final String wireValue;

  /// Parses a [NativePrefetchHeaders.policyHeader] value (camelCase or
  /// snake_case, case-insensitive). Returns `null` if unrecognized.
  static PrefetchPolicy? tryParse(String? raw) {
    if (raw == null) {
      return null;
    }
    final String normalized = raw.trim().toLowerCase().replaceAll('_', '');
    return switch (normalized) {
      'cachefirst' => PrefetchPolicy.cacheFirst,
      'consumeonce' => PrefetchPolicy.consumeOnce,
      'networkfirst' => PrefetchPolicy.networkFirst,
      'cacheonly' => PrefetchPolicy.cacheOnly,
      'networkonly' => PrefetchPolicy.networkOnly,
      _ => null,
    };
  }
}

/// Thrown by foreground adapters when [PrefetchPolicy.cacheOnly] misses.
class NativePrefetchCacheMissException implements Exception {
  const NativePrefetchCacheMissException({
    required this.url,
    required this.cacheKey,
    this.reason = 'No fresh .npf cache entry found for cacheOnly request.',
  });

  final String url;
  final String cacheKey;
  final String reason;

  @override
  String toString() =>
      'NativePrefetchCacheMissException(url: $url, cacheKey: $cacheKey): $reason';
}

/// Identifies the execution context that populated a `.npf` entry.
enum NativePrefetchSource {
  iosNse('ios_nse'),
  iosBgTask('ios_bg_task'),
  iosSilentPush('ios_silent_push'),
  androidPush('android_push'),
  androidWm('android_wm'),
  foreground('foreground');

  const NativePrefetchSource(this.wireValue);

  /// Wire value persisted inside `.npf` metadata and response headers.
  final String wireValue;
}

/// Standard HTTP header names used by `native_prefetch` adapters.
abstract final class NativePrefetchHeaders {
  /// Per-request override header stripped before forwarding to the network.
  static const String policyHeader = 'x-native-prefetch-policy';

  /// Injected on cache hits (`hit` or `fallback-hit`).
  static const String statusHeader = 'x-native-prefetch';

  /// Injected on cache hits with the [NativePrefetchSource.wireValue].
  static const String sourceHeader = 'x-native-prefetch-source';

  /// Injected on cache hits with elapsed seconds since `fetchedAtMs`.
  static const String ageHeader = 'x-native-prefetch-age';
}
