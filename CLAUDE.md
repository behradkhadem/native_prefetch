# CLAUDE.md

Guidance for Claude Code when working in the `native_prefetch` repository.

## Primary References

Read these before making architectural or implementation changes:
* [`AGENTS.md`](AGENTS.md) — Canonical agent rules, monorepo layout, and non-negotiable invariants.
* [`docs/SPEC.md`](docs/SPEC.md) — Normative technical specification (NPF1 binary layout, AES-256-GCM AAD, RFC 8785 JCS, Pigeon API, Android/iOS contracts).
* [`docs/prd.md`](docs/prd.md) — Full product & architecture PRD.
* [`docs/adr/`](docs/adr/README.md) — Architecture Decision Records explaining key trade-offs and deviations from plan.
* [`docs/harness.md`](docs/harness.md) — Step-by-step execution log, phase status, and verification checklist.

## Key Constraints to Remember

* **Zero Background Flutter Engine:** Never boot Flutter/Dart from iOS NSE, silent push, `BGAppRefreshTask`, Android FCM, or `WorkManager`.
* **`native/NativePrefetchCore` Purity:** Pure Swift only; never import `Flutter` or depend on `Flutter.framework`.
* **Strict Adapter Dependencies:** Each adapter (`packages/native_prefetch_{dio,http,rhttp}`) depends only on `native_prefetch` + its single HTTP library.
* **Lock-Free `.npf` Storage:** Atomic tag-then-temp-then-rename writes; read-only `dart:io` foreground reads; split `Application Support`/`noBackupFilesDir` (config) vs `Caches`/`cacheDir` (cache); `beginBackgroundTask` around foreground iOS App Group writes.
* **Android Safety:** `NativePrefetchFcmReceiver` requires `com.google.android.c2dm.permission.SEND`, ignores `wrapped_intent`, does zero network I/O in `onReceive()`, and enqueues expedited `WorkManager` in `< 15 ms`. Use Google Tink (`tink-android`), never `EncryptedSharedPreferences`.
* **Cross-Language Parity:** Keep Dart, Swift, and Kotlin 100% aligned on `spec/canonicalization_vectors.json` (UTF-8 query sort + RFC 8785 JCS).

## Workflow & Verification

1. Check [`docs/harness.md`](docs/harness.md) for the active phase and current step.
2. Implement changes adhering strictly to [`docs/SPEC.md`](docs/SPEC.md) and root [`analysis_options.yaml`](analysis_options.yaml).
3. If an unexpected constraint forces a deviation from the plan, document why in a new ADR under [`docs/adr/`](docs/adr/README.md).
4. Run verification commands before finishing:
   ```bash
   flutter pub get
   flutter analyze packages/native_prefetch packages/native_prefetch_dio packages/native_prefetch_http packages/native_prefetch_rhttp
   flutter test packages/native_prefetch/test
   flutter test packages/native_prefetch_dio/test
   flutter test packages/native_prefetch_http/test
   flutter test packages/native_prefetch_rhttp/test
   ```
5. Record your step, files changed, and observed verification output in [`docs/harness.md`](docs/harness.md).
