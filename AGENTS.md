# AGENTS.md

Canonical engineering instructions for AI coding agents working in `native_prefetch`.

## Project Overview

`native_prefetch` is a modular Flutter plugin suite for **zero-engine native background HTTP prefetching** and **lock-free atomic `.npf` (`NPF1`) shared disk caching** on iOS 15+ and Android API 24+, with drop-in adapters for `dio`, `package:http`, and `rhttp`.

### Source of Truth Documents
1. [`docs/SPEC.md`](docs/SPEC.md) — Normative engineering specification (wire formats, algorithms, Pigeon RPCs, security rules, phase exit gates).
2. [`docs/prd.md`](docs/prd.md) — Full architectural PRD & rationale.
3. [`docs/adr/`](docs/adr/README.md) — Architecture Decision Records capturing *why* decisions were made, especially when implementation deviates from plan.
4. [`docs/harness.md`](docs/harness.md) — Chronological step log, phase status tracker, invariant checklist, and verification commands.

Always read [`docs/SPEC.md`](docs/SPEC.md), relevant ADRs in [`docs/adr/`](docs/adr/README.md), and the latest entries in [`docs/harness.md`](docs/harness.md) before making changes. Append a verified log entry to [`docs/harness.md`](docs/harness.md) after completing each milestone, and add a new ADR in [`docs/adr/`](docs/adr/README.md) whenever things do not go according to plan or an architectural trade-off is made.

## Repository Layout

```text
native_prefetch/
├── pubspec.yaml                       # Dart Pub Workspace root
├── docs/
│   ├── SPEC.md                        # Comprehensive normative specification
│   ├── prd.md                         # Product & architecture PRD
│   ├── harness.md                     # Step-by-step engineering harness & log
│   └── adr/                           # Architecture Decision Records (plan deviations & trade-offs)
├── native/
│   └── NativePrefetchCore/            # Standalone pure SwiftPM + CocoaPods package (ZERO Flutter.framework)
├── packages/
│   ├── native_prefetch/               # Core Flutter plugin + NPF1 codec + canonicalizer + doctor CLI
│   ├── native_prefetch_dio/           # Depends ONLY on native_prefetch + dio
│   ├── native_prefetch_http/          # Depends ONLY on native_prefetch + http
│   └── native_prefetch_rhttp/         # Depends ONLY on native_prefetch + rhttp
└── spec/
    └── canonicalization_vectors.json  # Shared Dart / Swift / Kotlin golden test vectors
```

## Non-Negotiable Architectural Invariants

Never violate these rules:
1. **Zero Background Flutter Engine:** Background triggers (iOS NSE, silent push, `BGAppRefreshTask`, Android FCM, `WorkManager`) MUST execute purely in native Swift or Kotlin without starting a `FlutterEngine` or Dart isolate.
2. **Zero `Flutter.framework` in `NativePrefetchCore`:** `native/NativePrefetchCore` MUST remain 100% pure Swift so iOS `UNNotificationServiceExtension` targets stay under 8 MB RSS (well below Apple's 24 MB Jetsam limit).
3. **Strict Adapter Isolation:** `native_prefetch_dio`, `native_prefetch_http`, and `native_prefetch_rhttp` MUST depend only on `native_prefetch` + their single HTTP client (+ `flutter` SDK).
4. **Lock-Free Atomic `.npf` Dropbox (No Shared SQLite WAL):** Never introduce SQLite, Hive, or C FFI databases across processes. Write tag (`tags/<endpointId>/<key>`) first, then `entries/<key>.npf.tmp.<pid>.<tid>`, fsync, and atomic `rename()`. Foreground Dart reads are strictly read-only (`dart:io`); eviction is bounded FIFO at write time.
5. **iOS Suspension Safety (`0xdead10cc`):** All foreground writes to the iOS App Group container (`manifest.json`, `runtime_headers.json`, optional `writeThroughOnNetwork`) MUST run inside native helpers wrapped in `UIApplication.shared.beginBackgroundTask`.
6. **Split Config vs. Cache Retention:** Config files (`manifest.json`, `runtime_headers.json`, `backoff.json`, Tink vault) live in `Application Support` (iOS) / `noBackupFilesDir` (Android). Only purgeable `entries/`, `tags/`, and `logs/` live in `Caches` / `cacheDir`.
7. **Zero Android Broadcast ANR:** `NativePrefetchFcmReceiver.onReceive()` MUST enforce `com.google.android.c2dm.permission.SEND`, return immediately when `intent.hasExtra("wrapped_intent")`, perform zero network I/O or `goAsync()` waits, and hand off to expedited `WorkManager` in `< 15 ms`.
8. **Cross-Language Parity:** URL query sorting uses unsigned **UTF-8 byte order**; `POST` JSON canonicalization follows strict **RFC 8785 JCS** (**UTF-16 code-unit** key sort, IEEE 754 shortest round-trip numbers, unescaped `/`). Swift MUST use a pure-Swift JSON AST (never default `JSONSerialization`). All 3 runtimes must pass `spec/canonicalization_vectors.json`.
9. **Security & Crypto Boundaries:**
   * Allowlisted `endpoint_id` + regex-validated params only (no arbitrary URLs from push).
   * Strip `set-cookie`, `set-cookie2`, and hop-by-hop headers before writing `.npf`.
   * AES-256-GCM binds `bytes[0 ..< 12 + metadata_len]` as AAD with a fresh 12-byte nonce on every write (including `304` re-encryption).
   * Mode 2 OAuth2 `401` refreshes MUST route exclusively through native `AuthRefreshCoordinator` with monotonic `tokenGeneration`.
   * Android uses Google Tink (`tink-android`) + Android Keystore with OEM corruption recovery (never deprecated `EncryptedSharedPreferences`).
   * Diagnostic logs MUST be PII-redacted (never log tokens, cookies, raw query values, or bodies).

## Coding Standards & Commands

* Follow root [`analysis_options.yaml`](analysis_options.yaml) (`strict-casts`, `strict-inference`, `strict-raw-types`, single quotes, explicit return types, sorted directives).
* Run verification after every change:
  * `flutter pub get`
  * `flutter analyze packages/native_prefetch packages/native_prefetch_dio packages/native_prefetch_http packages/native_prefetch_rhttp`
  * `flutter test packages/native_prefetch/test`
  * `flutter test packages/native_prefetch_dio/test`
  * `flutter test packages/native_prefetch_http/test`
  * `flutter test packages/native_prefetch_rhttp/test`
* For native changes: run `swift test` in `native/NativePrefetchCore` (macOS/CI) and `./gradlew testDebugUnitTest` for Android.
* Update [`docs/harness.md`](docs/harness.md) with every completed step and observed test result.
* Record plan deviations, OS workarounds, and non-obvious architectural trade-offs as numbered ADRs in [`docs/adr/`](docs/adr/README.md).
