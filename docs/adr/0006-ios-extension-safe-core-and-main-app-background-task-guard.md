# ADR-0006: Extension-Safe `NativePrefetchCore` & Main-App `beginBackgroundTask` Write Guard

* **Status:** Accepted
* **Date:** 2026-12-26
* **Phase:** Phase 3 — Pure-Swift `NativePrefetchCore` & iOS Integration
* **Related Docs:** [`docs/SPEC.md`](../SPEC.md), [`docs/adr/0002-standalone-native-prefetch-core-swift-package.md`](0002-standalone-native-prefetch-core-swift-package.md)

## Context & Trigger

Two real-world Apple platform constraints affect `native/NativePrefetchCore`:
1. **App Extension API Restriction (`APPLICATION_EXTENSION_API_ONLY = YES`):** Xcode compiles `UNNotificationServiceExtension` targets with `APPLICATION_EXTENSION_API_ONLY = YES`. Directly referencing `UIApplication.shared` anywhere inside `NativePrefetchCore` fails compilation (`'shared' is unavailable in application extensions for iOS`). However, `docs/SPEC.md` §1.2 Invariant #4 requires wrapping all foreground App Group writes in `UIApplication.shared.beginBackgroundTask(withName:expirationHandler:)` to prevent `0xdead10cc` termination.
2. **Entitlement-Free macOS `swift test`:** Running `swift test` on macOS CI runners (`macos-15`) without a code-signed provisioning profile cannot access Keychain Access Groups (`errSecMissingEntitlement`), which would block automated unit testing of `NativePrefetchVault`, `AuthRefreshCoordinator`, and `NativePrefetchEngine`.

## Decision

1. **Keep `NativePrefetchCore` 100% Extension-Safe:** `native/NativePrefetchCore` contains zero `Flutter` imports and zero `UIApplication.shared` references. All iOS-only trigger APIs (`UserNotifications`, `BackgroundTasks`) are guarded with `#if canImport(...) && os(iOS)` so `swift test` runs natively on macOS 12+.
2. **Place `beginBackgroundTask` Guards in `NativePrefetchPlugin.swift`:** Foreground App Group writes (`configure`, `setDefaultHeaders`, `setUserScope`, `writeEntry`, `clearAll`) are wrapped in `UIApplication.shared.beginBackgroundTask(withName:expirationHandler:)` inside `packages/native_prefetch/ios/native_prefetch/Sources/native_prefetch/NativePrefetchPlugin.swift`, which is linked exclusively into the main Runner app target (never into an NSE).
3. **Abstract Keychain Persistence Behind `KeychainStorage`:** `NativePrefetchVault` accepts a `KeychainStorage` protocol backed by `SystemKeychainStorage` (`Security.framework`, `kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`) in production and `InMemoryKeychainStorage` (with `simulatePreFirstUnlock` support) in `swift test`.

## Consequences

* **Positive:** `NativePrefetchCore` compiles cleanly in both `UNNotificationServiceExtension` targets (`APPLICATION_EXTENSION_API_ONLY = YES`) and macOS `swift test` CI jobs, while foreground writes remain fully protected against `0xdead10cc`.
* **Negative / Trade-offs:** Host apps invoking `NpfDiskStore` directly from their own foreground Swift code (outside `NativePrefetchPlugin`) must wrap those writes in `beginBackgroundTask` themselves.
