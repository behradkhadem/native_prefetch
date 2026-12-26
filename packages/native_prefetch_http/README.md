# native_prefetch_http

Drop-in `package:http` client adapter for [`native_prefetch`](../native_prefetch). Depends **only** on `native_prefetch` and `http`.

## Usage

```dart
import 'package:http/http.dart' as http;
import 'package:native_prefetch/native_prefetch.dart';
import 'package:native_prefetch_http/native_prefetch_http.dart';

final client = NativePrefetchHttpClient(
  inner: http.Client(),
  defaultPolicy: PrefetchPolicy.cacheFirst,
  varyHeaders: const ['Accept-Language'],
);

final response = await client.get(
  Uri.parse('https://api.example.com/v1/feed'),
);
```

## Documentation

* [HTTP Adapters & Policies Wiki](../../wiki/HTTP-Adapters.md)
* [Root README](../../README.md)
* [Engineering Specification (`docs/SPEC.md`)](../../docs/SPEC.md)
