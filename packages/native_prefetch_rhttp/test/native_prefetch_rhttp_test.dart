import 'package:flutter_test/flutter_test.dart';
import 'package:native_prefetch/native_prefetch.dart';
import 'package:native_prefetch_rhttp/native_prefetch_rhttp.dart';

void main() {
  test('NativePrefetchRhttpInterceptor preserves configuration defaults', () {
    final NativePrefetchRhttpInterceptor interceptor =
        NativePrefetchRhttpInterceptor(
      varyHeaders: const <String>['Accept-Language'],
    );

    expect(interceptor.defaultPolicy, PrefetchPolicy.cacheFirst);
    expect(interceptor.varyHeaders, <String>['Accept-Language']);
  });
}
