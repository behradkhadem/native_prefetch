# Architecture & Internals

This page explains how `native_prefetch` achieves zero-engine background execution, crash-safe cross-process storage, and 100% cache-key parity across Dart, Swift, and Kotlin. For the full normative specification, see [`docs/SPEC.md`](../docs/SPEC.md).

---

## 1. Zero-Engine Background Execution

* **iOS:** `native/NativePrefetchCore` is a standalone pure-Swift package (SwiftPM + CocoaPods) with **zero `Flutter.framework` imports**. It runs inside `UNNotificationServiceExtension` (`< 8 MB` RSS), silent push handlers, and `BGAppRefreshTask`.
* **Android:** `packages/native_prefetch/android` executes in pure Kotlin via `NativePrefetchFcmReceiver` (`< 15 ms` handoff) → `WorkManager` (`NativePrefetchPushWorker` / `NativePrefetchPeriodicWorker`) using `HttpURLConnection` + explicit `GZIPInputStream`.
* **Foreground Flutter:** After `NativePrefetch.attach()`, adapters read `.npf` files directly via `dart:io` (read-only) with zero platform-channel round trips.

---

## 2. Lock-Free Atomic `.npf` Dropbox (`NPF1`)

`native_prefetch` deliberately avoids SQLite WAL, Hive, or C FFI databases across processes (see [ADR-0001](../docs/adr/0001-atomic-npf-dropbox-over-sqlite-wal.md)).

### Split Directory Layout

| Role | iOS Path (App Group Container) | Android Path | Contents |
| :--- | :--- | :--- | :--- |
| **Config Root** (durable) | `Library/Application Support/native_prefetch/config/` | `noBackupFilesDir/native_prefetch/config/` | `manifest.json`, `runtime_headers.json`, `backoff.json`, vault |
| **Cache Root** (purgeable) | `Library/Caches/native_prefetch/` | `cacheDir/native_prefetch/` | `entries/<sha256>.npf`, `tags/<endpointId>/<key>`, `logs/` |

### Atomic Write Protocol

1. Create empty tag marker `tags/<endpointId>/<cacheKey>`.
2. Write complete `NPF1` payload to `entries/<cacheKey>.npf.tmp.<pid>.<tid>`.
3. `fsync()` the temporary file.
4. Atomically `rename()` to `entries/<cacheKey>.npf`.
5. Enforce bounded FIFO eviction if total `entries/` bytes exceed `maxCacheSizeMb`.

Foreground readers never acquire locks: they open `entries/<cacheKey>.npf` directly and either see the complete old file or the complete new file.

### `NPF1` Binary Wire Format

```text
+-----------------------------------------------------------------+
| Bytes 0..3   | Magic: "NPF1" (0x4E 0x50 0x46 0x31)              |
| Byte  4      | Version: 0x01                                    |
| Byte  5      | Flags: bit 0 = encrypted (AES-256-GCM)           |
| Bytes 6..7   | Reserved (0x00 0x00)                             |
| Bytes 8..11  | metadata_len (uint32 big-endian)                 |
+-----------------------------------------------------------------+
| Bytes 12 ..< 12+metadata_len | UTF-8 JSON metadata              |
+-----------------------------------------------------------------+
| If plaintext (flags & 1 == 0):                                  |
|   raw response body bytes                                       |
| If encrypted (flags & 1 == 1):                                  |
|   [12-byte CSPRNG nonce] [ciphertext] [16-byte GCM auth tag]    |
|   AAD = bytes[0 ..< 12 + metadata_len]                          |
+-----------------------------------------------------------------+
```

---

## 3. Cross-Language Canonicalization Parity

Cache keys are `hex(SHA-256(canonical_string))` computed identically in Dart, Swift, and Kotlin:

1. **URL Normalization:** Lowercase scheme & host, strip default ports (`:80`, `:443`), resolve dot-segments, strip fragment, and sort query parameters by **unsigned UTF-8 byte order** with strict RFC 3986 percent-encoding.
2. **`POST` JSON Bodies (RFC 8785 JCS):**
   * Object keys sorted by **UTF-16 code-unit order** (matching ECMAScript / RFC 8785).
   * IEEE 754 shortest round-trip number formatting (e.g. `Double.MIN_VALUE` → `5e-324`).
   * Unescaped `/`.
   * Both Swift (`JsonAst.swift`) and Kotlin (`JsonAst.kt`) use custom pure-language JSON ASTs instead of platform serializers (see [ADR-0005](../docs/adr/0005-pure-kotlin-json-ast-and-jcs.md)).
3. **`Vary` Headers & User Scope:** Selected `varyHeaders` (sorted, lowercased names) and `userScope` (`"anonymous"` or `hex(SHA-256(utf8(userId)))`) are hashed into the key.
4. **Golden Conformance Suite:** All 3 runtimes are tested in CI against the exact same **86 vectors** in [`spec/canonicalization_vectors.json`](../spec/canonicalization_vectors.json).

---

## 4. `304 Not Modified` & O(k) Invalidation

* **Conditional Revalidation (`304`):** When a cached entry has an `ETag` or `Last-Modified`, background workers send `If-None-Match` / `If-Modified-Since`. On `304`, headers and `expiresAtMs` are merged, and the existing body is re-encrypted with a **fresh 12-byte nonce** before atomic `rename()`.
* **O(k) Tag Invalidation:** `NativePrefetch.invalidateEndpoint(endpointId)` lists only `tags/<endpointId>/` and deletes the matching `.npf` entries without scanning or opening any other cache files.
