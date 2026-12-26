# native_prefetch_rhttp

Drop-in `rhttp` interceptor adapter for [`native_prefetch`](../native_prefetch). Depends **only** on `native_prefetch` and `rhttp`.

## Usage

```dart
import 'package:native_prefetch/native_prefetch.dart';
import 'package:native_prefetch_rhttp/native_prefetch_rhttp.dart';
import 'package:rhttp/rhttp.dart';

final client = await RhttpClient.create(
  interceptors: [
    NativePrefetchRhttpInterceptor(
      defaultPolicy: PrefetchPolicy.cacheFirst,
      varyHeaders: const ['Accept-Language'],
    ),
  ],
);
```

## Documentation

* [HTTP Adapters & Policies Wiki](../../wiki/HTTP-Adapters.md)
* [Root README](../../README.md)
* [Engineering Specification (`docs/SPEC.md`)](../../docs/SPEC.md)
