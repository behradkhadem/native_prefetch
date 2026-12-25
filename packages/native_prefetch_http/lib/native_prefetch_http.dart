/// `package:http` client wrapper for `native_prefetch`.
library;

import 'package:http/http.dart' as http;
import 'package:native_prefetch/native_prefetch.dart';

/// Wraps an inner [http.Client] to serve fresh `.npf` cache hits before
/// issuing network requests.
///
/// Full cache lookup, immutable-safe header cloning, and `networkFirst`
/// fallback are scheduled for Phase 4.
class NativePrefetchHttpClient extends http.BaseClient {
  NativePrefetchHttpClient({
    required this.inner,
    this.defaultPolicy = PrefetchPolicy.cacheFirst,
    this.varyHeaders = const <String>[],
  });

  final http.Client inner;
  final PrefetchPolicy defaultPolicy;
  final List<String> varyHeaders;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) {
    return inner.send(request);
  }

  @override
  void close() {
    inner.close();
  }
}
