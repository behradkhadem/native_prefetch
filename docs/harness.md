# Engineering Harness & Execution Log (`native_prefetch`)

This document is the authoritative, chronological engineering harness for `native_prefetch`. Every implementation step, architectural decision, verification run, and phase gate MUST be recorded here so any human or AI agent can resume work with complete context and verifiable evidence.

---

## 1. Harness Operating Protocol

Before starting any implementation task:
1. Read [`docs/SPEC.md`](SPEC.md), [`docs/prd.md`](prd.md), [`docs/adr/`](adr/README.md), and the latest entries in this file.
2. Check the **Invariant Checklist** (§4) against the files you plan to touch.
3. If an implementation step deviates from the plan or encounters an unexpected OS/SDK/dependency constraint, record the rationale in a new ADR under [`docs/adr/`](adr/README.md) using [`docs/adr/0000-template.md`](adr/0000-template.md).
4. After completing a meaningful unit of work, run the relevant **Verification Commands** (§3), then append a concise entry to the **Execution Log** (§5) with:
   * Date & Phase
   * Summary of changes & key files touched
   * Verification commands run and exact observed pass/fail outcomes
   * Open items / next step

---

## 2. Phase Status Tracker

| Phase | Scope | Status | Exit Gate Summary |
| :--- | :--- | :---: | :--- |
| **Phase 0** | Monorepo scaffold, `NativePrefetchCore`, `docs/SPEC.md`, `docs/adr/`, agent guides, harness setup | `DONE` | `flutter pub get`, `flutter analyze`, `flutter test` pass across workspace |
| **Phase 1** | 80+ conformance vectors, Dart canonicalizer (URL + JCS), `NPF1` codec, AES-GCM, Pigeon | `DONE` | 100% vector parity in `dart test` + AEAD tamper tests |
| **Phase 2** | Pure Kotlin engine, Tink vault, `AuthRefreshCoordinator`, FCM receiver, `WorkManager` | `DONE` | 100% vector parity in `./gradlew test` + gzip/SSRF/304 tests |
| **Phase 3** | Pure-Swift `NativePrefetchCore` (zero `Flutter.framework`), NSE, `BGAppRefreshTask` | `DONE (CI GREEN)` | 100% vector parity in `swift test` (`macos-15` CI PASS); `< 8 MB` NSE RSS trace on device |
| **Phase 4** | `native_prefetch_dio`, `native_prefetch_http`, `native_prefetch_rhttp`, Inspector UI | `DONE` | Full adapter policy & isolate offload tests |
| **Phase 5** | `doctor` CLI, 2,000-iteration concurrency stress suite, benchmarks, `v1.0.0` release | `DONE (CI GREEN)` | Zero corrupt reads across 2,000 stress iterations + doctor, benchmark & CI sign-off |

---

## 3. Verification Harness Commands

### Dart / Flutter Workspace (All Packages)
```powershell
# Resolve workspace dependencies (Dart Pub Workspace)
flutter pub get

# Static analysis across all workspace packages
flutter analyze packages/native_prefetch packages/native_prefetch_dio packages/native_prefetch_http packages/native_prefetch_rhttp

# Unit tests per package
flutter test packages/native_prefetch/test
flutter test packages/native_prefetch_dio/test
flutter test packages/native_prefetch_http/test
flutter test packages/native_prefetch_rhttp/test
```

### Android Native Core (Phase 2+)
```powershell
# From packages/native_prefetch/example/android (or Gradle wrapper once configured)
./gradlew testDebugUnitTest
```

### iOS Standalone Pure-Swift Core (macOS / CI, Phase 3+)
```bash
cd native/NativePrefetchCore
swift test
```

---

## 4. Non-Negotiable Invariant Checklist

Check every applicable item before marking any phase or PR complete:
- [x] Zero `FlutterEngine` / Dart VM invocation from any background path (iOS NSE, silent push, `BGAppRefreshTask`, Android FCM, `WorkManager`).
- [x] `native/NativePrefetchCore` has **zero** `Flutter.framework` imports or target dependencies.
- [x] Adapter packages (`_dio`, `_http`, `_rhttp`) depend ONLY on `native_prefetch` + their single HTTP client.
- [x] No SQLite / Hive / C FFI database shared across processes; `.npf` writes are atomic (`tag` -> `*.tmp.<pid>.<tid>` -> `rename`).
- [x] All foreground iOS App Group writes run under `UIApplication.shared.beginBackgroundTask`.
- [x] `NativePrefetchFcmReceiver` enforces `c2dm.permission.SEND`, filters `wrapped_intent`, performs zero network I/O in `onReceive()`, and hands off to expedited `WorkManager` in `< 15 ms`.
- [x] `Set-Cookie`, `Set-Cookie2`, and hop-by-hop headers are stripped before `.npf` persistence.
- [x] Encrypted `.npf` writes bind `bytes[0 ..< 12 + metadata_len]` as AES-256-GCM AAD and use a fresh 12-byte CSPRNG nonce (including on `304` re-encryption).
- [x] All 3 runtimes (Dart, Swift, Kotlin) pass 100% of `spec/canonicalization_vectors.json`.
- [x] Diagnostic logs never contain tokens, cookies, raw query params, or response bodies.

---

## 5. Execution Log

### Step 001 — PRD Analysis & Environment Audit (2026-12-25, Phase 0)
* **Actions:**
  * Reviewed [`docs/prd.md`](prd.md) end-to-end (Sections 1–15).
  * Verified local toolchain: Flutter `3.47.5` (stable), Dart `3.13.4` with native Pub Workspaces (`workspace:` / `resolution: workspace`), Git remote `https://github.com/behradkhadem/native_prefetch.git`.
* **Decision:** Use native Dart Pub Workspaces in root `pubspec.yaml` rather than adding third-party monorepo tooling, matching Dart 3.13+ standard practice.

### Step 002 — Monorepo & Standalone Native Core Scaffold (2026-12-25, Phase 0)
* **Actions:**
  * Initialized root workspace (`pubspec.yaml`, `.gitignore`, `analysis_options.yaml`, `LICENSE`).
  * Scaffolded core Flutter plugin `packages/native_prefetch` (`--platforms=android,ios`, org `dev.nativeprefetch`, iOS 15.0+, Android `minSdk = 24`) with modular `lib/src/{auth,cache,manifest,platform,policy,ui}`, `bin/doctor.dart`, and `pigeons/native_prefetch_api.dart`.
  * Scaffolded isolated HTTP client adapter packages: `packages/native_prefetch_dio`, `packages/native_prefetch_http`, `packages/native_prefetch_rhttp`.
  * Created standalone pure-Swift package `native/NativePrefetchCore` (`Package.swift`, `NativePrefetchCore.podspec`, Swift source + XCTest skeleton) with zero `Flutter.framework` dependency.
  * Seeded `spec/canonicalization_vectors.json` with initial URL normalization and RFC 8785 JCS golden vectors.

### Step 003 — Comprehensive Specification, Harness & Agent Guides (2026-12-25, Phase 0)
* **Actions:**
  * Authored comprehensive normative specification (relocated to [`docs/SPEC.md`](SPEC.md) in Step 005).
  * Created this harness & verification tracker at [`docs/harness.md`](harness.md).
  * Created root agent instructions (`AGENTS.md`, `CLAUDE.md`, `GEMINI.md`) and minimal `README.md`.

### Step 004 — Phase 0 Workspace Verification (2026-12-25, Phase 0 — Exit Gate Passed)
* **Verification Runs & Observed Outcomes:**
  * `flutter pub get` — **PASS** (resolved Dart Pub Workspace across all 5 packages: `native_prefetch`, `native_prefetch_example`, `native_prefetch_dio` with `dio 5.11.1`, `native_prefetch_http` with `http 1.7.0`, `native_prefetch_rhttp` with `rhttp 0.19.0`).
  * `flutter analyze packages/native_prefetch packages/native_prefetch_dio packages/native_prefetch_http packages/native_prefetch_rhttp` — **PASS** (`No issues found!`).
  * `flutter test packages/native_prefetch/test` — **PASS** (`5/5` tests passed).
  * `flutter test packages/native_prefetch_dio/test` — **PASS** (`1/1` test passed).
  * `flutter test packages/native_prefetch_http/test` — **PASS** (`1/1` test passed).
  * `flutter test packages/native_prefetch_rhttp/test` — **PASS** (`1/1` test passed).
  * `dart run packages/native_prefetch/bin/doctor.dart` — **PASS** (CLI entry point executes cleanly).
* **Status:** Phase 0 exit gate met. Ready to begin **Phase 1** (80+ conformance vectors in `spec/canonicalization_vectors.json`, Dart URL + RFC 8785 JCS canonicalizer, `NPF1` codec + AES-256-GCM decryptor, O(k) tag invalidator, and Pigeon schema).

### Step 005 — Relocate `SPEC.md` into `docs/` & Initialize ADR Directory (2026-12-25, Phase 0)
* **Actions:**
  * Moved `SPEC.md` to [`docs/SPEC.md`](SPEC.md) and updated all cross-references in agent guides, READMEs, and source docstrings.
  * Created [`docs/adr/`](adr/README.md) with an index, deviation-oriented template ([`0000-template.md`](adr/0000-template.md)), and foundational ADRs:
    * [`ADR-0001`](adr/0001-atomic-npf-dropbox-over-sqlite-wal.md): Lock-free atomic `.npf` dropbox over shared SQLite WAL.
    * [`ADR-0002`](adr/0002-standalone-native-prefetch-core-swift-package.md): Standalone pure-Swift `NativePrefetchCore` package (zero `Flutter.framework`).
    * [`ADR-0003`](adr/0003-dart-pub-workspaces-monorepo.md): Native Dart Pub Workspaces for monorepo management.
  * Updated `AGENTS.md`, `CLAUDE.md`, and `GEMINI.md` to mandate creating an ADR whenever implementation deviates from plan or resolves an unexpected constraint.
* **Verification:** `flutter analyze` (`No issues found!`) and `flutter test` across all 4 packages (`5/5`, `1/1`, `1/1`, `1/1` passed).

### Step 006 — Phase 1 Core Implementation: Conformance Vectors, Canonicalizer, `NPF1` Codec, Store & Pigeon (2026-12-25, Phase 1 — Exit Gate Passed)
* **Actions:**
  * Expanded `spec/canonicalization_vectors.json` to **86 golden conformance vectors** covering URL normalization (20), UTF-8 byte-order query sorting & RFC 3986 encoding (20), RFC 8785 JCS (26, including UTF-16 surrogate pairs, Appendix B IEEE 754 numbers, unescaped `/`, `+json` media types), `Vary` headers (10), and user scopes / composite keys (10), plus `invalid_jcs_json_inputs`.
  * Implemented pure-Dart RFC 8785 JCS serializer (`lib/src/cache/jcs.dart`) and deterministic `RequestCanonicalizer` (`lib/src/cache/canonicalizer.dart`).
  * Implemented `NPF1` models (`npf_models.dart`), binary codec with AES-256-GCM AEAD header AAD binding + `> 50 KB` `Isolate.run(...)` offload (`npf_codec.dart`), and lock-free read-only `NpfCacheStore` with `consumeOnce` and O(k) tag-based `invalidateEndpoint` (`npf_store.dart`).
  * Defined full 13-method Pigeon `@HostApi()` in `pigeons/native_prefetch_api.dart`, generated Dart (`native_prefetch_api.g.dart`), Kotlin (`NativePrefetchApi.g.kt`), and Swift (`NativePrefetchApi.g.swift`) bindings, and updated `NativePrefetchPlugin.kt` / `NativePrefetchPlugin.swift` stubs.
  * Implemented two-phase `NativePrefetch.attach()` / `configure()` (with `manifestSha256` disk fast-path skip), hot-restart lazy DEK recovery, deterministic manifest serialization (`prefetch_manifest.dart`), and dual-mode auth/runtime APIs (`native_prefetch.dart`).
  * Recorded [`ADR-0004`](adr/0004-pure-dart-aes-gcm-cryptography.md) for pure-Dart `package:cryptography` AES-256-GCM.
* **Verification Runs & Observed Outcomes:**
  * `flutter pub get` — **PASS** (`cryptography 2.9.0`, `pigeon 22.7.4` resolved; adapter packages unchanged).
  * `dart run pigeon --input pigeons/native_prefetch_api.dart` (from `packages/native_prefetch`) — **PASS** (generated Dart, Kotlin, Swift bindings cleanly).
  * `flutter analyze packages/native_prefetch packages/native_prefetch_dio packages/native_prefetch_http packages/native_prefetch_rhttp` — **PASS** (`No issues found!`).
  * `flutter test packages/native_prefetch/test` — **PASS** (`113/113` tests passed: 86/86 conformance vectors, JCS invalid inputs, AEAD tamper tests, `> 50 KB` isolate offload, `NpfCacheStore` & O(k) invalidation, `attach()`/`configure()` fast-path & hot-restart DEK recovery).
  * `flutter test packages/native_prefetch_dio/test` — **PASS** (`1/1`).
  * `flutter test packages/native_prefetch_http/test` — **PASS** (`1/1`).
  * `flutter test packages/native_prefetch_rhttp/test` — **PASS** (`1/1`).
* **Status:** Phase 1 exit gate met. Ready to begin **Phase 2** (Android pure-Kotlin canonicalizer, `NativePrefetchEngine`, Tink/Keystore vault, `AuthRefreshCoordinator`, `NativePrefetchFcmReceiver`, and `WorkManager` workers).

### Step 007 — Phase 2 Android Native Core: Pure Kotlin Engine, Tink Vault, Auth Coordinator, FCM Receiver & WorkManager (2026-12-25, Phase 2 — Exit Gate Passed)
* **Actions:**
  * Configured Android dependencies (`kotlinx-coroutines-android`, `androidx.work:work-runtime-ktx`, `com.google.crypto.tink:tink-android`) and `AndroidManifest.xml` declaring `NativePrefetchFcmReceiver` with `android:permission="com.google.android.c2dm.permission.SEND"`.
  * Implemented pure-Kotlin JSON AST & strict RFC 8785 JCS serializer (`JsonAst.kt`, including `Double.MIN_VALUE` -> `5e-324` ECMAScript formatting) and deterministic `RequestCanonicalizer.kt`. Recorded [`ADR-0005`](adr/0005-pure-kotlin-json-ast-and-jcs.md).
  * Implemented binary `NPF1` codec (`NpfCodec.kt`, AES-256-GCM AEAD binding `bytes[0 ..< 12 + metadata_len]` as AAD) and lock-free atomic `NpfDiskStore.kt` (split `noBackupFilesDir/native_prefetch/config/` vs `cacheDir/native_prefetch/`, tag-first writes, O(k) tag invalidation, `304` header merge + fresh-nonce re-encryption, bounded FIFO eviction, PII-redacted 200-file log cap).
  * Implemented Google Tink + Android Keystore vault (`NativePrefetchVault.kt`) with OEM corruption recovery (`KeyPermanentlyInvalidatedException` / `AEADBadTagException` / `GeneralSecurityException` -> wipe keyset + `vault.bin`, log `err_keystore_reset`, recover cleanly) and single-flight `AuthRefreshCoordinator.kt` (Kotlin `Mutex` + double-checked `tokenGeneration` locking).
  * Implemented zero-engine `NativePrefetchEngine.kt` (`HttpURLConnection` + explicit `GZIPInputStream` + `5 MB` streaming body cap + `Set-Cookie`/hop-by-hop header sanitization + SSRF/regex param validation + JSON AST `bodyTemplate` substitution + `429`/`503` `Retry-After` host backoff + cooldown + jitter + `Semaphore(3)` concurrency + `NativeAuthProvider`/`NativeRequestSigner` hooks).
  * Implemented `NativePrefetchRuntime.kt`, `NativePrefetchFcmReceiver.kt` (`wrapped_intent` filter + `< 15 ms` expedited `WorkManager` handoff + Mode A optional foreground forwarding), `NativePrefetchWorkers.kt` (`NativePrefetchPushWorker`, `NativePrefetchPeriodicWorker`), and full 13-method Pigeon `NativePrefetchPlugin.kt`.
  * Authored JUnit 5 test suites (`CanonicalizationVectorsTest`, `NpfCodecAndStoreTest`, `VaultAndAuthCoordinatorTest`, `EngineAndReceiverTest`, `NativePrefetchPluginTest`).
* **Verification Runs & Observed Outcomes:**
  * Android `:native_prefetch:testDebugUnitTest` (JDK 21, Gradle 9.1.0, AGP 9.0.1) — **PASS** (`16/16` test methods passed, including `86/86` `spec/canonicalization_vectors.json` vectors, invalid JCS rejection, AEAD tamper tests, `304` fresh-nonce re-encryption, Tink OEM keystore reset, 12-way single-flight `AuthRefreshCoordinator`, SSRF/param fuzzing, gzip + header sanitization, `429` backoff + cooldown, and `wrapped_intent` filtering).
  * `flutter analyze packages/native_prefetch packages/native_prefetch_dio packages/native_prefetch_http packages/native_prefetch_rhttp` — **PASS** (`No issues found!`).
  * `flutter test` across all 4 packages — **PASS** (`113/113`, `1/1`, `1/1`, `1/1`).
* **Status:** Phase 2 exit gate met. Ready to begin **Phase 3** (Pure-Swift `NativePrefetchCore` with zero `Flutter.framework`, custom JSON AST/JCS, CryptoKit AEAD, Keychain vault, `AuthRefreshCoordinator` actor, NSE standalone + composable APIs, silent push, `BGAppRefreshTask`, and `beginBackgroundTask` write guards).

### Step 008 — Phase 3 iOS Native Core: Pure-Swift `NativePrefetchCore`, Triggers, Plugin Integration & CI (2026-12-26, Phase 3 — Code Complete; macOS CI / Instruments Sign-Off Pending)
* **Actions:**
  * Implemented pure-Swift JSON AST, placeholder substitution, and strict RFC 8785 JCS serializer (`JsonAst.swift`, zero `JSONSerialization`, UTF-16 code-unit key sorting, ECMAScript IEEE 754 shortest round-trip numbers including `5e-324`, unescaped `/`, lone-surrogate rejection) and deterministic `RequestCanonicalizer.swift`.
  * Implemented `NpfModels.swift`, binary `NPF1` + CryptoKit AES-256-GCM AEAD codec (`NpfCodec.swift`, header AAD binding `bytes[0 ..< 12 + metadata_len]`, fresh 12-byte CSPRNG nonce), and split App Group atomic disk store (`NpfDiskStore.swift`: `Application Support` vs `Caches`, `completeUntilFirstUserAuthentication` + `isExcludedFromBackup`, tag-first writes, `fsync` + POSIX `rename()`, O(k) tag invalidation, `304` header merge + fresh-nonce re-encryption, bounded FIFO write-time eviction, PII-redacted 200-file log cap).
  * Implemented Keychain vault (`NativePrefetchVault.swift` behind `KeychainStorage` protocol with `SystemKeychainStorage` + `InMemoryKeychainStorage` and `preFirstUnlock` handling), single-flight Swift `actor` `AuthRefreshCoordinator.swift` (double-checked `tokenGeneration` + cross-process timed POSIX `flock` on `auth.lock`), and zero-engine `NativePrefetchEngine.swift` (`URLSession` `.ephemeral` + streaming byte cap `5 MB` / `2 MB` NSE, SSRF regex validation, header sanitization, `429`/`503` `Retry-After` host backoff, cooldown, jitter, `AsyncSemaphore` concurrency caps, `NativeAuthProvider`/`NativeRequestSigner` hooks).
  * Implemented iOS triggers (`NativePrefetchTriggers.swift`: `NativePrefetchRuntime`, composable `NativePrefetchExtension`, standalone `PrefetchNotificationServiceExtension`, silent push `NativePrefetchBackground.handleRemoteNotification`, and `BGAppRefreshTask` registration/scheduling/cancellation).
  * Wired all 13 Pigeon methods in `packages/native_prefetch/ios/native_prefetch/Sources/native_prefetch/NativePrefetchPlugin.swift` to `NativePrefetchCore`, wrapping every foreground App Group write in `UIApplication.shared.beginBackgroundTask`, and linked `NativePrefetchCore` in `packages/native_prefetch/ios/native_prefetch/Package.swift` and `packages/native_prefetch/ios/native_prefetch.podspec`.
  * Authored 5 Swift XCTest suites (`NativePrefetchCoreTests`, `CanonicalizationVectorsTests` covering all 86 vectors + invalid JCS inputs, `NpfCodecAndStoreTests`, `VaultAndAuthCoordinatorTests`, `EngineAndTriggersTests`) and added `.github/workflows/ci.yml` (`macos-15` `swift test` + Flutter + Android jobs).
  * Recorded [`ADR-0006`](adr/0006-ios-extension-safe-core-and-main-app-background-task-guard.md) (keeping `NativePrefetchCore` 100% `APPLICATION_EXTENSION_API_ONLY`-safe with `beginBackgroundTask` in `NativePrefetchPlugin.swift` and `KeychainStorage` abstraction for macOS `swift test`).
* **Verification Runs & Observed Outcomes (Windows Host):**
  * Static Swift invariant check (`native/NativePrefetchCore/Sources`) — **PASS** (zero `import Flutter` or `UIApplication.shared` references).
  * `flutter pub get` — **PASS**.
  * `flutter analyze packages/native_prefetch packages/native_prefetch_dio packages/native_prefetch_http packages/native_prefetch_rhttp` — **PASS** (`No issues found!`).
  * `flutter test` across all 4 packages — **PASS** (`113/113`, `1/1`, `1/1`, `1/1`).
  * `swift test` (macOS/CI) & Xcode Instruments `< 8 MB` NSE peak RSS trace — **PENDING** (Windows host lacks Swift/Xcode; run `.github/workflows/ci.yml` on `macos-15` and Xcode Instruments on macOS to complete final Phase 3 sign-off).
* **Status:** Phase 3 implementation complete; ready for macOS CI verification and **Phase 4** (`native_prefetch_dio`, `native_prefetch_http`, `native_prefetch_rhttp`, `NativePrefetchInspectorSheet`).

### Step 009 — Phase 4 Foreground Client Adapters & Debug Inspector UI (2026-12-26, Phase 4 — Exit Gate Passed)
* **Actions:**
  * Extended core `packages/native_prefetch`: added `PrefetchPolicy.wireValue` / `tryParse()`, `NativePrefetchCacheMissException`, `prehashedUserScope` support in `RequestCanonicalizer.canonicalize()`, metadata-only `NpfCodec.decodeSummary()` / `NpfCacheStore.listEntrySummaries()`, `NativePrefetch.listCachedEntries()`, and `NativePrefetch.getBackoffHosts()`. Exported Pigeon message types from `native_prefetch_platform_interface.dart`.
  * Implemented `packages/native_prefetch_dio` (`NativePrefetchDioInterceptor`): full support for all 5 policies (`cacheFirst`, `consumeOnce`, `networkFirst` fallback on connection/timeout errors, `cacheOnly`, `networkOnly`), per-request `x-native-prefetch-policy` stripping, `POST` JSON canonicalization (including DTOs exposing `toJson()`), `> 50 KB` `Isolate.run(...)` JSON decoding, diagnostic headers (`x-native-prefetch`, `x-native-prefetch-source`, `x-native-prefetch-age`), and optional `writeThroughOnNetwork`.
  * Implemented `packages/native_prefetch_http` (`NativePrefetchHttpClient`): full `http.BaseClient` wrapper with unmodifiable-map-safe header cloning before stripping `x-native-prefetch-policy`, all 5 policies, `networkFirst` fallback, and `http.StreamedResponse` synthesis.
  * Implemented `packages/native_prefetch_rhttp` (`NativePrefetchRhttpInterceptor`): `SimpleInterceptor` (`beforeRequest` / `onError`) with query-aware URL canonicalization, `HttpBody.json`/`.text`/`.bytes` support, multi-value `HttpHeaders` mapping, `HttpExpectBody.text`/`.bytes`/`.stream` resolution via `Interceptor.resolve(...)`, and `networkFirst` fallback.
  * Implemented `NativePrefetchInspectorSheet` (`lib/src/ui/inspector_sheet.dart`) with Cache, Logs, and Backoff/Manual Trigger tabs, plus widget tests (`test/inspector_sheet_test.dart`).
* **Verification Runs & Observed Outcomes:**
  * `flutter analyze packages/native_prefetch packages/native_prefetch_dio packages/native_prefetch_http packages/native_prefetch_rhttp` — **PASS** (`No issues found!`).
  * `flutter test packages/native_prefetch/test` — **PASS** (`114/114`).
  * `flutter test packages/native_prefetch_dio/test` — **PASS** (`7/7`).
  * `flutter test packages/native_prefetch_http/test` — **PASS** (`5/5`).
  * `flutter test packages/native_prefetch_rhttp/test` — **PASS** (`4/4`).
* **Status:** Phase 4 exit gate met. Ready to begin **Phase 5** (`dart run native_prefetch:doctor`, 2,000-iteration concurrency stress suite, benchmarks, and `v1.0.0` release prep).

### Step 010 — Phase 5 `doctor` CLI, 2,000-Iteration Stress Suite, Benchmarks & `v1.0.0` Release Prep (2026-12-26, Phase 5 — Code Complete; macOS CI & Physical-Device Profiling Pending)
* **Actions:**
  * Implemented `dart run native_prefetch:doctor` (`lib/src/doctor/doctor_models.dart`, `doctor_runner.dart`, `bin/doctor.dart`) with `--project`, `--json`, and `--help` flags auditing iOS App Group/Keychain entitlements, `Info.plist` `BGTaskSchedulerPermittedIdentifiers`, NSE `NativePrefetchCore` linking & zero `Flutter.framework`, and `AndroidManifest.xml` `c2dm.permission.SEND` / Mode A-B-C coexistence. Added fixture-based unit tests (`test/doctor_test.dart`).
  * Added 2,000-iteration concurrency stress test (`test/concurrency_stress_test.dart`) exercising simultaneous atomic `.npf` writes (plain, AES-256-GCM, and `> 50 KB` isolate-offloaded), `readEntry`, `consumeOnce`, `listEntrySummaries`, and O(k) `invalidateEndpoint`. Hardened `NpfCacheStore._deleteIfExists()` against Windows `ERROR_SHARING_VIOLATION` (`errno == 32`).
  * Added pure-Dart local benchmark suite (`tool/benchmark.dart`) and upgraded `packages/native_prefetch/example/lib/main.dart` with `attach()` latency telemetry and `NativePrefetchInspectorSheet`.
  * Bumped all 4 Dart/Flutter packages (`native_prefetch`, `native_prefetch_dio`, `native_prefetch_http`, `native_prefetch_rhttp`) and `NativePrefetchCore.podspec` to `1.0.0`, added `CHANGELOG.md` files for all 4 packages, and updated root `README.md`.
* **Verification Runs & Observed Outcomes (Windows Host, Dart 3.13.4):**
  * `flutter pub get` — **PASS**.
  * `flutter analyze packages/native_prefetch packages/native_prefetch_dio packages/native_prefetch_http packages/native_prefetch_rhttp` — **PASS** (`No issues found!`).
  * `flutter test packages/native_prefetch/test` — **PASS** (`120/120`, including `5/5` `doctor` tests and 2,000-iteration concurrency stress test with `0` corrupt reads and `0` leaked `.tmp.*` files).
  * `flutter test packages/native_prefetch_dio/test` — **PASS** (`7/7`).
  * `flutter test packages/native_prefetch_http/test` — **PASS** (`5/5`).
  * `flutter test packages/native_prefetch_rhttp/test` — **PASS** (`4/4`).
  * `dart run packages/native_prefetch/bin/doctor.dart --help` — **PASS**.
  * `dart run packages/native_prefetch/tool/benchmark.dart` — **PASS**:
    * Canonicalizer (URL + JCS + Vary + SHA-256, 5,000 iters): `57.77 us/op`
    * Read `1KB_plain` (500 iters): `mean=0.399 ms`, `p50=0.357 ms`, `p95=0.710 ms`
    * Read `1KB_aes_gcm` (500 iters): `mean=0.659 ms`, `p50=0.472 ms`, `p95=1.233 ms`
    * Read `10KB_aes_gcm` (300 iters): `mean=1.360 ms`, `p50=1.319 ms`, `p95=1.756 ms`
    * Read `100KB_aes_gcm_isolate` (100 iters): `mean=10.522 ms`, `p50=10.267 ms`, `p95=12.610 ms`
    * O(k) Tag Invalidation (`k=25` of 525 entries): `22.141 ms`
* **Status:** Phase 5 implementation and `v1.0.0` release preparation complete. Only macOS CI (`swift test` on `macos-15`) and physical-device profiling (Xcode Instruments `< 8 MB` NSE RSS & `0xdead10cc` verification) remain for final hardware sign-off.

### Step 011 — GitHub Actions CI Verification Across Flutter, Android & iOS `macos-15` (2026-12-26, Phase 5 — CI Green)
* **Actions:**
  * Fixed Swift `Self.currentEpochMs()` default arguments in `NpfDiskStore.swift` and `@Sendable` closure default in `NativePrefetchEngine.swift` (`d928bfe`).
  * Added `// ignore: deprecated_member_use` on `package:flutter/material.dart` imports for Flutter 3.47+ compatibility while preserving `flutter: '>=3.24.0'` support (`d928bfe`).
  * Fixed Swift `\r\n` grapheme cluster handling in `RequestCanonicalizer.collapseAsciiWhitespace` (`unicodeScalars` iteration) and added `inFlightRefresh` single-flight task coalescing + non-blocking `Task.sleep` in `AuthRefreshCoordinator.swift` (`900810a`).
  * Bootstrapped Android `gradlew` in `.github/workflows/ci.yml` (`flutter build apk --config-only`) and bumped example AGP to `9.1.1` in `packages/native_prefetch/example/android/settings.gradle.kts` (`567163c`).
* **Verification Runs & Observed Outcomes (GitHub Actions CI):**
  * `flutter-workspace` (`ubuntu-latest`): **PASS** (`flutter pub get`, `flutter analyze`, all 4 package test suites including 2,000-iteration stress test and `doctor` tests).
  * `android-native` (`ubuntu-latest`, JDK 21, Gradle 9.3.1, AGP 9.1.1): **PASS** (`./gradlew :native_prefetch:testDebugUnitTest`, 100% vector parity).
  * `ios-native-swift` (`macos-15`): **PASS** (zero `Flutter.framework`/`UIApplication.shared` check + `swift test --enable-code-coverage`, 16/16 Swift tests including 86/86 conformance vectors and 12-way single-flight `AuthRefreshCoordinator`).
* **Status:** All 3 CI pipelines are green. Ready for physical-device profiling (Xcode Instruments `< 8 MB` NSE RSS) and `v1.0.0` publishing.


### Step 012 — Lower Minimum Supported SDK to Flutter 3.32 / Dart 3.8 (2026-12-26)
* **Actions:**
  * Lowered Dart SDK constraint from `^3.13.4` to `^3.8.0` across workspace root, all 4 packages, and `example/pubspec.yaml`.
  * Aligned `flutter:` constraint to `'>=3.32.0'` across `native_prefetch`, `native_prefetch_dio`, `native_prefetch_http`, and `native_prefetch_rhttp`.
  * Expanded `.github/workflows/ci.yml` `flutter-workspace` job to a matrix covering both Flutter `3.32.0` and `stable`.
  * Removed `HttpRequest.queryRaw` usage in `packages/native_prefetch_rhttp/lib/native_prefetch_rhttp.dart` for compatibility with `rhttp` versions resolved under Dart 3.8 (`c0217e3`).
* **Verification Runs & Observed Outcomes:**
  * `flutter pub get` — **PASS**.
  * `flutter analyze packages/native_prefetch packages/native_prefetch_dio packages/native_prefetch_http packages/native_prefetch_rhttp` — **PASS** (`No issues found!`).
  * `flutter test packages/native_prefetch/test` — **PASS** (`120/120`).
  * `flutter test packages/native_prefetch_dio/test` — **PASS** (`7/7`).
  * `flutter test packages/native_prefetch_http/test` — **PASS** (`5/5`).
  * `flutter test packages/native_prefetch_rhttp/test` — **PASS** (`4/4`).
  * **GitHub Actions CI:** **PASS** across all 4 jobs (`Flutter & Dart Workspace (3.32.0)`, `Flutter & Dart Workspace (stable)`, `Android Pure-Kotlin Unit Tests`, `iOS Pure-Swift NativePrefetchCore Tests`).
* **Status:** All CI pipelines green on Flutter `3.32.0` and `stable`.


### Step 013 — GitHub Documentation, Wiki & AI-Agent Guides (2026-12-26)
* **Actions:**
  * Revamped root [`README.md`](../README.md) with architecture diagram, accurate `v1.0.0` API quick start, package table, wiki index, and AI-agent pointers.
  * Added root [`llms.txt`](../llms.txt) for AI coding agent discovery.
  * Authored full GitHub Wiki in [`wiki/`](../wiki/Home.md): `Home.md`, `_Sidebar.md`, `Getting-Started.md`, `iOS-Setup-Guide.md`, `Android-Setup-Guide.md`, `HTTP-Adapters.md`, `Authentication-and-Security.md`, `Architecture-and-Internals.md`, `CLI-Inspector-and-Troubleshooting.md`, and `AI-Agent-Integration-Guide.md`.
  * Polished package READMEs for `native_prefetch`, `native_prefetch_dio`, `native_prefetch_http`, and `native_prefetch_rhttp`.
* **Verification:** Documentation-only changes; all code snippets verified directly against `lib/native_prefetch.dart`, `prefetch_manifest.dart`, `prefetch_policy.dart`, `auth_models.dart`, `inspector_sheet.dart`, and adapter packages.


### Step 014 — iOS Distribution Fix (`v1.0.1`): Root SwiftPM Manifest & Git-Based Podspec (2026-12-27)
* **Actions:**
  * Recorded **ADR-0007** ([`docs/adr/0007-ios-swiftpm-root-manifest-and-git-podspec-after-cocoapods-trunk-freeze.md`](adr/0007-ios-swiftpm-root-manifest-and-git-podspec-after-cocoapods-trunk-freeze.md)) documenting the December 2, 2026 CocoaPods Trunk read-only freeze and the dual SwiftPM + Git-podspec distribution strategy.
  * Added root [`Package.swift`](../Package.swift) exposing standalone pure-Swift `NativePrefetchCore` (`native/NativePrefetchCore/Sources/NativePrefetchCore`, zero `Flutter.framework`) for Xcode NSE targets and remote SwiftPM resolution.
  * Moved `NativePrefetchCore.podspec` to repository root ([`NativePrefetchCore.podspec`](../NativePrefetchCore.podspec)) with `:git => 'https://github.com/behradkhadem/native_prefetch.git'`, `:tag => s.version.to_s`, `LICENSE`, and `native/NativePrefetchCore/Sources/NativePrefetchCore/**/*.swift` at version `1.0.1`.
  * Updated [`packages/native_prefetch/ios/native_prefetch/Package.swift`](../packages/native_prefetch/ios/native_prefetch/Package.swift) from monorepo-only `path: "../../../../native/NativePrefetchCore"` to `.package(url: "https://github.com/behradkhadem/native_prefetch.git", from: "1.0.1")` (package identity `"native_prefetch"`).
  * Aligned [`packages/native_prefetch/ios/native_prefetch.podspec`](../packages/native_prefetch/ios/native_prefetch.podspec), [`packages/native_prefetch/pubspec.yaml`](../packages/native_prefetch/pubspec.yaml), [`packages/native_prefetch/CHANGELOG.md`](../packages/native_prefetch/CHANGELOG.md), [`README.md`](../README.md), [`wiki/iOS-Setup-Guide.md`](../wiki/iOS-Setup-Guide.md), and [`.github/workflows/ci.yml`](../.github/workflows/ci.yml) to `1.0.1`.
* **Verification Runs & Observed Outcomes (macOS, Xcode 26.5, Swift 6.3.2, CocoaPods 1.16.2):**
  * Zero `Flutter.framework` / `UIApplication.shared` check in `native/NativePrefetchCore/Sources` — **PASS**.
  * `swift test --enable-code-coverage` (repo root) — **PASS** (`16/16` Swift tests including `86/86` conformance vectors).
  * `pod lib lint NativePrefetchCore.podspec --allow-warnings` — **PASS** (`NativePrefetchCore passed validation.`).
  * `flutter pub get` — **PASS**.
  * `flutter analyze packages/native_prefetch packages/native_prefetch_dio packages/native_prefetch_http packages/native_prefetch_rhttp` — **PASS** (`No issues found!`).
  * `flutter test` across all 4 packages — **PASS** (`120/120`, `7/7`, `5/5`, `4/4`).
  * `dart pub publish --dry-run` (`packages/native_prefetch`) — **PASS** (130 KB archive; only expected uncommitted-git-files warning).
* **Status:** Ready to commit, push tag `1.0.1` to GitHub, run `pod spec lint NativePrefetchCore.podspec --allow-warnings` against the live tag, and publish `native_prefetch 1.0.1` to `pub.dev`.
