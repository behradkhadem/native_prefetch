/// `rhttp` interceptor adapter for `native_prefetch`.
library;

import 'package:native_prefetch/native_prefetch.dart';
import 'package:rhttp/rhttp.dart';

/// `rhttp` interceptor that resolves fresh `.npf` disk cache entries before
/// sending network requests.
///
/// Full cache lookup, multi-value `HttpHeaders` mapping, and `HttpExpectBody`
/// dispatch are scheduled for Phase 4.
class NativePrefetchRhttpInterceptor extends SimpleInterceptor {
  NativePrefetchRhttpInterceptor({
    this.defaultPolicy = PrefetchPolicy.cacheFirst,
    this.varyHeaders = const <String>[],
  });

  final PrefetchPolicy defaultPolicy;
  final List<String> varyHeaders;
}
