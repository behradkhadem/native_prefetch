## 1.0.1

* Add repository-root `Package.swift` so iOS `UNNotificationServiceExtension` targets and Flutter SwiftPM consumers can resolve `NativePrefetchCore` directly from `https://github.com/behradkhadem/native_prefetch.git` (zero `Flutter.framework` linkage).
* Switch `packages/native_prefetch/ios/native_prefetch/Package.swift` from a monorepo-only relative path to the remote GitHub SwiftPM dependency (`from: "1.0.1"`) so `pub.dev` installs resolve cleanly.
* Move `NativePrefetchCore.podspec` to the repository root with a `:git` source and bump `native_prefetch.podspec` to `1.0.1` so CocoaPods users can link `NativePrefetchCore` via Git following the December 2, 2026 CocoaPods Trunk read-only freeze.

## 1.0.0

* Initial production release of `native_prefetch`.
* Zero-engine native background HTTP prefetching on iOS 15+ (`NativePrefetchCore` pure-Swift package with zero `Flutter.framework` linkage) and Android API 24+ (pure-Kotlin engine, Tink + Android Keystore vault, `NativePrefetchFcmReceiver`, `WorkManager`).
* Lock-free atomic `NPF1` shared disk cache with optional AES-256-GCM AEAD envelope encryption (`Isolate.run` offload for bodies `> 50 KB`) and O(k) tag invalidation.
* Strict cross-language URL + RFC 8785 JCS canonicalization verified against 86 golden conformance vectors.
* Two-phase `NativePrefetch.attach()` / `configure()` lifecycle, `NativePrefetchInspectorSheet`, and `dart run native_prefetch:doctor` static setup auditor.
