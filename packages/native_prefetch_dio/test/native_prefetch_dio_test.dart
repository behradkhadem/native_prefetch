import 'package:flutter_test/flutter_test.dart';
import 'package:native_prefetch/native_prefetch.dart';
import 'package:native_prefetch_dio/native_prefetch_dio.dart';

void main() {
  test('NativePrefetchDioInterceptor preserves configuration defaults', () {
    final NativePrefetchDioInterceptor interceptor =
        NativePrefetchDioInterceptor(
      varyHeaders: const <String>['Accept-Language'],
    );

    expect(interceptor.defaultPolicy, PrefetchPolicy.cacheFirst);
    expect(interceptor.writeThroughOnNetwork, isFalse);
    expect(interceptor.varyHeaders, <String>['Accept-Language']);
  });
}
