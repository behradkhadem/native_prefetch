# native_prefetch (v1.0.0)

Zero-engine native background HTTP prefetching and lock-free atomic `.npf` shared disk caching for Flutter (iOS 15+ and Android API 24+).

## Packages

| Package | Version | Path | Description |
| :--- | :---: | :--- | :--- |
| `native_prefetch` | `1.0.0` | [`packages/native_prefetch`](packages/native_prefetch) | Core Flutter plugin, `NPF1` codec, canonicalizer, native engines, `doctor` CLI, and inspector UI |
| `native_prefetch_dio` | `1.0.0` | [`packages/native_prefetch_dio`](packages/native_prefetch_dio) | `dio` interceptor adapter |
| `native_prefetch_http` | `1.0.0` | [`packages/native_prefetch_http`](packages/native_prefetch_http) | `package:http` client adapter |
| `native_prefetch_rhttp` | `1.0.0` | [`packages/native_prefetch_rhttp`](packages/native_prefetch_rhttp) | `rhttp` interceptor adapter |
| `NativePrefetchCore` | `1.0.0` | [`native/NativePrefetchCore`](native/NativePrefetchCore) | Standalone pure-Swift package (zero `Flutter.framework` dependency) for iOS app & NSE targets |

## Quick Start

```dart
// 1. Critical-path attach (< 3 ms) before first API call
await NativePrefetch.attach(
  iosAppGroupId: 'group.com.example.myapp',
  iosKeychainAccessGroup: 'TEAMID.com.example.myapp.shared',
  encryptBodiesAtRest: true,
);

// 2. Non-blocking deferred manifest & schedule sync
unawaited(
  NativePrefetch.configure(
    config: const NativePrefetchConfig(maxCacheSizeMb: 50),
    endpoints: const [
      PrefetchEndpoint(
        id: 'home_feed',
        urlTemplate: 'https://api.example.com/v1/feed',
        trigger: PrefetchTrigger.onPush,
        ttlSeconds: 1800,
      ),
    ],
  ),
);
```

## Setup Auditor (`doctor`)

Validate iOS App Groups, Keychain Access Groups, `Info.plist` background task identifiers, zero `Flutter.framework` in NSE, and Android FCM receiver permissions:

```bash
dart run native_prefetch:doctor
```

## Documentation

* [Engineering Specification (`docs/SPEC.md`)](docs/SPEC.md)
* [Product & Architecture PRD (`docs/prd.md`)](docs/prd.md)
* [Architecture Decision Records (`docs/adr/`)](docs/adr/README.md)
* [Engineering Harness & Progress Log (`docs/harness.md`)](docs/harness.md)

## Development & Verification

This repository uses Dart Pub Workspaces (`pubspec.yaml`):

```bash
flutter pub get
flutter analyze packages/native_prefetch packages/native_prefetch_dio packages/native_prefetch_http packages/native_prefetch_rhttp
flutter test packages/native_prefetch/test
flutter test packages/native_prefetch_dio/test
flutter test packages/native_prefetch_http/test
flutter test packages/native_prefetch_rhttp/test
dart run packages/native_prefetch/tool/benchmark.dart
```

## License

MIT — see [LICENSE](LICENSE).
