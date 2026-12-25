# GEMINI.md

Guidance for Gemini and Antigravity agents working in the `native_prefetch` repository.

## Required Context

Before editing code or planning phases, consult:
* [`AGENTS.md`](AGENTS.md) — Canonical cross-agent instructions and hard invariants.
* [`docs/SPEC.md`](docs/SPEC.md) — Normative specification (`NPF1` wire format, AEAD encryption, RFC 8785 JCS, Pigeon schema, platform contracts, phase exit gates).
* [`docs/prd.md`](docs/prd.md) — Architectural PRD and design rationale.
* [`docs/adr/`](docs/adr/README.md) — Architecture Decision Records documenting trade-offs and deviations from plan.
* [`docs/harness.md`](docs/harness.md) — Live engineering harness, phase tracker, and chronological step log.

## Non-Negotiable Rules

* **Zero Background Flutter Engine:** All background prefetch execution happens in pure Swift (`native/NativePrefetchCore`) and pure Kotlin (`packages/native_prefetch/android`).
* **Standalone Swift Core:** `native/NativePrefetchCore` MUST have zero `Flutter.framework` linkage so iOS `UNNotificationServiceExtension` stays under 8 MB peak RSS (24 MB Apple ceiling).
* **Adapter Isolation:** `native_prefetch_dio`, `native_prefetch_http`, and `native_prefetch_rhttp` MUST each depend solely on `native_prefetch` and their single HTTP client.
* **Atomic `.npf` Storage & Split Retention:** Never use shared SQLite WAL across processes. Keep config in `Application Support` / `noBackupFilesDir` and cache in `Caches` / `cacheDir`. Wrap foreground iOS App Group writes in `beginBackgroundTask`.
* **Security & Parity:** Enforce allowlisted `endpoint_id`s, regex param validation, header sanitization (`Set-Cookie` + hop-by-hop stripped), AES-256-GCM AAD over `bytes[0 ..< 12 + metadata_len]`, single-owner native `AuthRefreshCoordinator` in Mode 2, `c2dm.permission.SEND` + `wrapped_intent` filtering + `< 15 ms` WorkManager handoff on Android, and 100% parity on `spec/canonicalization_vectors.json`.

## Execution & Harness Discipline

1. Work phase-by-phase following [`docs/SPEC.md`](docs/SPEC.md) §11 and [`docs/harness.md`](docs/harness.md) §2.
2. Whenever implementation deviates from plan or encounters an unexpected platform/SDK constraint, record the rationale in a new ADR under [`docs/adr/`](docs/adr/README.md).
3. Validate every change with:
   ```powershell
   flutter pub get
   flutter analyze packages/native_prefetch packages/native_prefetch_dio packages/native_prefetch_http packages/native_prefetch_rhttp
   flutter test packages/native_prefetch/test
   flutter test packages/native_prefetch_dio/test
   flutter test packages/native_prefetch_http/test
   flutter test packages/native_prefetch_rhttp/test
   ```
4. Append a concise step summary with exact command outcomes to [`docs/harness.md`](docs/harness.md) after every milestone.
