# Architecture Decision Records (ADRs)

This directory records significant architectural decisions made in `native_prefetch` — especially **when implementation does not go according to plan**, when OS/SDK/toolchain realities force a workaround or redesign, or when we choose between non-obvious trade-offs.

## When to Create an ADR

Create a new ADR whenever you:
1. **Deviate from [`docs/prd.md`](../prd.md) or [`docs/SPEC.md`](../SPEC.md)** because real-world iOS, Android, Dart, Flutter, or third-party package behavior differed from expectations.
2. **Adopt a non-obvious workaround** for an OS bug, memory ceiling, OEM behavior, linker/build constraint, or concurrency edge case.
3. **Introduce, replace, or reject** a core dependency, storage format, cryptographic primitive, or IPC contract.
4. **Supersede** an earlier decision.

## Naming & Lifecycle

* Filename: `NNNN-short-kebab-title.md` (zero-padded 4-digit sequence, e.g., `0004-ios-flock-timeout.md`).
* Start from [`0000-template.md`](0000-template.md).
* Valid statuses: `Proposed`, `Accepted`, `Deprecated`, `Superseded by ADR-NNNN`.
* Never rewrite history silently: if a decision changes, create a new ADR and mark the old one `Superseded by ADR-NNNN`.
* Link every new ADR in the index below and in the corresponding [`docs/harness.md`](../harness.md) step entry.

## ADR Index

| ID | Title | Status | Date |
| :--- | :--- | :---: | :---: |
| [0000](0000-template.md) | ADR Template | Template | 2026-12-25 |
| [0001](0001-atomic-npf-dropbox-over-sqlite-wal.md) | Lock-Free Atomic `.npf` Dropbox over Shared SQLite WAL | Accepted | 2026-12-25 |
| [0002](0002-standalone-native-prefetch-core-swift-package.md) | Standalone Pure-Swift `NativePrefetchCore` Package (Zero `Flutter.framework`) | Accepted | 2026-12-25 |
| [0003](0003-dart-pub-workspaces-monorepo.md) | Native Dart Pub Workspaces for Monorepo Management | Accepted | 2026-12-25 |
| [0004](0004-pure-dart-aes-gcm-cryptography.md) | Pure-Dart `package:cryptography` for Foreground AES-256-GCM AEAD | Accepted | 2026-12-25 |
| [0005](0005-pure-kotlin-json-ast-and-jcs.md) | Pure-Kotlin JSON AST & RFC 8785 JCS Serializer on Android | Accepted | 2026-12-25 |
| [0006](0006-ios-extension-safe-core-and-main-app-background-task-guard.md) | Extension-Safe `NativePrefetchCore` & Main-App `beginBackgroundTask` Write Guard | Accepted | 2026-12-26 |
| [0007](0007-ios-swiftpm-root-manifest-and-git-podspec-after-cocoapods-trunk-freeze.md) | Root SwiftPM Manifest & Git-Based Podspec After CocoaPods Trunk Freeze | Accepted | 2026-12-27 |
