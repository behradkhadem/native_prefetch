## 1.0.0

* Initial production release of `native_prefetch`.
* Zero-engine native background HTTP prefetching on iOS 15+ (`NativePrefetchCore` pure-Swift package with zero `Flutter.framework` linkage) and Android API 24+ (pure-Kotlin engine, Tink + Android Keystore vault, `NativePrefetchFcmReceiver`, `WorkManager`).
* Lock-free atomic `NPF1` shared disk cache with optional AES-256-GCM AEAD envelope encryption (`Isolate.run` offload for bodies `> 50 KB`) and O(k) tag invalidation.
* Strict cross-language URL + RFC 8785 JCS canonicalization verified against 86 golden conformance vectors.
* Two-phase `NativePrefetch.attach()` / `configure()` lifecycle, `NativePrefetchInspectorSheet`, and `dart run native_prefetch:doctor` static setup auditor.
