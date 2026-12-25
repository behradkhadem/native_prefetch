# ADR-0001: Lock-Free Atomic `.npf` Dropbox over Shared SQLite WAL

* **Status:** Accepted
* **Date:** 2026-12-25
* **Phase:** Phase 0 (Baseline Architecture from PRD §6.1)
* **Related Docs:** [`docs/prd.md`](../prd.md), [`docs/SPEC.md`](../SPEC.md)

## Context & Trigger

`native_prefetch` must share cached HTTP responses between background native processes (iOS `UNNotificationServiceExtension`, `BGAppRefreshTask`, Android `WorkManager`) and the foreground Flutter/Dart process.

Sharing a SQLite WAL database across an iOS App Group or Android process boundary introduces two severe failure modes:
1. **iOS `0xdead10cc` watchdog terminations:** SQLite WAL relies on memory-mapped (`mmap`) `-shm` files. Because Flutter lifecycle events propagate asynchronously from UIKit to Dart, iOS RunningBoard can suspend the app while Dart holds a shared `-shm` lock, causing immediate process termination.
2. **Android native linker & library collisions:** Android API 24+ restricts `dlopen` of private system `libsqlite3.so`, forcing Dart SQLite plugins to bundle `sqlite3_flutter_libs`, which collides with apps using `sqlcipher_flutter_libs` and risks mismatched SQLite versions operating concurrently on the same WAL file.

## Decision

Use a **lock-free, per-key immutable binary file dropbox (`NPF1` `.npf` files)** with:
* Split storage roots (`Application Support`/`noBackupFilesDir` for persistent config; `Library/Caches`/`cacheDir` for purgeable cache).
* Crash-safe atomic write ordering: write zero-byte tag `tags/<endpointId>/<key>` first, write `entries/<key>.npf.tmp.<pid>.<tid>`, fsync, then POSIX atomic `rename()` to `entries/<key>.npf`.
* Strictly read-only O(1) foreground reads via `dart:io` (zero C FFI dependencies).
* Write-time TTL purge and Bounded FIFO eviction (`mtime` ascending) instead of read-time LRU updates.
* Foreground iOS App Group writes (`manifest.json`, `runtime_headers.json`, optional `writeThroughOnNetwork`) wrapped in `UIApplication.shared.beginBackgroundTask`.

## Alternatives Considered

* **Shared SQLite WAL across App Group / Android files:** Rejected due to `0xdead10cc` termination risk and Android `libsqlite3`/`sqlcipher` FFI collisions.
* **Hive / Isar cross-process store:** Rejected because non-atomic multi-process writes risk corruption and require Dart VM or native C bindings in both worlds.

## Consequences

* **Positive:** Eliminates `0xdead10cc` WAL lock crashes, zero C FFI linker conflicts, `< 2 ms` foreground reads in pure `dart:io`, O(k) zero-open endpoint invalidation via `tags/`.
* **Negative / Trade-offs:** Eviction is Bounded FIFO rather than true LRU (because foreground reads never update `mtime`), and `304 Not Modified` updates require rewriting the entry (and re-encrypting with a fresh nonce when AEAD is enabled).
