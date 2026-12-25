# native_prefetch

Zero-engine native background HTTP prefetching and lock-free atomic `.npf` shared disk caching for Flutter (iOS 15+ and Android API 24+).

## Packages

| Package | Path | Description |
| :--- | :--- | :--- |
| `native_prefetch` | [`packages/native_prefetch`](packages/native_prefetch) | Core Flutter plugin, `NPF1` codec, canonicalizer, native engines, `doctor` CLI, and inspector UI |
| `native_prefetch_dio` | [`packages/native_prefetch_dio`](packages/native_prefetch_dio) | `dio` interceptor adapter |
| `native_prefetch_http` | [`packages/native_prefetch_http`](packages/native_prefetch_http) | `package:http` client adapter |
| `native_prefetch_rhttp` | [`packages/native_prefetch_rhttp`](packages/native_prefetch_rhttp) | `rhttp` interceptor adapter |
| `NativePrefetchCore` | [`native/NativePrefetchCore`](native/NativePrefetchCore) | Standalone pure-Swift package (zero `Flutter.framework` dependency) for iOS app & NSE targets |

## Documentation

* [Engineering Specification (`docs/SPEC.md`)](docs/SPEC.md)
* [Product & Architecture PRD (`docs/prd.md`)](docs/prd.md)
* [Architecture Decision Records (`docs/adr/`)](docs/adr/README.md)
* [Engineering Harness & Progress Log (`docs/harness.md`)](docs/harness.md)

## Development

This repository uses Dart Pub Workspaces (`pubspec.yaml`):

```bash
flutter pub get
flutter analyze packages/native_prefetch packages/native_prefetch_dio packages/native_prefetch_http packages/native_prefetch_rhttp
flutter test packages/native_prefetch/test
flutter test packages/native_prefetch_dio/test
flutter test packages/native_prefetch_http/test
flutter test packages/native_prefetch_rhttp/test
```

## License

MIT — see [LICENSE](LICENSE).
