import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:native_prefetch/native_prefetch.dart';
import 'package:native_prefetch_http/native_prefetch_http.dart';

void main() {
  test('NativePrefetchHttpClient preserves configuration defaults', () {
    final NativePrefetchHttpClient client = NativePrefetchHttpClient(
      inner: http.Client(),
      varyHeaders: const <String>['Accept-Language'],
    );
    addTearDown(client.close);

    expect(client.defaultPolicy, PrefetchPolicy.cacheFirst);
    expect(client.varyHeaders, <String>['Accept-Language']);
  });
}
