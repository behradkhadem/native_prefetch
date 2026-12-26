# HTTP Adapters & Policies

`native_prefetch` provides three strictly isolated adapter packages. Each depends **only** on `native_prefetch` + its single HTTP client (+ Flutter SDK), with zero transitive bloat.

| Adapter Package | Class | Supported Methods |
| :--- | :--- | :--- |
| `native_prefetch_dio` | `NativePrefetchDioInterceptor` | `GET`, `HEAD`, `POST` (with optional `allowlistedPostPaths`) |
| `native_prefetch_http` | `NativePrefetchHttpClient` | `GET`, `HEAD`, `POST` |
| `native_prefetch_rhttp` | `NativePrefetchRhttpInterceptor` | `GET`, `HEAD`, `POST` |

---

## 1. Cache Policies (`PrefetchPolicy`)

| Policy | Wire Value | Behavior |
| :--- | :--- | :--- |
| `PrefetchPolicy.cacheFirst` | `cacheFirst` | Return a fresh `.npf` entry immediately; fall back to network on miss or expiry. |
| `PrefetchPolicy.consumeOnce` | `consumeOnce` | Return a fresh `.npf` entry and immediately unlink the `.npf` file and its tag. Ideal for one-time push payloads. |
| `PrefetchPolicy.networkFirst` | `networkFirst` | Attempt network first; on connection/timeout failure, serve a fresh `.npf` entry with `x-native-prefetch: fallback-hit`. |
| `PrefetchPolicy.cacheOnly` | `cacheOnly` | Resolve strictly from `.npf` cache; throws `NativePrefetchCacheMissException` on miss/expiry. |
| `PrefetchPolicy.networkOnly` | `networkOnly` | Bypass `.npf` cache completely. |

### Per-Request Policy Override

Override the adapter's `defaultPolicy` on any individual request using `NativePrefetch.policyHeader` (`x-native-prefetch-policy`). The adapter **strips this header** before forwarding the request over the network.

```dart
final response = await dio.get(
  'https://api.example.com/v1/orders/ord_98765',
  options: Options(
    headers: {
      NativePrefetch.policyHeader: PrefetchPolicy.consumeOnce.wireValue,
    },
  ),
);
```

---

## 2. Diagnostic Response Headers

On every cache hit, adapters inject:

* `x-native-prefetch`: `hit` (or `fallback-hit` on `networkFirst` offline fallback)
* `x-native-prefetch-source`: `ios_nse` | `ios_bg_task` | `ios_silent_push` | `android_push` | `android_wm` | `foreground`
* `x-native-prefetch-age`: elapsed seconds since `fetchedAtMs`

---

## 3. `dio` Adapter (`native_prefetch_dio`)

```dart
import 'package:dio/dio.dart';
import 'package:native_prefetch/native_prefetch.dart';
import 'package:native_prefetch_dio/native_prefetch_dio.dart';

final dio = Dio()
  ..interceptors.add(
    NativePrefetchDioInterceptor(
      defaultPolicy: PrefetchPolicy.cacheFirst,
      varyHeaders: const ['Accept-Language'],
      // Optional: persist 200 OK foreground responses to .npf
      // (wrapped in iOS beginBackgroundTask automatically)
      writeThroughOnNetwork: false,
      writeThroughTtlSeconds: 300,
      // Optional: restrict POST interception to specific paths
      allowlistedPostPaths: const {'/v1/feed/query'},
    ),
  );
```

---

## 4. `package:http` Adapter (`native_prefetch_http`)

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

> `NativePrefetchHttpClient` clones request headers into a mutable map before stripping `x-native-prefetch-policy`, so it safely handles unmodifiable header maps.

---

## 5. `rhttp` Adapter (`native_prefetch_rhttp`)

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

---

## 6. `Vary` Headers Parity

If an endpoint declares `varyHeaders: const ['Accept-Language']`:

1. Pass the same `varyHeaders` list to your adapter.
2. Sync the active header values via `await NativePrefetch.setDefaultHeaders({'Accept-Language': 'en-US'})` so background native workers compute the exact same cache key as foreground requests.
