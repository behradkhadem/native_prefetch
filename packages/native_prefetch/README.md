# native_prefetch

Core Flutter plugin for **zero-engine native background HTTP prefetching** and **lock-free atomic `.npf` (`NPF1`) shared disk caching** on iOS 15+ and Android API 24+.

## Quick Start

```dart
import 'dart:async';
import 'package:native_prefetch/native_prefetch.dart';

await NativePrefetch.attach(
  iosAppGroupId: 'group.com.example.myapp',
  iosKeychainAccessGroup: 'TEAMID.com.example.myapp.shared',
  encryptBodiesAtRest: true,
);

unawaited(
  NativePrefetch.configure(
    config: const NativePrefetchConfig(maxCacheSizeMb: 50),
    endpoints: [
      PrefetchEndpoint.onPush(
        id: 'order_detail',
        urlTemplate: 'https://api.example.com/v1/orders/{orderId}',
        ttl: const Duration(minutes: 30),
        paramValidators: {'orderId': RegExp(r'^[a-zA-Z0-9_-]{1,64}$')},
        requiresAuth: true,
      ),
    ],
  ),
);
```

## Adapters

Pair `native_prefetch` with the adapter for your HTTP client:

* [`native_prefetch_dio`](../native_prefetch_dio) — `dio` interceptor
* [`native_prefetch_http`](../native_prefetch_http) — `package:http` client wrapper
* [`native_prefetch_rhttp`](../native_prefetch_rhttp) — `rhttp` interceptor

## Setup Auditor & Inspector

```bash
dart run native_prefetch:doctor
```

```dart
await NativePrefetchInspectorSheet.show(context);
```

## Documentation

* [Root README](../../README.md)
* [Wiki Home](../../wiki/Home.md)
* [AI Agent Integration Guide](../../wiki/AI-Agent-Integration-Guide.md)
* [Engineering Specification (`docs/SPEC.md`)](../../docs/SPEC.md)
