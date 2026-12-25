# Design & Architecture Specification: `native_prefetch` (v1.0)

**Zero-Engine Native Background HTTP Prefetching & Atomic Shared Disk Caching for Flutter**

* **Document Status:** Architectural Specification & Engineering Blueprint (`v1.0`)
* **Target Platforms:** iOS 15+, Android API 24+ (Android 7.0+)
* **Target Clients:** `dio`, `package:http`, `rhttp`

---

## Table of Contents

1. [Executive Summary](#1-executive-summary)
2. [Problem Statement & Strategic Positioning](#2-problem-statement--strategic-positioning)
3. [Ecosystem Gap Analysis](#3-ecosystem-gap-analysis)
4. [Package, Monorepo & Native Distribution Structure](#4-package-monorepo--native-distribution-structure)
5. [System Architecture](#5-system-architecture)
6. [Shared Storage, Atomic `.npf` Dropbox & Envelope Encryption](#6-shared-storage-atomic-npf-dropbox--envelope-encryption)
7. [Cache Key Canonicalization Specification (URL & RFC 8785 JCS)](#7-cache-key-canonicalization-specification-url--rfc-8785-jcs)
8. [Trigger Subsystem & Platform Integration Contracts](#8-trigger-subsystem--platform-integration-contracts)
9. [Native HTTP Execution Engine & Operational Safeguards](#9-native-http-execution-engine--operational-safeguards)
10. [Security, Authentication & Privacy Architecture](#10-security-authentication--privacy-architecture)
11. [Public Dart API, Client Adapters & Developer Tooling](#11-public-dart-api-client-adapters--developer-tooling)
12. [Platform Realities, Constraints & Edge Cases](#12-platform-realities-constraints--edge-cases)
13. [Testing, Conformance & Performance Validation Strategy](#13-testing-conformance--performance-validation-strategy)
14. [Implementation Roadmap (v1.0)](#14-implementation-roadmap-v10)
15. [Summary of Core Architectural Principles](#15-summary-of-core-architectural-principles)

---

## 1. Executive Summary

`native_prefetch` is a modular Flutter plugin suite that fetches and caches HTTP API responses **while a Flutter application is backgrounded, terminated, or force-quit—without booting the Flutter Engine or Dart VM**.

It bridges background native execution and foreground Dart networking through a **lock-free atomic file dropbox** (`.npf` binary entries) backed by OS-protected shared storage and optional AES-256-GCM envelope encryption:

1. **Background World (Pure Native):** Swift (`URLSession`) and Kotlin (`HttpURLConnection` / `WorkManager`) wake up via push notifications or OS schedulers, authenticate via either a pluggable native auth provider or a native-coordinated OAuth2 vault, fetch allowlisted `GET`/`HEAD`/`POST` endpoints, sanitize response headers, and atomically write `.npf` entries to disk.
2. **Foreground World (Zero-Refactor Dart):** Drop-in adapters for `dio`, `package:http`, and `rhttp` attach in `<3ms` at startup, compute identical canonical cache keys (including RFC 8785 JCS for `POST` JSON bodies), and resolve fresh entries directly via `dart:io` in **`<2ms`**—with zero C FFI SQLite conflicts, zero App Group SQLite WAL `0xdead10cc` crashes, and zero changes to existing repositories or state management.

---

## 2. Problem Statement & Strategic Positioning

### 2.1 The Cold-Start Latency Gap in Flutter
When a user taps a push notification and cold-launches a Flutter app:
1. The OS cold-launches the app process (~200–400ms).
2. The Flutter Engine initializes and boots the Dart isolate (~150–300ms).
3. Routing resolves, credentials load, and the UI renders a loading skeleton.
4. The HTTP client establishes TCP + TLS and fetches the payload (~300–1500ms).

Users routinely wait **1–2.5 seconds staring at spinners** before meaningful content renders.

### 2.2 Why Existing Flutter Background Approaches Fail
Booting a headless Flutter Engine via `workmanager`, `background_fetch`, or `firebase_messaging` (`onBackgroundMessage`) hits fundamental OS constraints:

| Limitation | Impact of Booting a Headless Flutter Engine |
| :--- | :--- |
| **Memory Overhead** | Spinning up the Flutter Engine + Dart VM consumes **30–60 MB of RAM** just to run a single HTTP request. |
| **iOS 24 MB Extension Wall** | When a user force-quits an iOS app, neither `BGAppRefreshTask` nor silent pushes (`content-available: 1`) execute. The **only** hook that runs while force-quit is a visible push invoking a `UNNotificationServiceExtension`, strictly capped at **24 MB RAM**. Booting Flutter inside it triggers an immediate `Jetsam` OOM crash. |
| **OS Energy Throttling** | iOS DAS (Duet Activity Scheduler) and Android App Standby Buckets penalize heavy background CPU/memory usage by aggressively throttling future background budgets. |
| **Cross-Process Lock Corruption** | Sharing non-atomic databases (Hive or App Group SQLite WAL `-shm` memory maps) across extensions and the UI process causes database corruption or iOS `0xdead10cc` watchdog terminations. |

### 2.3 Target Use Cases (Where Embedding Data in Push Payloads Fails)
APNs and FCM allow up to **4 KB** directly inside a push payload, so simple one-line alerts do not require HTTP prefetching. `native_prefetch` specifically targets scenarios where push payloads cannot carry the data:

1. **Zero-PII Push Channels & Regulated Workloads:** Messaging, fintech, and healthcare apps cannot transmit PII, balances, or clinical records through Apple/Google push intermediaries. The backend sends an opaque trigger (`{"id": "tx_9182"}`), and `native_prefetch` fetches the sensitive payload directly over TLS from the app's own API (optionally encrypting cached bodies at rest via AES-256-GCM envelope encryption).
2. **Payloads Exceeding the 4 KB Push Ceiling:** Pre-hydrating multi-message chat threads, multi-leg travel itineraries, rich order breakdowns, or multi-endpoint landing screens before the user taps.
3. **Zero-Push Periodic Offline Warming:** Refreshing morning feeds, boarding passes, or field-service job queues overnight via `WorkManager` and `BGAppRefreshTask` before the user loses connectivity.

### 2.4 Non-Goals
* Not a general-purpose background Dart isolate runner (no image transcoding or arbitrary Dart execution).
* Not an outbound offline mutation/sync queue (use `background_downloader` or an offline-first sync engine for writes).
* Not a replacement for WebSockets, gRPC streaming, or Server-Sent Events.

---

## 3. Ecosystem Gap Analysis

| Existing Tool | Native Zero-Engine? | Push / OS Wake-up? | HTTP Cache (TTL / ETag / Eviction)? | `dio` / `http` / `rhttp` Adapters? | iOS NSE (Force-Quit) Support? |
| :--- | :---: | :---: | :---: | :---: | :---: |
| `workmanager` / `background_fetch` | No (Boots Dart) | Yes | No | No | No |
| `firebase_messaging` (`onBackgroundMessage`) | No (Boots Dart) | Yes | No | No | No |
| `dio_cache_interceptor` | No | No | Yes | `dio` only | No |
| `background_downloader` | Yes | Partial (active transfers) | No | No | No |
| `native_workmanager` | Yes | Yes | No | No | No |
| **`native_prefetch`** | **Yes** | **Yes** | **Yes** | **Yes** | **Yes** |

---

## 4. Package, Monorepo & Native Distribution Structure

```text
native_prefetch/
├── packages/
│   ├── native_prefetch/                 # Core Flutter plugin (Dart API + Pigeon + Swift/Kotlin bridges + .npf codec)
│   │   ├── bin/
│   │   │   └── doctor.dart              # CLI setup validator (SPM/CocoaPods, entitlements, Info.plist, Manifest)
│   │   ├── lib/
│   │   │   ├── native_prefetch.dart     # Public entry point
│   │   │   └── src/
│   │   │       ├── cache/               # .npf codec, AES-GCM envelope decryptor, dart:io reader, canonicalizer (URL + JCS)
│   │   │       ├── manifest/            # PrefetchEndpoint (GET/HEAD/POST), schedules, runtime headers, push models
│   │   │       ├── auth/                # Managed OAuth2 vault client + static header sync + generation coordinator
│   │   │       ├── policy/              # PrefetchPolicy, diagnostics, backoff state
│   │   │       ├── ui/                  # NativePrefetchInspectorSheet debug widget
│   │   │       └── platform/            # Pigeon-generated typed platform channel
│   │   ├── ios/                         # FlutterPlugin bridge (links NativePrefetchCore)
│   │   └── android/
│   │       └── src/main/kotlin/         # Pure Kotlin core + Tink vault + WorkManager Worker + FCM Receiver + Plugin
│   │
│   ├── native_prefetch_dio/             # Depends ONLY on native_prefetch + dio
│   ├── native_prefetch_http/            # Depends ONLY on native_prefetch + http
│   └── native_prefetch_rhttp/           # Depends ONLY on native_prefetch + rhttp
│
├── native/
│   └── NativePrefetchCore/              # Standalone pure Swift package (Package.swift + NativePrefetchCore.podspec)
│                                        # Zero Flutter.framework dependency; publishable as standalone SwiftPM repo
└── spec/
    └── canonicalization_vectors.json    # Shared URL + RFC 8785 JCS + Vary golden vectors (Dart, Swift, Kotlin)
```

### Key Packaging Architecture: Standalone SwiftPM & CocoaPods `NativePrefetchCore`
Flutter's Swift Package Manager integration links plugin packages exclusively to the `Runner` target via `FlutterGeneratedPluginSwiftPackage`; an Xcode `NotificationServiceExtension` (NSE) is a separate target that cannot reliably link sub-packages nested inside `.pub-cache`.

To support **both SwiftPM (default) and CocoaPods** cleanly without pulling `Flutter.framework` into the NSE target:
* `NativePrefetchCore` is structured as an independent root-level SwiftPM package (mirrored to a version-tagged companion SwiftPM repository `native_prefetch_core_swift` and shipped with a matching `NativePrefetchCore.podspec` for CocoaPods projects).
* The `native_prefetch` Flutter plugin depends on `NativePrefetchCore` for the main app target, while Xcode NSE targets add the exact same version-pinned `NativePrefetchCore` SwiftPM product (or CocoaPods pod) directly.
* `NativePrefetchCore` has **zero dependency on `Flutter.framework`**, keeping NSE peak RSS around **4–7 MB** (well below Apple's 24 MB ceiling).

---

## 5. System Architecture

```text
================================================================================
              PHASE A: TWO-PHASE FOREGROUND STARTUP & CONFIGURATION
================================================================================
  Flutter App (Dart)
    ├── 1. Fast Attach (Critical Path, ~1-3ms):
    │     await NativePrefetch.attach(iosAppGroupId: '...')
    │     └── Single lightweight Pigeon IPC returning:
    │         { cacheDirPath, configDirPath, unwrappedDekBytes? }
    │     └── Immediately unblocks <2ms dart:io cache reads before first API call
    │
    ├── 2. Deferred Configuration (Post-Frame / Non-Blocking):
    │     NativePrefetch.configure(endpoints, config)
    │     └── Computes SHA-256 of serialized manifest; skips disk/OS IPC if unchanged
    │     └── Atomically writes `manifest.json` in persistent config dir
    │         (wrapped in iOS beginBackgroundTask guard)
    │     └── Registers/updates OS Periodic Schedules (WorkManager / BGAppRefreshTask)
    │
    └── 3. Runtime Context & Auth Sync:
          ├── NativePrefetch.setDefaultHeaders({'Accept-Language': 'en-US', ...})
          │     └── Atomically writes `runtime_headers.json` for varyHeader parity
          └── Dual-Mode Auth:
                • Mode 1: Static scoped headers OR native `NativeAuthProvider` hook
                • Mode 2: Managed Native OAuth2 Vault (ALL 401 refreshes routed
                          through single native `AuthRefreshCoordinator`)

================================================================================
              PHASE B: HEADLESS PREFETCH (App Terminated / Killed)
================================================================================
  Trigger Event:
    • [iOS Force-Quit/Killed] Visible Push -> UNNotificationServiceExtension
    • [iOS Background]        Silent Push (APNs) or BGAppRefreshTask
    • [Android Killed]        FCM Push -> NativePrefetchFcmReceiver (<15ms, NO network I/O)
                                          -> Expedited WorkManager OneTimeWorkRequest
    • [Android Background]    Periodic WorkManager CoroutineWorker
                │
                ▼
  NativePrefetchEngine (Pure Swift / Pure Kotlin — 0 MB Flutter Engine)
    1. Load `manifest.json` & `runtime_headers.json` from persistent config dir
    2. Handle push `invalidate` list via O(k) zero-open tag directory (`tags/<endpointId>/`)
    3. Check per-host circuit-breaker backoff (`429`/`503` Retry-After) & optional jitter
    4. Validate & expand URL + optional JSON POST body template (SSRF allowlist)
    5. Compute Canonical Cache Key (URL + RFC 8785 JCS + runtime varyHeaders + userScope)
    6. Check existing `entries/<key>.npf` header for freshness cooldown & ETag/Last-Modified
    7. Resolve auth headers via `NativeAuthProvider` or Vault (+ optional `NativeRequestSigner`)
    8. Execute Native HTTP Request (URLSession / HttpURLConnection with explicit Gzip handling)
       ├── 200 OK           -> Strip Set-Cookie & hop-by-hop headers
       │                       -> Optional AES-256-GCM encryption (header bound as AAD)
       │                       -> Write tag `tags/<endpointId>/<key>`
       │                       -> Atomic rename `entries/<key>.npf.tmp` -> `entries/<key>.npf`
       ├── 304 Not Modified -> Merge RFC 9110 headers; if encrypted, re-encrypt body with fresh
       │                       nonce + new AAD; if original unlinked (consumeOnce race), retry GET
       ├── 401 Unauthorized -> If Mode 2 & permitted (non-NSE default), single-flight native
       │                       refresh + bump `tokenGeneration` + retry once
       ├── 429 / 503        -> Persist host `backoffUntilMs` from `Retry-After` header
       └── 4xx / 5xx / Err  -> Write PII-redacted diagnostic log; preserve stale `.npf`
    9. Run TTL purge + bounded FIFO eviction + orphan `.tmp`/tag cleanup if > maxCacheSizeMb

================================================================================
                  PHASE C: INSTANT READ (User Opens App)
================================================================================
  Existing App Repository / Bloc / Riverpod / Retrofit
        │  calls dio / http / rhttp
        ▼
  Client Adapter (native_prefetch_dio | _http | _rhttp)
    1. Intercepts GET / HEAD / allowlisted POST request
    2. Resolves PrefetchPolicy (global default or per-request override)
    3. Computes identical Canonical Cache Key in Dart (URL + RFC 8785 JCS + varyHeaders)
    4. Single O(1) read of `entries/<cache_key>.npf` via `dart:io` (strictly read-only)
       ├── Fresh HIT  -> Verify magic/flags; if encrypted, AES-256-GCM decrypt + verify AAD
       │                 (Bodies >50 KB decrypted & JSON-decoded on Isolate.run)
       │                 Short-circuits client, returns native Response immediately
       │                 Injects: `x-native-prefetch`, `x-native-prefetch-source`, `x-native-prefetch-age`
       ├── Stale/MISS -> Forwards to real network client
       │                 (Optional `writeThroughOnNetwork` delegates guarded atomic write)
       └── consumeOnce-> Unlinks `entries/<cache_key>.npf` & tag immediately upon read
```

---

## 6. Shared Storage, Atomic `.npf` Dropbox & Envelope Encryption

### 6.1 Architectural Decision Record: Atomic `.npf` Files vs. Shared SQLite WAL
Sharing a SQLite WAL database across an iOS main application and an `AppExtension` inside an App Group container creates two severe production failure modes:
1. **`0xdead10cc` Watchdog Terminations:** SQLite WAL relies on memory-mapped (`mmap`) `-shm` index files. Because Flutter lifecycle notifications propagate asynchronously from UIKit to Dart, iOS RunningBoard can suspend the app while Dart still holds a shared `-shm` lock, triggering instant `0xdead10cc` termination.
2. **Linker & Version Collisions:** Android API 24+ restricts `dlopen` of private system `libsqlite3.so`, forcing Dart SQLite plugins to bundle `sqlite3_flutter_libs`. This collides with apps bundling `sqlcipher_flutter_libs` and risks mismatched SQLite versions operating concurrently on the same WAL `-shm` file.

**Solution:** Use an **immutable per-key binary file dropbox** written via POSIX atomic temp-file-and-rename and read directly in Dart via `dart:io`. Foreground cache reads are strictly read-only, lock-free, and require zero C FFI dependencies.

> **Suspension Safety Nuance (`writeThroughOnNetwork` & `manifest.json`):** While `.npf` structurally eliminates shared SQLite WAL `-shm` crashes, any *foreground write* into an iOS App Group container (`manifest.json`, `runtime_headers.json`, or optional `writeThroughOnNetwork: true`) must still avoid leaving an open file descriptor when iOS suspends the app. Foreground writes on iOS are therefore routed through a lightweight native helper wrapped in `UIApplication.shared.beginBackgroundTask(expirationHandler:)` to guarantee every write finishes and closes its file descriptor cleanly before suspension.

### 6.2 Split Storage Locations & OS Retention Guarantees
Configuration files and purgeable cache files **must never share a purgeable OS cache directory**:

| Artifact Category | iOS App Group Path | Android Path | OS Purge Behavior | File Protection |
| :--- | :--- | :--- | :--- | :--- |
| **Persistent Config** (`manifest.json`, `runtime_headers.json`, `backoff.json`, Tink keyset) | `<AppGroup>/Library/Application Support/native_prefetch/` | `<noBackupFilesDir>/native_prefetch/config/` | **Never purged by OS** (excluded from iCloud/Android Auto Backup) | iOS: `completeUntilFirstUserAuthentication` (`isExcludedFromBackup = true`)<br>Android: FBE + Tink/Keystore |
| **Purgeable Cache & Logs** (`entries/`, `tags/`, `logs/`) | `<AppGroup>/Library/Caches/native_prefetch/` | `<cacheDir>/native_prefetch/` | Safely reclaimable by OS under low disk space without losing endpoint config | iOS: `completeUntilFirstUserAuthentication` (`isExcludedFromBackup = true`)<br>Android: FBE + optional AES-256-GCM envelope |

### 6.3 Directory Structure

```text
<config_root>/
├── manifest.json                   # Global config + List<PrefetchEndpoint> + manifestSha256
├── runtime_headers.json            # Synced dynamic header values for varyHeaders parity
└── backoff.json                    # Per-host Retry-After circuit-breaker timestamps

<cache_root>/
├── entries/
│   └── <sha256_cache_key>.npf      # Self-contained binary cache entry (O(1) Dart read)
├── tags/
│   └── <endpoint_id>/
│       └── <sha256_cache_key>      # Zero-byte tag marker (O(k) zero-open invalidation)
└── logs/
    └── <timestamp_ms>_<uuid>.json  # PII-redacted write-once diagnostic logs (max 200)
```

### 6.4 Binary `.npf` Entry Format (`NPF1`)

```text
Offset       Size            Field
0            4 bytes         Magic bytes: "NPF1" (0x4E 0x50 0x46 0x31)
4            2 bytes         Flags bitmask (uint16 big-endian):
                               0x0001: BODY_ENCRYPTED_AES_256_GCM
                               0xFFFE: Reserved (must be 0)
6            2 bytes         Reserved padding (0x0000)
8            4 bytes         `metadata_len` (uint32 big-endian; hard cap 65,536 bytes)
12           metadata_len    UTF-8 JSON metadata header
12+len       remaining       Payload bytes:
                               • Unencrypted (flag 0x0001 == 0): Raw uncompressed HTTP body bytes
                               • Encrypted   (flag 0x0001 == 1): [12B CSPRNG Nonce][Ciphertext][16B GCM Tag]
```

**Metadata JSON Schema:**
```json
{
  "v": 1,
  "endpointId": "chat_thread",
  "userScope": "a94a8fe5...",
  "method": "GET",
  "normalizedUrl": "https://api.example.com/v1/threads/42/messages",
  "statusCode": 200,
  "headers": {
    "content-type": ["application/json; charset=utf-8"]
  },
  "etag": "\"w/abc123\"",
  "lastModified": "Mon, 21 Dec 2026 07:30:00 GMT",
  "fetchedAtMs": 1797838200000,
  "expiresAtMs": 1797840000000,
  "source": "ios_nse"
}
```

### 6.5 Envelope Encryption Specification (`encryptBodiesAtRest`)
When `encryptBodiesAtRest: true` is enabled in `NativePrefetchConfig`:
1. **DEK Provisioning:** A random 256-bit Data Encryption Key (DEK) is generated once using CSPRNG and stored wrapped inside Shared Keychain on iOS (`kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`) and Google Tink / Android Keystore on Android.
2. **Authenticated Encryption with Associated Data (AEAD):** Every `.npf` body is encrypted with **AES-256-GCM** using a fresh 12-byte CSPRNG nonce per write. The entire header prefix `bytes[0 ..< 12 + metadata_len]` is passed as **AAD**, cryptographically binding magic bytes, encryption flags, `userScope`, `endpointId`, `normalizedUrl`, `headers`, and `expiresAtMs` to the ciphertext (preventing metadata tampering, cross-user body swaps, or encryption-downgrade attacks).
3. **Foreground Decryption:** `NativePrefetch.attach()` unwraps the 32-byte DEK once over Pigeon into Dart RAM (`Uint8List`, zero-filled on `clearAll()` / logout and automatically re-fetched after Dart hot restart). Payloads `>50 KB` are decrypted and JSON-decoded off the UI isolate via `Isolate.run(...)`.
4. **Lock-Screen Security Boundary:** Because background prefetches execute while the device screen is locked, DEK availability requires `AfterFirstUnlock` protection on iOS (decrypted only after first boot unlock). Applications whose threat model forbids any key availability while locked (`WhenUnlocked`) should disable background prefetching for those specific endpoints.

### 6.6 Atomicity, O(k) Tag Invalidation, `304` Handling, and Bounded FIFO Eviction
* **Crash-Safe Atomic Write + Tagging:**
  1. Create zero-byte tag marker `tags/<endpointId>/<key>` (creating `tags/<endpointId>/` if needed).
  2. Write complete `.npf` bytes to `entries/<key>.npf.tmp.<pid>.<tid>`, flush/fsync, and atomically `rename()` to `entries/<key>.npf`.
  3. Because the tag is written *before* the rename, any visible `.npf` file is guaranteed to have a tag; any orphan tag left by a mid-write crash is harmlessly removed on invalidation or cleanup.
* **O(1) Foreground Read & O(k) Endpoint Invalidation:**
  * Foreground Dart reads open `entries/<sha256>.npf` directly in a single `open()` syscall—no endpoint regex matching or directory scans.
  * `invalidateEndpoint(endpointId)` (whether called from Dart or inside a 24 MB iOS NSE via push `"invalidate"`) lists only `tags/<endpointId>/` (zero `.npf` file opens, zero JSON parsing) and unlinks each corresponding `entries/<key>.npf` and tag file.
* **`304 Not Modified` (RFC 9110 Compliance & `consumeOnce` Race Safety):**
  * Merge updated headers returned on `304` (`etag`, `cache-control`, `expires`, `date`, `last-modified`) into the stored metadata per RFC 9110 §15.4.5 and recompute `fetchedAtMs` / `expiresAtMs`.
  * If unencrypted: stream existing body bytes from `entries/<key>.npf` into a new `.npf.tmp` and atomically rename.
  * If `encryptBodiesAtRest` is active: because the metadata header is bound as AAD, decrypt the existing body with the old AAD + old nonce and re-encrypt it with a **fresh 12-byte nonce** and the new header AAD before atomic rename (never reusing a GCM nonce).
  * **Unlink Race Fallback:** If foreground `consumeOnce` or eviction deleted `entries/<key>.npf` while the conditional `304` request was in flight (`ENOENT`), native gracefully retries a single unconditional request (if within execution deadline) or aborts cleanly and logs `miss_304_unlinked`.
* **`consumeOnce`:** Dart reads `entries/<key>.npf` into memory and immediately invokes `File.delete()` on both `entries/<key>.npf` and `tags/<endpointId>/<key>` (ignoring `PathNotFoundException`).
* **TTL Expiry + Bounded FIFO Eviction:**
  * Because foreground reads are strictly read-only (never updating `mtime` or issuing write syscalls on read, and mobile filesystems mount `noatime`/`relatime`), capacity eviction is explicitly **Bounded FIFO** (oldest write `mtime` ascending), *not* LRU.
  * After every `200 OK` write, native deletes orphaned `.tmp` files older than 60s, removes entries where `expiresAtMs < now`, and if total `entries/` size still exceeds `maxCacheSizeMb`, deletes entries in ascending `mtime` order until usage drops below **85%** of budget (also unlinking corresponding tag markers).

---

## 7. Cache Key Canonicalization Specification (URL & RFC 8785 JCS)

All three runtimes (Dart, Swift, Kotlin) implement an identical, deterministic canonicalization pipeline verified in CI against `spec/canonicalization_vectors.json`.

### Algorithm
Given `(method, url, body, contentType, varyHeaders, userScope)`:

1. **Method:** Uppercase ASCII (`GET`, `HEAD`, `POST`).
2. **Scheme & Host:** Lowercase ASCII (`HTTPS://Api.Example.COM` → `https://api.example.com`).
3. **Default Ports:** Strip `:443` for `https` and `:80` for `http`; preserve non-default ports.
4. **Path:** Preserve exact case; normalize empty path to `/`; collapse duplicate slashes (`//` → `/`); resolve `.` and `..` per RFC 3986 §5.2.4; strip trailing slash unless path is `/`.
5. **Query Parameters (Explicit UTF-8 Byte-Order Sort):**
   * Parse `key=value` pairs; percent-decode UTF-8; re-encode strictly per RFC 3986 unreserved set (`A-Z a-z 0-9 - . _ ~`, uppercase hex escapes `%2F`).
   * Sort pairs lexicographically by comparing raw **unsigned UTF-8 byte sequences** `(utf8(encodedKey), utf8(encodedValue))`—never locale collation or UTF-16 `String.compareTo`. Omit `?` if empty.
6. **Fragment:** Strip `#...`.
7. **Canonical Body Hash (`BODY_SHA256`):**
   * For `GET` / `HEAD` or empty body: empty string `""`.
   * For `POST` with JSON content type (`application/json` or `+json` suffix): canonicalize using **strict RFC 8785 (JSON Canonicalization Scheme — JCS)** before computing `hex(SHA256(jcsUtf8Bytes))`:
     * Constrain to I-JSON (RFC 7493).
     * Sort object property keys recursively by **UTF-16 code units** (unsigned 16-bit comparison per RFC 8785 §3.2.3).
     * Serialize numbers using ECMAScript / IEEE 754 shortest round-trip formatting (`1.0` → `1`, `-0.0` → `0`, exact scientific-notation thresholds per RFC 8785 §3.2.2.3).
     * Do **not** escape `/` (`/` stays `/`, never `\/`); emit raw UTF-8 for printable non-ASCII characters.
     * **Swift Implementation Requirement:** Use a dedicated pure-Swift JSON AST / JCS serializer (or check `CFGetTypeID(value) == CFBooleanGetTypeID()` explicitly) rather than default `JSONSerialization` to avoid Objective-C `NSNumber` boolean/int/float ambiguities and `\/` escaping.
   * For non-JSON raw body bytes: `hex(SHA256(rawBytes))`.
8. **Vary Headers:**
   * Sort configured `varyHeaders` alphabetically by lowercased ASCII header name.
   * Resolve values from outgoing request headers (foreground) or `runtime_headers.json` / endpoint static headers (background).
   * Trim leading/trailing whitespace and collapse internal whitespace; if absent, use `""` (emitting a debug-mode `warn_missing_vary_header` diagnostic).
   * Format as `lowercaseName=trimmedValue` joined by `;`.
9. **User Scope:** `hex(SHA256(utf8(userId)))` or `"anonymous"`.
10. **Final Cache Key:**

```text
canonical_string = "$METHOD|$NORMALIZED_URL|$BODY_SHA256|$VARY_STRING|$USER_SCOPE"
cache_key        = hex(SHA256(utf8(canonical_string)))
```

---

## 8. Trigger Subsystem & Platform Integration Contracts

### 8.1 Standardized Push Payload Contract
Backend pushes embed a compact `native_prefetch` object (or JSON-encoded string under the `native_prefetch` key inside FCM `data`):

```json
{
  "aps": {
    "alert": { "title": "New Secure Message", "body": "Tap to view" },
    "mutable-content": 1
  },
  "native_prefetch": {
    "endpoints": [
      { "id": "chat_thread", "params": { "threadId": "42" } },
      { "id": "graphql_inbox", "params": { "cursor": "0" } }
    ],
    "invalidate": ["inbox_summary"],
    "max_wait_ms": 2000,
    "jitter_ms": 0
  }
}
```

### 8.2 iOS Integration (`UNNotificationServiceExtension`, Silent Push & `BGAppRefreshTask`)

#### Composable Extension API (Vendor Push SDK Compatible)
Because apps using OneSignal, Braze, or FCM rich-push extensions often subclass a vendor `UNNotificationServiceExtension`, `NativePrefetchCore` ships **both** a 3-line standalone base class and a static composable handler:

```swift
import NativePrefetchCore
import UserNotifications

// Option A: Standalone NSE (3 lines)
class NotificationService: PrefetchNotificationServiceExtension {
    override var appGroupId: String { "group.com.example.myapp" }
}

// Option B: Composable inside an existing OneSignal / Braze / custom NSE
class ExistingVendorNotificationService: UNNotificationServiceExtension {
    override func didReceive(
        _ request: UNNotificationRequest,
        withContentHandler contentHandler: @escaping (UNNotificationContent) -> Void
    ) {
        NativePrefetchExtension.prefetchIfNeeded(
            userInfo: request.content.userInfo,
            appGroupId: "group.com.example.myapp"
        ) {
            super.didReceive(request, withContentHandler: contentHandler)
        }
    }

    override func serviceExtensionTimeWillExpire() {
        NativePrefetchExtension.cancelActive()
        super.serviceExtensionTimeWillExpire()
    }
}
```

* **NSE Banner Latency Budget:** Because iOS holds the visible notification banner until `contentHandler` executes, `max_wait_ms` defaults to **`2000ms`** (hard cap `5000ms` for push payloads; hard safety cancellation at `25s` prior to Apple's ~30s limit). `serviceExtensionTimeWillExpire()` immediately cancels in-flight `URLSession` tasks and flushes diagnostics.
* **Silent Push (`content-available: 1`):** Single hook in `AppDelegate.application(_:didReceiveRemoteNotification:fetchCompletionHandler:)`.
* **`BGAppRefreshTask`:** Registered via `BGTaskSchedulerPermittedIdentifiers`, rescheduled on `sceneDidEnterBackground`, with immediate cancellation in `task.expirationHandler`.

### 8.3 Android Integration (Safe Coexistence with `firebase_messaging` & Zero-ANR Execution)

#### Critical FlutterFire Internals
In `firebase_messaging`, `FlutterFirebaseMessagingService.onMessageReceived` is an empty no-op stub. `FlutterFirebaseMessagingReceiver` (registered on `com.google.android.c2dm.intent.RECEIVE`) owns **three** distinct responsibilities:
1. Delivering foreground pushes to `FirebaseMessaging.onMessage` (`FlutterFirebaseRemoteMessageLiveData`).
2. Persisting notification payloads in `FlutterFirebaseMessagingStore` for `getInitialMessage()` and `onMessageOpenedApp`.
3. Enqueueing `FlutterFirebaseMessagingBackgroundService` in background (which boots a headless `FlutterEngine` whenever a callback handle exists—including stale handles left in `io.flutter.firebase.messaging.callback` `SharedPreferences` even after `onBackgroundMessage` is removed).

Simply deleting `FlutterFirebaseMessagingReceiver` with `tools:node="remove"` without replacing responsibilities (1) and (2) breaks foreground `onMessage` and notification-tap handling. `native_prefetch` therefore supports **three verified integration modes**:

#### Mode A: Pure Zero-Engine Replacement with Full Foreground Parity (Recommended when not using Dart `onBackgroundMessage`)
1. Replace `FlutterFirebaseMessagingReceiver` in `AndroidManifest.xml` with `NativePrefetchFcmReceiver` (with `forwardForegroundToFlutterFire = true` metadata):
   ```xml
   <receiver
       android:name="io.flutter.plugins.firebase.messaging.FlutterFirebaseMessagingReceiver"
       tools:node="remove" />

   <receiver
       android:name="dev.nativeprefetch.NativePrefetchFcmReceiver"
       android:exported="true"
       android:permission="com.google.android.c2dm.permission.SEND">
       <intent-filter>
           <action android:name="com.google.android.c2dm.intent.RECEIVE" />
       </intent-filter>
       <meta-data
           android:name="native_prefetch.forward_foreground_to_flutterfire"
           android:value="true" />
   </receiver>
   ```
2. Behavior:
   * When the app is **foregrounded**, `NativePrefetchFcmReceiver` forwards the `RemoteMessage` directly to `FlutterFirebaseRemoteMessageLiveData` (preserving `onMessage`) and stores tap-open metadata.
   * When the app is **backgrounded/killed**, it persists tap-open metadata for `getInitialMessage()` / `onMessageOpenedApp`, **never** starts `FlutterFirebaseMessagingBackgroundService`, and dispatches pure-native prefetch.
   * On app initialization, `NativePrefetch` optionally clears any orphaned `io.flutter.firebase.messaging.callback` handle so legacy installs never spin up a headless engine.

#### Mode B: Parallel Broadcast Hook (Keeping Dart `onBackgroundMessage` Intact)
Register `NativePrefetchFcmReceiver` with `forward_foreground_to_flutterfire = false` alongside `FlutterFirebaseMessagingReceiver`. Android delivers `com.google.android.c2dm.intent.RECEIVE` to both receivers independently without competing for `MESSAGING_EVENT`.

#### Mode C: Standalone Native FCM (Apps Not Using `firebase_messaging`)
Use `NativePrefetchFcmReceiver` directly (or invoke `NativePrefetchEngine.enqueuePushWork(context, dataMap)` from a custom `FirebaseMessagingService.onMessageReceived`).

#### Mandatory Android Broadcast Security, Dismissal Filtering & Zero-ANR Rule
1. **Spoofing Protection:** `NativePrefetchFcmReceiver` MUST declare `android:permission="com.google.android.c2dm.permission.SEND"` so arbitrary local apps cannot forge prefetch broadcasts.
2. **Firebase Dismissal Filtering:** `onReceive()` MUST inspect `intent.hasExtra("wrapped_intent")` first and immediately return if present. Firebase dispatches `NOTIFICATION_DISMISS` analytics broadcasts via `com.google.android.c2dm.intent.RECEIVE` inside `wrapped_intent`; ignoring them prevents phantom prefetches when a user swipes away a notification.
3. **Zero Network I/O in `BroadcastReceiver` / `goAsync()`:** `NativePrefetchFcmReceiver.onReceive()` MUST **never** execute blocking network I/O or DNS resolution inside `goAsync()` (foreground-priority broadcasts carry a strict 10-second ANR timeout, and `HttpURLConnection` timeouts cannot abort a stalled native `getaddrinfo` DNS call). Instead, `onReceive()` completes in **`<15ms`** by validating the presence of a `native_prefetch` payload and enqueueing a `WorkManager` `OneTimeWorkRequest`:
   ```kotlin
   OneTimeWorkRequestBuilder<NativePrefetchPushWorker>()
       .setExpedited(OutOfQuotaPolicy.RUN_AS_NON_EXPEDITED_WORK_REQUEST)
       .setInputData(workDataOf("payload" to rawPayloadJson))
       .build()
   ```
4. **Periodic Background Scheduling (`WorkManager`):** Uses `PeriodicWorkRequest` (`ExistingPeriodicWorkPolicy.UPDATE`, minimum OS interval 15m) backed by a pure Kotlin `CoroutineWorker` (`NativePrefetchPeriodicWorker`) with `NetworkType.CONNECTED` (or `UNMETERED`), `requiresBatteryNotLow = true`, and bounded concurrency via `Semaphore(permits = 3)`.

---

## 9. Native HTTP Execution Engine & Operational Safeguards

### 9.1 Zero-Dependency Native Networking & Explicit Gzip Handling
* **iOS:** Built-in `URLSession` (`ephemeral` configuration, `urlCache = nil`, HTTP/2 & HTTP/3 QUIC supported natively).
* **Android:** Built-in `HttpURLConnection` / `HttpsURLConnection` on `Dispatchers.IO` (0 KB added binary footprint, zero OkHttp transitive dependency conflicts).
  * **Gzip Safety:** Android's `HttpURLConnection` disables transparent gzip decompression if the caller manually specifies `Accept-Encoding: gzip`. `NativePrefetchEngine` omits manually setting `Accept-Encoding` (or inspects `connection.contentEncoding` explicitly: if `"gzip"`, wraps `inputStream` in `GZIPInputStream`, strips `content-encoding`, and drops compressed `content-length` before persisting `.npf`).
  * **Hard Coroutine Timeout + Forced Socket Abort:** Every fetch runs inside `withTimeoutOrNull(timeoutMs)` with a `finally` block calling `connection.disconnect()` so stalled sockets cannot leak worker threads.

### 9.2 Mandatory Response Header Sanitization
Before persisting metadata into `.npf`, native networking strips headers that would corrupt foreground HTTP clients or violate HTTP caching semantics:
* **Session / Cookie Denylist:** `set-cookie`, `set-cookie2` (prevents replaying hours-old cookies into foreground `CookieManager` interceptors and overwriting active user sessions).
* **Hop-by-Hop & Transport Headers:** `connection`, `keep-alive`, `proxy-authenticate`, `proxy-authorization`, `te`, `trailer`, `transfer-encoding`, `upgrade`, and (after decompression) `content-encoding` and stale compressed `content-length`.

### 9.3 Thundering Herd Protection, Jitter & Circuit-Breaker Backoff
1. **Randomized Jitter (`jitter_ms`):** For non-urgent pushes (silent push, Android background pushes) and periodic tasks, endpoints and push payloads support `jitter_ms` (default `0` for interactive NSE pushes, recommended `2000–30000ms` for fan-out triggers) to spread API load smoothly across devices.
2. **Host Circuit Breaker (`429` / `503` `Retry-After`):** When an origin responds with `429 Too Many Requests` or `503 Service Unavailable`, native parses `Retry-After` (seconds or HTTP-date, capped at 1 hour, defaulting to 60s if omitted) and persists `backoffUntilMs` per host in `backoff.json`. Subsequent triggers skip that host cleanly and log `skip_host_backoff` until the cooldown expires.
3. **Broadcast Push Operational Rule:** `native_prefetch` must **not** be attached to mass-broadcast marketing notifications targeting hundreds of thousands of devices simultaneously unless backend capacity is provisioned for 100% simultaneous delivery fan-out (with `jitter_ms` enabled).

### 9.4 Native Request Signer & Auth Provider Hooks (`HMAC` / `App Check` / `DPoP`)
Apps using dynamic request signing, attestation tokens, or native third-party auth SDKs can register pure-native hooks at app and NSE startup:

```swift
// iOS (NativePrefetchCore)
public protocol NativeAuthProvider {
    func authHeaders(for endpointId: String, completion: @escaping ([String: String]?) -> Void)
}

public protocol NativeRequestSigner {
    func sign(request: URLRequest, completion: @escaping (URLRequest) -> Void)
}
```
```kotlin
// Android
interface NativeAuthProvider {
    suspend fun authHeaders(endpointId: String): Map<String, String>?
}

interface NativeRequestSigner {
    suspend fun sign(headers: MutableMap<String, String>, method: String, url: String, body: ByteArray?)
}
```

### 9.5 Request Lifecycle & Safety Guards
1. **Freshness Cooldown (`minRefreshGapSeconds`):** Skip duplicate rapid triggers if `now - existing.fetchedAtMs < minRefreshGapSeconds`.
2. **Conditional Requests:** Attach `If-None-Match` / `If-Modified-Since` from existing `.npf` metadata; handle `304 Not Modified` per Section 6.6.
3. **Response Size Guard:** Stream response bytes with a hard ceiling (`5 MB` default; `2 MB` enforced inside iOS NSE) to guarantee safe RSS headroom below the 24 MB NSE ceiling.
4. **Concurrency Limits:** Max `2` concurrent fetches in iOS NSE; max `3` concurrent fetches in `WorkManager` / `BGAppRefreshTask`.

---

## 10. Security, Authentication & Privacy Architecture

### 10.1 SSRF & Injection Prevention (Allowlisted URL & JSON Body Templates)
Push payloads **never** supply arbitrary URLs—only an allowlisted `endpoint_id` and `params` map:
* Unknown `endpoint_id`s are rejected immediately and logged as `err_unknown_endpoint`.
* Every `{param}` placeholder is validated against a strict `RegExp` (default: `^[a-zA-Z0-9_-]{1,128}$`—blocking `/`, `..`, `@`, `?`, `#`, quotes, and JSON control characters).
* URL path/query parameters are strictly RFC 3986 percent-encoded; `POST` JSON `bodyTemplate` substitutions are injected into a parsed AST/structured dictionary before JCS serialization (never raw string concatenation).

### 10.2 Dual-Mode Authentication & Anti-Split-Brain Token Coordination
Because modern OAuth2/OIDC providers enforce **single-use rotating refresh tokens with reuse detection**, letting foreground Dart and background Native independently refresh the same refresh token will revoke the user's session. `native_prefetch` eliminates this structurally through two explicit authentication modes:

#### Mode 1: Pluggable Native Provider / Scoped Prefetch Headers (Recommended for Firebase Auth, Auth0, Supabase, Cognito)
* Apps retain 100% ownership of their existing auth SDK.
* Background fetches authenticate via either:
  * A registered native `NativeAuthProvider` (e.g., querying Firebase Auth native SDK / Keychain / Keystore directly in Swift/Kotlin), OR
  * Short-lived, read-only scoped prefetch tokens synced via `NativePrefetch.setStaticAuthHeaders(...)`.
* Native never attempts OAuth2 refresh calls in Mode 1.

#### Mode 2: Managed Native OAuth2 Vault with Single-Owner Native Refresh Coordinator
For apps using standard REST OAuth2 endpoints that delegate token refresh to `native_prefetch`:
* **Exclusive Native Refresh Ownership:** **ALL `401` token refreshes—both background native AND foreground Dart—MUST execute through Native's single `AuthRefreshCoordinator`** (`NativePrefetch.refreshAccessToken(expectedGeneration:)`). Foreground Dart auth interceptors must never call `/auth/refresh` directly when `TokenRefreshConfig` is active.
* **Monotonic `tokenGeneration` Double-Checked Locking:** Every write or successful refresh atomically increments `tokenGeneration: int`. Inside `AuthRefreshCoordinator` (Swift `actor` / Kotlin `Mutex`), if a second caller arrives with `expectedGeneration < currentGeneration`, it immediately returns the already-rotated token without issuing a duplicate refresh request.
* **Safe iOS NSE Default (`allowTokenRefreshInExtension: false`):** Inside a short-lived `UNNotificationServiceExtension`, rotating a refresh token concurrently with a suspended main app is inherently cross-process racy. By default, an NSE `401` logs `err_auth_nse_skip` and aborts cleanly. If explicitly opted in (e.g., for non-rotating/scoped prefetch refresh tokens), cross-process access is serialized with a non-blocking `flock` timeout on an App Group lockfile in `Application Support`.

### 10.3 Modern Native Credential Storage (iOS Keychain & Android Tink)
* **iOS:** Shared Keychain Access Group (`kSecAttrAccessGroup`) with `kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`.
* **Android:** Explicitly avoids deprecated `androidx.security:security-crypto` (`EncryptedSharedPreferences`). Uses **Google Tink (`tink-android`)** (`AndroidKeysetManager` backed by Android Keystore AES-256-GCM AEAD) writing encrypted binary credential payloads atomically to `<noBackupFilesDir>/native_prefetch/config/vault.bin`.
  * **OEM Keystore Resilience:** Catches `KeyPermanentlyInvalidatedException`, `AEADBadTagException`, and `GeneralSecurityException` on corrupted OEM Keystores—atomically wiping the corrupted keyset/vault, logging `err_keystore_reset`, and cleanly re-initializing instead of crash-looping.

### 10.4 Multi-Account Isolation & PII-Safe Diagnostics
* **User Scope Isolation:** Every cache key hashes `userScope = hex(SHA-256(userId))`. Calling `NativePrefetch.clearAll()` wipes Keychain/Tink credentials, zeroes the in-memory Dart DEK `Uint8List`, deletes `entries/` and `tags/`, cancels all OS schedules, and clears `logs/` and `backoff.json`.
* **PII-Redacted Logs (`logs/`):** Diagnostic JSON files record **only** `timestampMs`, `endpointId`, redacted URL path template (never raw query parameter values), HTTP status code, latency, byte length, trigger source, and structured error code. Authorization headers, cookies, and response bodies are never written to logs.

---

## 11. Public Dart API, Client Adapters & Developer Tooling

### 11.1 Core Initialization, Runtime Headers & Auth API (`native_prefetch`)

```dart
// Step 1: Fast attach on cold start (~1-3ms single IPC; immediately unblocks <2ms dart:io reads)
await NativePrefetch.attach(
  iosAppGroupId: 'group.com.example.myapp',
  iosKeychainAccessGroup: 'TEAMID.com.example.myapp.shared',
  encryptBodiesAtRest: true,
);

// Step 2: Configure endpoints & OS schedules (non-blocking; skips disk/OS IPC if manifest hash unchanged)
unawaited(
  NativePrefetch.configure(
    config: const NativePrefetchConfig(
      maxCacheSizeMb: 50,
      allowTokenRefreshInExtension: false,
      enableDebugLogs: kDebugMode,
    ),
    endpoints: [
      // Periodic OS-scheduled GET endpoint
      PrefetchEndpoint.scheduled(
        id: 'home_feed',
        url: 'https://api.example.com/v1/feed?limit=20',
        interval: const Duration(hours: 2),
        ttl: const Duration(hours: 6),
        requiresAuth: true,
        varyHeaders: const ['Accept-Language', 'X-Tenant-Id'],
        jitter: const Duration(seconds: 15),
      ),

      // Push-triggered REST GET template
      PrefetchEndpoint.onPush(
        id: 'chat_thread',
        urlTemplate: 'https://api.example.com/v1/threads/{threadId}/messages',
        paramValidators: {'threadId': RegExp(r'^[0-9a-fA-F-]{8,64}$')},
        ttl: const Duration(minutes: 30),
      ),

      // Push-triggered GraphQL POST template (canonicalized via RFC 8785 JCS)
      PrefetchEndpoint.onPushPost(
        id: 'graphql_inbox',
        urlTemplate: 'https://api.example.com/graphql',
        bodyTemplate: {
          'operationName': 'GetThread',
          'variables': {'threadId': '{threadId}'},
          'query': 'query GetThread(\$threadId: ID!) { thread(id: \$threadId) { id messages { body } } }',
        },
        paramValidators: {'threadId': RegExp(r'^[0-9a-fA-F-]{8,64}$')},
        ttl: const Duration(minutes: 15),
      ),
    ],
  ),
);
```

#### Runtime Headers, Auth & Management Helpers
```dart
// Keep background varyHeaders strictly synchronized with foreground HTTP clients:
await NativePrefetch.setDefaultHeaders({
  'Accept-Language': currentLocaleTag,
  'X-Tenant-Id': currentTenantId,
});

await NativePrefetch.setUserScope(user.id);

// Auth Mode 1: Scoped static headers (when using Firebase Auth / Auth0 / native NativeAuthProvider)
await NativePrefetch.setStaticAuthHeaders({'Authorization': 'Bearer $scopedToken'});

// Auth Mode 2: Managed OAuth2 Vault (foreground 401s MUST route through refreshAccessToken)
await NativePrefetch.setManagedAuth(
  AuthCredentials.bearer(
    accessToken: tokens.access,
    refreshConfig: TokenRefreshConfig(
      url: 'https://api.example.com/v1/auth/refresh',
      method: 'POST',
      bodyTemplate: {'refresh_token': '{refreshToken}'},
      refreshToken: tokens.refresh,
      accessTokenJsonPath: 'access_token',
      refreshTokenJsonPath: 'refresh_token',
    ),
  ),
);

// Foreground auth interceptor calls this on 401 in Mode 2 (single-flight across Dart & Native):
final snapshot = await NativePrefetch.getAuthSnapshot(); // {accessToken, tokenGeneration}
final refreshed = await NativePrefetch.refreshAccessToken(
  expectedGeneration: snapshot.tokenGeneration,
);

// Cache management & diagnostics:
await NativePrefetch.invalidateEndpoint('home_feed'); // O(k) via tags/home_feed/
await NativePrefetch.clearAll();                      // Call on logout
final stats = await NativePrefetch.getStats();
final logs  = await NativePrefetch.getRecentLogs();
```

### 11.2 Cache Policies & Diagnostic Headers
* **Policies:** `cacheFirst`, `consumeOnce`, `networkFirst`, `cacheOnly`, `networkOnly`.
* **Injected Response Headers on Hit:**
  * `x-native-prefetch: hit` (or `fallback-hit`)
  * `x-native-prefetch-source: ios_nse | ios_bg_task | ios_silent_push | android_push | android_wm | foreground`
  * `x-native-prefetch-age: <seconds_since_fetch>`

---

### 11.3 Adapter 1: `dio` (`native_prefetch_dio`)

```dart
final dio = Dio(BaseOptions(baseUrl: 'https://api.example.com'));

// Add AFTER static header/locale/auth interceptors so varyHeaders are populated
// on RequestOptions, and BEFORE LogInterceptor / retry interceptors.
dio.interceptors.add(
  NativePrefetchDioInterceptor(
    defaultPolicy: PrefetchPolicy.cacheFirst,
    writeThroughOnNetwork: false,
    varyHeaders: const ['Accept-Language', 'X-Tenant-Id'],
  ),
);
```

* Supports `GET`, `HEAD`, and allowlisted `POST`. Normalizes `options.data` (`Map`, `List`, raw JSON `String`, or DTOs implementing `toJson()`) into RFC 8785 JCS before hashing.
* **Zero UI Jank:** For `ResponseType.json` (and encrypted payloads), entries **`≤50 KB`** decrypt/decode inline; entries **`>50 KB`** decrypt and `jsonDecode` inside `Isolate.run(...)` so cold-start frame rendering stays at 60/120fps.
* On `networkFirst` `DioExceptionType.connectionError` / `connectionTimeout`, resolves seamlessly from stale/fresh `.npf` cache via `handler.resolve(...)`.

---

### 11.4 Adapter 2: `package:http` (`native_prefetch_http`)

```dart
final httpClient = NativePrefetchHttpClient(
  inner: http.Client(),
  defaultPolicy: PrefetchPolicy.cacheFirst,
  varyHeaders: const ['Accept-Language'],
);
```

* Extends `http.BaseClient`, clones request headers into a mutable map before stripping `NativePrefetch.policyHeader` (preventing `UnsupportedError` on `const`/unmodifiable header maps).
* Returns `http.StreamedResponse(Stream.value(decryptedBodyBytes), entry.statusCode, headers: ...)`.

---

### 11.5 Adapter 3: `rhttp` (`native_prefetch_rhttp`)

```dart
final rhttpClient = await RhttpClient.create(
  interceptors: [
    NativePrefetchRhttpInterceptor(
      defaultPolicy: PrefetchPolicy.cacheFirst,
      varyHeaders: const ['Accept-Language'],
    ),
  ],
);
```

* Implements `rhttp`'s `SimpleInterceptor` (`beforeRequest` / `onError`), mapping `.npf` multi-value headers (`Map<String, List<String>>`) directly to `rhttp`'s `HttpHeaders` and dispatching across `request.expectBody` (`HttpExpectBody.text`, `.bytes`, `.stream`) to return `Interceptor.resolve(...)`.

---

### 11.6 Developer Tooling (`doctor` CLI & `NativePrefetchInspectorSheet`)
1. **Setup Verification CLI (`dart run native_prefetch:doctor`):**
   * Verifies matching App Group IDs and Keychain Access Group IDs across Xcode Runner and NSE `.entitlements`.
   * Verifies `BGTaskSchedulerPermittedIdentifiers` in `Info.plist`.
   * Validates SwiftPM (`Package.resolved` / Xcode `XCSwiftPackageProductDependency`) or CocoaPods linking of `NativePrefetchCore` into the NSE target, and asserts `Flutter.framework` is **not** linked or embedded into the NSE target.
   * Audits `AndroidManifest.xml` for `android:permission="com.google.android.c2dm.permission.SEND"`, `FlutterFirebaseMessagingReceiver` conflict configuration (Mode A vs Mode B), and `WorkManager` permissions.
2. **In-App Debug Inspector (`NativePrefetchInspectorSheet`):**
   * Modal bottom sheet widget displaying live cache entries (`endpointId`, age, TTL remaining, byte size, encrypted flag, trigger source), recent PII-redacted native logs, per-host `backoff.json` cooldowns, and one-tap cache invalidation / manual test prefetch triggers.

---

## 12. Platform Realities, Constraints & Edge Cases

| Edge Case / Platform Constraint | Design Mitigation |
| :--- | :--- |
| **iOS Force-Quit App** | `BGAppRefreshTask` and silent pushes do not run when force-quit (Apple policy). Visible push + `UNNotificationServiceExtension` is the sole mechanism that executes when force-quit on iOS. |
| **iOS NSE 24 MB Memory Cap & Banner Delay** | Standalone `NativePrefetchCore` has zero Flutter dependency, enforces a `2 MB` body cap and max `2` concurrent fetches in NSE, and defaults `max_wait_ms` to `2000ms` so notification display is not perceptibly delayed. |
| **iOS Low-Storage Cache Purge** | `manifest.json`, `runtime_headers.json`, and `backoff.json` live in `Library/Application Support` (never purged), while only `entries/` and `logs/` live in `Library/Caches`. |
| **iOS `0xdead10cc` Crashes** | Eliminated SQLite WAL `-shm` mmaps structurally via lock-free `.npf` files; foreground App Group writes (`manifest.json`, optional `writeThrough`) execute under `UIApplication.beginBackgroundTask`. |
| **iOS Pre-First-Unlock Reboot** | Before first unlock after reboot, Keychain and `.npf` storage are unavailable (`AfterFirstUnlock`); NSE skips gracefully and delivers the unmodified notification immediately. |
| **Android Broadcast ANR & DNS Stalls** | `NativePrefetchFcmReceiver` performs **zero** network I/O or `goAsync()` waits; it enqueues an expedited `WorkManager` `OneTimeWorkRequest` in `<15ms`. |
| **Android Doze Mode & FCM Priority** | Normal-priority FCM messages defer during Doze; high-priority FCM messages grant a temporary Doze network window (~10–20s), and should pair with visible notifications to avoid FCM auto-deprioritization. |
| **Android Force-Stop & OEM Battery Savers** | Swiping from Recents preserves FCM delivery on stock Android; **Settings → Force Stop** halts all receivers and `WorkManager` until manual launch. |
| **Android `firebase_messaging` Coexistence** | Mode A replaces `FlutterFirebaseMessagingReceiver` while preserving foreground `onMessage` and tap-open metadata; Mode B runs in parallel; both filter `wrapped_intent` (`NOTIFICATION_DISMISS`) and enforce `c2dm.permission.SEND`. |
| **Android Keystore OEM Corruption** | Uses Google Tink (`tink-android`) instead of deprecated `security-crypto`, with catch-and-reset recovery on `KeyPermanentlyInvalidatedException` / `AEADBadTagException`. |
| **Clock Skew** | All timestamps are UTC epoch milliseconds (`fetchedAtMs`, `expiresAtMs`), optionally honoring server `Cache-Control: max-age`. |

---

## 13. Testing, Conformance & Performance Validation Strategy

1. **Cross-Language Canonicalization Conformance Suite (`spec/canonicalization_vectors.json`):**
   * 80+ golden vectors executed in CI across `dart test`, `swift test`, and `./gradlew test`:
     * URL normalization: dot segments, default ports, duplicate query keys, percent-encoding edge cases, and **UTF-8 byte-order** query sorting (including supplementary Unicode characters).
     * RFC 8785 JCS `POST` JSON bodies: **UTF-16 code-unit** key sorting (`U+1F600` vs `U+FFFD`), `true` vs `1`, `1.0` vs `1`, `-0.0`, scientific notation boundaries (`1e-7`, `1e21`), unescaped `/`, and deeply nested arrays/objects.
     * `Vary` header whitespace normalization and missing-header parity.
2. **Envelope Encryption & `.npf` Wire Compatibility Tests:**
   * Cross-runtime golden `.npf` fixtures encrypted by Swift and Kotlin and decrypted/verified by Dart (and vice versa), including tamper tests proving modification of `expiresAtMs`, `userScope`, or `flags` fails AES-256-GCM AAD verification.
   * `304 Not Modified` re-encryption test verifying fresh nonce generation, RFC 9110 header merging, and `ENOENT` fallback when `consumeOnce` unlinks concurrently.
3. **SSRF, Spoofing & Sanitization Fuzzing:**
   * Reject push payloads containing `../`, `https://evil.com`, `?admin=true`, JSON escape injection, or unknown `endpoint_id`s in Swift and Kotlin.
   * Verify `NativePrefetchFcmReceiver` ignores `wrapped_intent` (`NOTIFICATION_DISMISS`) broadcasts.
   * Verify `Set-Cookie` and hop-by-hop headers are stripped prior to `.npf` persistence.
4. **Concurrency, Atomicity & Auth Race Stress Suite:**
   * 2,000-iteration physical-device stress test running concurrent native atomic `.npf` rewrites, O(k) tag invalidations, Dart `dart:io` reads, `consumeOnce` unlinks, and rapid background/foreground cycling—asserting zero corrupt reads and zero `0xdead10cc` terminations.
   * Concurrent foreground Dart + background Native `401` test proving `AuthRefreshCoordinator` issues **exactly one** `/auth/refresh` request and increments `tokenGeneration` atomically.
   * `HttpURLConnection` gzip test asserting uncompressed bytes stored with `content-encoding` stripped.
5. **Hardware Benchmarks & Xcode Instruments Memory Profiling:**
   * **iOS NSE RSS Assertion:** Xcode Instruments Allocations trace asserting peak RSS **< 8 MB** (3× headroom below Apple's 24 MB Jetsam wall) while prefetching and AES-256-GCM encrypting a 500 KB JSON payload, compared against a control headless Flutter Engine trace.
   * **Cold-Start Tap-to-Content Benchmark:** Reproducible sample app benchmarking push-tap cold-start render latency on physical iOS and Android devices (baseline vs. `native_prefetch`).

---

## 14. Implementation Roadmap (v1.0)

All features—including `dio`, `package:http`, and `rhttp` adapters, `GET`/`HEAD`/`POST` RFC 8785 JCS canonicalization, AES-256-GCM envelope encryption, dual-mode authentication, `304` handling, `doctor` CLI, and `NativePrefetchInspectorSheet`—ship together in `v1.0` across five dependency-ordered engineering phases:

### Phase 1: Core Spec, Canonicalizer, `.npf` Codec & Envelope Crypto
* Author `spec/canonicalization_vectors.json` (URL + RFC 8785 JCS + Vary) and cross-language CI workflow (`dart test`, `swift test`, `./gradlew test`).
* Implement Dart canonicalizer (UTF-8 query sort + RFC 8785 JCS), `NPF1` binary codec, AES-256-GCM AEAD decryptor (`Isolate.run` for `>50 KB`), `tags/` O(k) invalidator, two-phase `attach()` / `configure()` API, and `runtime_headers.json` sync.
* Define Pigeon platform channel schema covering fast `attach()`, guarded manifest/header writes, auth coordinator RPCs, and log/stats queries.

### Phase 2: Android Native Engine (Pure Kotlin + Tink + WorkManager)
* Implement Kotlin URL + RFC 8785 JCS canonicalizer passing 100% of `spec/canonicalization_vectors.json`.
* Build pure Kotlin `NativePrefetchEngine`: `HttpURLConnection` with explicit gzip handling, header sanitization (`Set-Cookie` / hop-by-hop stripping), `304` RFC 9110 merge + re-encryption + `ENOENT` fallback, `429`/`503` `Retry-After` host backoff, jitter, `NativeAuthProvider`, `NativeRequestSigner`, and TTL + bounded FIFO eviction.
* Implement Google Tink (`tink-android`) + Keystore vault with OEM corruption recovery, `AuthRefreshCoordinator` mutex, and DEK wrapping.
* Build `NativePrefetchFcmReceiver` (Modes A, B, C; `c2dm.permission.SEND`; `wrapped_intent` filtering; `<15ms` handoff to expedited `NativePrefetchPushWorker`) and `NativePrefetchPeriodicWorker`.

### Phase 3: iOS Native Engine (`NativePrefetchCore` SwiftPM/CocoaPods + NSE)
* Build standalone `NativePrefetchCore` Swift package (zero `Flutter.framework` dependency) with pure-Swift JCS serializer (no `NSNumber` ambiguity), `URLSession` engine, CryptoKit AES-256-GCM envelope encryption, Shared Keychain vault, `AuthRefreshCoordinator` actor, and split `Application Support` / `Library/Caches` layout.
* Implement `PrefetchNotificationServiceExtension`, composable `NativePrefetchExtension`, silent push handler, `BGAppRefreshTask` integration, and `beginBackgroundTask`-guarded foreground write helpers.
* Profile physical-device NSE memory via Xcode Instruments (`<8 MB` peak RSS assertion).

### Phase 4: HTTP Client Adapters (`dio`, `http`, `rhttp`) & Inspector UI
* Implement `native_prefetch_dio` (with DTO `toJson()` + JCS support and `>50 KB` `Isolate.run` decrypt/decode).
* Implement `native_prefetch_http` (with immutable-safe header cloning).
* Implement `native_prefetch_rhttp` (`SimpleInterceptor`, multi-value `HttpHeaders`, `HttpExpectBody` switching).
* Build `NativePrefetchInspectorSheet` debug UI widget.

### Phase 5: `doctor` CLI, Hardware Stress Suite, Benchmark App & `v1.0` Release
* Build `dart run native_prefetch:doctor` validating SwiftPM/CocoaPods NSE linking, zero `Flutter.framework` in NSE, entitlements, `Info.plist`, and `AndroidManifest.xml` receiver permissions/modes.
* Execute 2,000-iteration concurrent stress tests, cross-runtime `.npf` AEAD tamper tests, and physical-device cold-start latency benchmarks.
* Publish `native_prefetch`, `native_prefetch_dio`, `native_prefetch_http`, `native_prefetch_rhttp`, and standalone `NativePrefetchCore` (`v1.0.0`).

---

## 15. Summary of Core Architectural Principles

1. **Zero Flutter Engine in the background:** Respect OS energy budgets and stay under 8 MB inside Apple's 24 MB NSE ceiling via a standalone `NativePrefetchCore` SwiftPM/CocoaPods library and pure Kotlin workers.
2. **Lock-free atomic `.npf` dropbox with split retention:** Separate unpurgeable config (`Application Support` / `noBackupFilesDir`) from purgeable cache (`Library/Caches` / `cacheDir`), eliminate shared SQLite WAL `-shm` `0xdead10cc` crashes, keep foreground reads strictly read-only (O(1) open, honest FIFO eviction), and enable O(k) zero-open invalidation via tag markers.
3. **Cryptographic integrity & zero-trust push security:** Allowlisted URL/JSON templates block SSRF; optional AES-256-GCM envelope encryption binds headers as AAD; `Set-Cookie` stripping and `c2dm.permission.SEND` harden client and receiver boundaries.
4. **Zero split-brain auth & zero ANR triggers:** Support pluggable native auth providers alongside a single-owner native `AuthRefreshCoordinator` backed by Keychain and Google Tink, while Android push receivers hand off to expedited `WorkManager` in `<15ms` without ever blocking on `goAsync()` network I/O.
5. **Deterministic cross-language parity:** Explicit UTF-8 query sorting, strict RFC 8785 JCS JSON canonicalization, synced `runtime_headers.json`, and 80+ CI conformance vectors guarantee identical cache keys across Dart, Swift, and Kotlin.