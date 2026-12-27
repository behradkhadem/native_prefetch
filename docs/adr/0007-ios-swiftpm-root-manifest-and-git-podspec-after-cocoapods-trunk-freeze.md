# ADR-0007: Root SwiftPM Manifest & Git-Based Podspec After CocoaPods Trunk Freeze

* **Status:** Accepted
* **Date:** 2026-12-27
* **Phase:** Post-`v1.0.0` iOS Distribution (`v1.0.1`)
* **Related Docs:** [`docs/adr/0002-standalone-native-prefetch-core-swift-package.md`](0002-standalone-native-prefetch-core-swift-package.md), [`wiki/iOS-Setup-Guide.md`](../../wiki/iOS-Setup-Guide.md)

## Context & Trigger

Following the release of `native_prefetch` `1.0.0` to `pub.dev`, two real-world iOS packaging constraints surfaced:

1. **CocoaPods Trunk Permanently Read-Only (December 2, 2026):** The CocoaPods Specs repository and Trunk transitioned to permanent read-only mode on December 2, 2026, rejecting all new `pod trunk push` commands with HTTP `403`. `NativePrefetchCore` can never be published to CocoaPods Trunk.
2. **Broken `pub.dev` SwiftPM & Git-Podspec Resolution:**
   * `packages/native_prefetch/ios/native_prefetch/Package.swift` referenced `NativePrefetchCore` via a monorepo-only relative path (`../../../../native/NativePrefetchCore`), which does not exist in `~/.pub-cache/hosted/pub.dev/native_prefetch-1.0.0/`.
   * Neither `Package.swift` nor `NativePrefetchCore.podspec` lived at the Git repository root, preventing Xcode SwiftPM (`url:`) and CocoaPods (`:git =>`) from resolving `NativePrefetchCore` directly from `https://github.com/behradkhadem/native_prefetch.git`.

## Decision

1. **SwiftPM as Primary iOS Distribution:** Place a root `Package.swift` at the repository root exposing the standalone pure-Swift `NativePrefetchCore` library target (`native/NativePrefetchCore/Sources/NativePrefetchCore`, zero `Flutter.framework` dependency). Point `packages/native_prefetch/ios/native_prefetch/Package.swift` to `https://github.com/behradkhadem/native_prefetch.git` (`from: "1.0.1"`, package identity `"native_prefetch"`).
2. **Git-Based CocoaPods Fallback:** Move `NativePrefetchCore.podspec` to the repository root with `s.source = { :git => 'https://github.com/behradkhadem/native_prefetch.git', :tag => s.version.to_s }`, `s.license = { :type => 'MIT', :file => 'LICENSE' }`, and `s.source_files = 'native/NativePrefetchCore/Sources/NativePrefetchCore/**/*.swift'`. Document adding `pod 'NativePrefetchCore', :git => 'https://github.com/behradkhadem/native_prefetch.git', :tag => '1.0.1'` in `ios/Podfile` for Flutter apps that still use CocoaPods instead of SwiftPM.
3. **CI Enforcement:** Run `swift test --enable-code-coverage` against the root `Package.swift` and `pod lib lint NativePrefetchCore.podspec --allow-warnings` on `macos-15` in GitHub Actions.

## Alternatives Considered

* **Publishing `NativePrefetchCore` to CocoaPods Trunk:** Impossible after the December 2, 2026 permanent read-only freeze.
* **Vendoring `NativePrefetchCore` Swift files directly inside `packages/native_prefetch/ios/`:** Rejected as the primary strategy because it would duplicate source files across the repo and still not solve standalone Xcode `UNNotificationServiceExtension` linking (ADR-0002).
* **Hosting a custom CocoaPods Specs repository:** Unnecessary overhead for consumers compared to a single `:git` line in `Podfile` (and SwiftPM requires zero manual `Podfile` configuration).

## Consequences

* **Positive:** Both SwiftPM (zero-config for Flutter SwiftPM + Xcode NSE) and CocoaPods (`:git` in `Podfile`) resolve `NativePrefetchCore` cleanly from versioned GitHub tags while preserving `< 8 MB` NSE RSS and zero `Flutter.framework` linkage.
* **Negative / Trade-offs:** Each `native_prefetch` release must push its matching SemVer Git tag (e.g., `1.0.1`) to GitHub **before** running `dart pub publish`, and CocoaPods-based Flutter apps require one explicit `:git` line in `ios/Podfile`.
