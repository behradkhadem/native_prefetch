# ADR-0002: Standalone Pure-Swift `NativePrefetchCore` Package (Zero `Flutter.framework`)

* **Status:** Accepted
* **Date:** 2026-12-25
* **Phase:** Phase 0 (Baseline Architecture from PRD §4)
* **Related Docs:** [`docs/prd.md`](../prd.md), [`docs/SPEC.md`](../SPEC.md)

## Context & Trigger

On iOS, when a user force-quits an app, neither `BGAppRefreshTask` nor silent pushes execute; the **only** hook that runs while force-quit is a visible push invoking a `UNNotificationServiceExtension` (NSE), which Apple strictly caps at **24 MB RAM** (`Jetsam` kill above ceiling).

Additionally, Flutter's Swift Package Manager integration links Flutter plugin packages exclusively to the `Runner` target via `FlutterGeneratedPluginSwiftPackage`; an Xcode NSE target cannot reliably link sub-packages nested inside `.pub-cache` without pulling `Flutter.framework` into the extension.

## Decision

Place all iOS background networking, `NPF1` storage, RFC 8785 JCS canonicalization, CryptoKit AES-256-GCM encryption, Keychain vault, and NSE entry points into a standalone pure-Swift package at `native/NativePrefetchCore/` shipping both `Package.swift` (SwiftPM) and `NativePrefetchCore.podspec` (CocoaPods), with **zero dependency on `Flutter.framework`**.

The `packages/native_prefetch` Flutter plugin links `NativePrefetchCore` in the main app target, while Xcode NSE targets depend directly on the same version-pinned `NativePrefetchCore` product.

## Alternatives Considered

* **Embedding Swift core inside `packages/native_prefetch/ios`:** Rejected because Xcode NSE targets cannot cleanly depend on `.pub-cache` plugin targets via SwiftPM and risk transitively linking `Flutter.framework` (blowing the 24 MB memory cap).
* **Running headless FlutterEngine in NSE:** Rejected — boots ~30–60 MB RAM and triggers immediate `Jetsam` OOM kills.

## Consequences

* **Positive:** Keeps iOS NSE peak RSS around 4–7 MB (`< 8 MB` target, 3x below Apple's 24 MB ceiling) and supports both SwiftPM and CocoaPods cleanly.
* **Negative / Trade-offs:** Requires maintaining version parity between `native_prefetch` and the companion SwiftPM distribution of `NativePrefetchCore` (audited automatically by `dart run native_prefetch:doctor`).
