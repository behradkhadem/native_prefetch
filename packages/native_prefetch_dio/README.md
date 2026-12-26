# native_prefetch_dio

Drop-in `dio` interceptor adapter for [`native_prefetch`](../native_prefetch). Depends **only** on `native_prefetch` and `dio`.

## Usage

```dart
import 'package:dio/dio.dart';
import 'package:native_prefetch/native_prefetch.dart';
import 'package:native_prefetch_dio/native_prefetch_dio.dart';

final dio = Dio()
  ..interceptors.add(
    NativePrefetchDioInterceptor(
      defaultPolicy: PrefetchPolicy.cacheFirst,
      varyHeaders: const ['Accept-Language'],
      writeThroughOnNetwork: false,
      writeThroughTtlSeconds: 300,
    ),
  );
```

Per-request policy override (header is stripped before hitting the network):

```dart
final response = await dio.get(
  'https://api.example.com/v1/orders/ord_123',
  options: Options(
    headers: {
      NativePrefetch.policyHeader: PrefetchPolicy.consumeOnce.wireValue,
    },
  ),
);
```

## Documentation

* [HTTP Adapters & Policies Wiki](../../wiki/HTTP-Adapters.md)
* [Root README](../../README.md)
* [Engineering Specification (`docs/SPEC.md`)](../../docs/SPEC.md)
