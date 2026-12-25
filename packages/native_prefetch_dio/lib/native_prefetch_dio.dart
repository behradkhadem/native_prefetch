/// `dio` interceptor adapter for `native_prefetch`.
library;

import 'package:dio/dio.dart';
import 'package:native_prefetch/native_prefetch.dart';

/// Intercepts `GET`, `HEAD`, and allowlisted `POST` requests to resolve fresh
/// `.npf` disk cache entries before hitting the network.
///
/// Full cache lookup, RFC 8785 JCS body canonicalization, and `>50 KB`
/// `Isolate.run` offload are scheduled for Phase 4.
class NativePrefetchDioInterceptor extends Interceptor {
  NativePrefetchDioInterceptor({
    this.defaultPolicy = PrefetchPolicy.cacheFirst,
    this.writeThroughOnNetwork = false,
    this.varyHeaders = const <String>[],
  });

  final PrefetchPolicy defaultPolicy;
  final bool writeThroughOnNetwork;
  final List<String> varyHeaders;
}
