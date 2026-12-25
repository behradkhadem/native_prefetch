# `native_prefetch` — Comprehensive Engineering Specification (v1.0)

* **Status:** Normative Implementation Specification (`v1.0`)
* **Source PRD:** [`docs/prd.md`](prd.md)
* **Architecture Decision Records:** [`docs/adr/`](adr/README.md)
* **Progress & Verification Log:** [`docs/harness.md`](harness.md)
* **Target Platforms:** iOS 15.0+, Android API 24+ (Android 7.0+)
* **Target Toolchains:** Flutter 3.24+ (workspace verified on 3.47.5), Dart 3.13+, Swift 5.9+, Kotlin 2.x (JVM 17)
* **Target HTTP Clients:** `dio`, `package:http`, `rhttp`

Keywords `MUST`, `MUST NOT`, `SHOULD`, `SHOULD NOT`, and `MAY` are normative (RFC 2119).

---

## 1. System Scope, Package Topology & Hard Invariants

### 1.1 Monorepo Topology

| Artifact | Path | Responsibilities | Dependency Constraints |
| :--- | :--- | :--- | :--- |
| Core Flutter plugin | `packages/native_prefetch` | Public Dart API, `NPF1` codec, AES-256-GCM decryptor, URL + RFC 8785 JCS canonicalizer, Pigeon bridge, iOS/Android plugin hosts, `doctor` CLI, `NativePrefetchInspectorSheet` | `flutter`, `crypto`, `meta`, `plugin_platform_interface` (plus AES-GCM pure-Dart/platform crypto in Phase 1). MUST NOT pull `dio`, `http`, `rhttp`, or SQLite FFI libs. |
| Dio adapter | `packages/native_prefetch_dio` | `NativePrefetchDioInterceptor` | Depends **ONLY** on `flutter`, `native_prefetch`, `dio`. |
| `http` adapter | `packages/native_prefetch_http` | `NativePrefetchHttpClient` | Depends **ONLY** on `flutter`, `native_prefetch`, `http`. |
| `rhttp` adapter | `packages/native_prefetch_rhttp` | `NativePrefetchRhttpInterceptor` | Depends **ONLY** on `flutter`, `native_prefetch`, `rhttp`. |
| Standalone iOS core | `native/NativePrefetchCore` | Pure-Swift engine, JCS serializer, `NPF1` writer/reader, CryptoKit AEAD, Keychain vault, `AuthRefreshCoordinator`, NSE & `BGAppRefreshTask` hooks | **MUST NEVER** import `Flutter` or link `Flutter.framework`. Publishable via SwiftPM and CocoaPods (`NativePrefetchCore.podspec`). |
| Conformance suite | `spec/canonicalization_vectors.json` | 80+ golden vectors for URL normalization, UTF-8 query sorting, RFC 8785 JCS, `Vary` headers, and cache key SHA-256 | Executed identically by `dart test`, `swift test`, and `./gradlew test`. |

### 1.2 Non-Negotiable Architectural Invariants
1. **Zero Flutter Engine in Background:** Background triggers (iOS NSE, iOS silent push, iOS `BGAppRefreshTask`, Android FCM, Android `WorkManager`) MUST NEVER boot a headless `FlutterEngine` or Dart VM.
2. **iOS NSE 24 MB Memory Wall:** `NativePrefetchCore` inside a `UNNotificationServiceExtension` MUST maintain peak RSS `< 8 MB` (tested with a 500 KB encrypted JSON payload) and enforce a hard 2 MB response body cap and max 2 concurrent requests.
3. **Zero Shared SQLite WAL / C FFI:** Disk caching MUST use immutable per-key `NPF1` binary files written via atomic temp-file-and-rename and read directly in Dart via `dart:io` (read-only). No SQLite, Hive, or C FFI database may be shared across processes.
4. **Zero `0xdead10cc` Foreground Write Hazard:** Every foreground write into an iOS App Group container (`manifest.json`, `runtime_headers.json`, optional `writeThroughOnNetwork`) MUST execute inside a native helper wrapped in `UIApplication.shared.beginBackgroundTask(expirationHandler:)`.
5. **Zero Android Broadcast ANR:** `NativePrefetchFcmReceiver.onReceive()` MUST complete in `< 15 ms` with **zero** network I/O, DNS lookups, or `goAsync()` blocking waits; it MUST hand off immediately to an expedited `WorkManager` `OneTimeWorkRequest`.
6. **Zero Split-Brain Token Refresh:** When Mode 2 (`TokenRefreshConfig`) is enabled, **all** `401` token refreshes—both foreground Dart and background Native—MUST route exclusively through Native's single-flight `AuthRefreshCoordinator` using monotonic `tokenGeneration`.
7. **Zero Arbitrary Push URLs (SSRF):** Push payloads MUST reference only allowlisted `endpoint_id`s and regex-validated parameters; arbitrary URLs MUST be rejected.

---

## 2. Two-Phase Startup & Runtime Lifecycle

### 2.1 Phase A1: Critical-Path `attach()` (`< 3 ms`)
```dart
await NativePrefetch.attach(
  iosAppGroupId: 'group.com.example.myapp',
  iosKeychainAccessGroup: 'TEAMID.com.example.myapp.shared',
  encryptBodiesAtRest: true,
);
```
* Issues **one** lightweight Pigeon RPC (`attach`) returning:
  * `cacheDirPath: String`
  * `configDirPath: String`
  * `unwrappedDekBytes: Uint8List?` (present only when `encryptBodiesAtRest: true` and device is unlocked past first boot)
* Immediately enables `< 2 ms` direct `dart:io` cache reads in foreground adapters before the first API call fires.
* **Hot-Restart Recovery:** Because Dart RAM is wiped on hot restart, if an adapter encounters an encrypted `.npf` entry while the in-memory DEK is `null`, it MUST lazily re-invoke `attach()` once (or fall through cleanly to network if unattached).

### 2.2 Phase A2: Deferred `configure()` (Non-Blocking)
```dart
unawaited(
  NativePrefetch.configure(
    config: const NativePrefetchConfig(...),
    endpoints: const [...],
  ),
);
```
* Serializes `config` + `endpoints` deterministically and computes `manifestSha256`.
* If `manifestSha256` matches the hash already persisted in `<config_root>/manifest.json`, `configure()` MUST skip disk writes and OS scheduler IPC (no-op fast path).
* Otherwise, delegates to Native to atomically persist `manifest.json` (under iOS `beginBackgroundTask`) and reconcile OS periodic schedules (`WorkManager` `ExistingPeriodicWorkPolicy.UPDATE` / `BGAppRefreshTask` registration).

### 2.3 Runtime Context Sync
* `NativePrefetch.setDefaultHeaders(Map<String, String>)`: Atomically persists `<config_root>/runtime_headers.json` (wrapped in iOS `beginBackgroundTask`) so background requests compute identical `varyHeaders` keys to foreground clients.
* `NativePrefetch.setUserScope(String? userId)`: Updates active user scope (`hex(SHA256(utf8(userId)))` or `"anonymous"`).

---

## 3. Split Shared Storage & Retention Specification

### 3.1 Storage Root Split (Config vs. Cache)
Persistent configuration MUST NOT reside in an OS-purgeable caches directory.

| Category | iOS App Group Path | Android Path | Backup & Protection |
| :--- | :--- | :--- | :--- |
| **Config Root** (`manifest.json`, `runtime_headers.json`, `backoff.json`, Tink keyset/vault) | `<AppGroup>/Library/Application Support/native_prefetch/` | `<noBackupFilesDir>/native_prefetch/config/` | iOS: `completeUntilFirstUserAuthentication` + `isExcludedFromBackup = true`. Android: FBE + Keystore/Tink (`noBackupFilesDir` excluded from Auto Backup). |
| **Cache Root** (`entries/`, `tags/`, `logs/`) | `<AppGroup>/Library/Caches/native_prefetch/` | `<cacheDir>/native_prefetch/` | iOS: `completeUntilFirstUserAuthentication` + `isExcludedFromBackup = true`. Android: FBE + optional AES-256-GCM body envelope. |

### 3.2 Directory Layout
```text
<config_root>/
├── manifest.json                   # Global config + endpoints + manifestSha256
├── runtime_headers.json            # Synced header map for varyHeaders parity
├── backoff.json                    # Per-host Retry-After backoffUntilMs map
└── vault.bin                       # Android Tink-encrypted auth/DEK vault (Android only)

<cache_root>/
├── entries/
│   └── <sha256_cache_key>.npf      # Self-contained immutable NPF1 file
├── tags/
│   └── <endpoint_id>/
│       └── <sha256_cache_key>      # Zero-byte tag marker for O(k) invalidation
└── logs/
    └── <timestamp_ms>_<uuid>.json  # PII-redacted diagnostic records (max 200 files)
```

### 3.3 Config File Schemas

#### `manifest.json`
```json
{
  "schemaVersion": 1,
  "manifestSha256": "<64-char lowercase hex>",
  "config": {
    "maxCacheSizeMb": 50,
    "allowTokenRefreshInExtension": false,
    "enableDebugLogs": false,
    "encryptBodiesAtRest": true
  },
  "userScope": "anonymous",
  "endpoints": [
    {
      "id": "chat_thread",
      "method": "GET",
      "trigger": "on_push",
      "urlTemplate": "https://api.example.com/v1/threads/{threadId}/messages",
      "ttlSeconds": 1800,
      "intervalSeconds": null,
      "requiresAuth": true,
      "varyHeaders": ["Accept-Language"],
      "paramValidators": {
        "threadId": "^[0-9a-fA-F-]{8,64}$"
      },
      "bodyTemplate": null,
      "jitterMs": 0,
      "minRefreshGapSeconds": 0
    }
  ]
}
```

#### `backoff.json`
```json
{
  "schemaVersion": 1,
  "hosts": {
    "api.example.com": {
      "backoffUntilMs": 1797840060000,
      "reasonStatus": 429
    }
  }
}
```

---

## 4. Binary `.npf` (`NPF1`) Format, AEAD Encryption & Atomic Operations

### 4.1 Binary Wire Layout (`NPF1`)
All multi-byte integers are unsigned **big-endian**.

| Byte Offset | Length | Field | Validation Rule |
| :--- | :--- | :--- | :--- |
| `0` | `4` | Magic bytes: `"NPF1"` (`0x4E 0x50 0x46 0x31`) | Reject file as corrupt if mismatch. |
| `4` | `2` | `flags` (`uint16`) | Bit `0x0001` = `BODY_ENCRYPTED_AES_256_GCM`. Bits `0xFFFE` MUST be `0`; reject if any reserved bit is set. |
| `6` | `2` | `reserved` (`uint16`) | MUST be `0x0000`. |
| `8` | `4` | `metadata_len` (`uint32`) | MUST be `> 0` and `<= 65536` (`64 KiB`), and `12 + metadata_len <= file_size`. |
| `12` | `metadata_len` | UTF-8 JSON metadata header | Must parse as a JSON object with `v == 1`. |
| `12 + metadata_len` | remaining | Payload bytes | Unencrypted: raw uncompressed HTTP body bytes. Encrypted (`flag 0x0001 == 1`): `[12B CSPRNG Nonce][Ciphertext][16B GCM Tag]` (minimum 28 bytes). |

### 4.2 Metadata JSON Schema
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
* Header keys in `headers` MUST be lowercased ASCII strings mapped to `List<String>` preserving multi-value headers.
* All timestamps (`fetchedAtMs`, `expiresAtMs`) MUST be UTC epoch milliseconds.

### 4.3 AES-256-GCM Envelope Encryption (`encryptBodiesAtRest: true`)
1. **DEK:** 32-byte random key generated once via OS CSPRNG.
   * iOS: Stored in Shared Keychain (`kSecAttrAccessGroup`) with `kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`.
   * Android: Wrapped via Google Tink (`tink-android`) `AndroidKeysetManager` backed by Android Keystore AES-256-GCM AEAD and persisted in `<config_root>/vault.bin`.
2. **Nonce:** Fresh 12-byte CSPRNG nonce per write. Nonces MUST NEVER be reused (including on `304 Not Modified` updates).
3. **AAD Binding:** The exact byte slice `fileBytes[0 ..< 12 + metadata_len]` MUST be passed as Additional Authenticated Data (AAD) to AES-256-GCM. Any modification to magic, flags, `metadata_len`, `userScope`, `endpointId`, `normalizedUrl`, `headers`, or `expiresAtMs` MUST fail tag verification.
4. **Corrupt / Tampered Entry Handling:** On magic, length, JSON, or AEAD tag failure, foreground reads MUST treat the entry as a cache miss (falling through to network) and log `err_npf_corrupt_or_tampered`.
5. **Isolate Offload:** Payloads with body byte length `> 51,200` bytes (`> 50 KB`) MUST be decrypted and JSON-decoded inside `Isolate.run(...)` on the foreground Dart side.

### 4.4 Atomic Write, Tagging, `304`, `consumeOnce`, and Eviction
* **Write Protocol:**
  1. Ensure `tags/<endpointId>/` exists and atomically create zero-byte file `tags/<endpointId>/<key>`.
  2. Write full `NPF1` payload to `entries/<key>.npf.tmp.<pid>.<tid>`, flush/fsync, close descriptor, and POSIX `rename()` to `entries/<key>.npf`.
* **O(k) Tag Invalidation:** `invalidateEndpoint(endpointId)` lists only `tags/<endpointId>/`, deletes each `entries/<key>.npf` and `tags/<endpointId>/<key>` without opening any `.npf` file.
* **`304 Not Modified` Protocol:**
  1. Merge RFC 9110 §15.4.5 headers (`etag`, `cache-control`, `expires`, `date`, `last-modified`) into stored metadata and recalculate `fetchedAtMs` / `expiresAtMs`.
  2. Unencrypted: copy existing body bytes into new `NPF1` temp file and atomically rename.
  3. Encrypted: decrypt existing body with old header AAD + old nonce; re-encrypt with a **fresh 12-byte nonce** and the **new header AAD**; write temp file and atomically rename.
  4. `ENOENT` Race Recovery: If `entries/<key>.npf` was deleted mid-flight (e.g., by `consumeOnce` or eviction), issue one unconditional retry if within execution deadline; otherwise abort cleanly and log `miss_304_unlinked`.
* **`consumeOnce` Protocol:** Foreground reads `entries/<key>.npf` into memory, validates/decrypts it, and immediately deletes `entries/<key>.npf` and `tags/<endpointId>/<key>`, ignoring `PathNotFoundException`.
* **Bounded FIFO Eviction (Write-Time Only):**
  * Foreground reads are strictly read-only (`open`/`read`/`close` only; no `mtime` updates).
  * After every successful `200 OK` write, native cleanup:
    1. Deletes orphaned `*.tmp.*` files older than `60` seconds.
    2. Deletes entries with `expiresAtMs < nowMs` (and their corresponding tags).
    3. If total size of `entries/` exceeds `maxCacheSizeMb * 1024 * 1024`, deletes oldest entries by ascending `mtime` (Bounded FIFO) until total size is `<= 85%` of budget, removing corresponding tag markers.

---

## 5. Deterministic Cache Key Canonicalization

All three runtimes (Dart, Swift, Kotlin) MUST produce bit-for-bit identical keys for every vector in `spec/canonicalization_vectors.json`.

### 5.1 Step-by-Step Pipeline
Given `(method, url, body, contentType, varyHeaders, requestHeaders, userId)`:

1. **Method:** Uppercase ASCII (`GET`, `HEAD`, `POST`).
2. **Scheme & Host:** Lowercase ASCII.
3. **Default Ports:** Strip `:443` when scheme is `https` and `:80` when scheme is `http`. Preserve all other ports.
4. **Path Normalization (RFC 3986 §5.2.4):**
   * Empty path becomes `/`.
   * Preserve exact path case.
   * Collapse consecutive slashes (`//` -> `/`).
   * Resolve `.` and `..` dot segments.
   * Strip trailing `/` unless the normalized path is `/`.
5. **Query Parameter Canonicalization (Unsigned UTF-8 Byte Order):**
   * Split raw query on `&` (ignore empty query string).
   * Split each pair at the first `=` (keys without `=` have empty value `""`).
   * Percent-decode UTF-8 (`%XX`; do NOT treat `+` as space unless explicitly normalized — preserve literal `+` as `%2B` after RFC 3986 encoding).
   * Re-encode key and value strictly per RFC 3986 unreserved characters (`A-Z a-z 0-9 - . _ ~`) using uppercase hex escapes (`%2F`).
   * Sort pairs lexicographically comparing unsigned UTF-8 byte arrays `(utf8(encodedKey), utf8(encodedValue))`. Never use locale collation or UTF-16 `String.compareTo`.
   * Rejoin as `k1=v1&k2=v2`; omit `?` if zero parameters.
6. **Fragment:** Strip `#...`.
7. **Canonical Body Hash (`BODY_SHA256`):**
   * `GET`, `HEAD`, or null/empty body: `""` (empty string).
   * `POST` with JSON media type (`application/json` or subtype ending in `+json`, case-insensitive, ignoring `; charset=...` params):
     * Canonicalize using strict **RFC 8785 (JCS)**:
       * Constrain to I-JSON (RFC 7493).
       * Sort JSON object keys recursively by **unsigned 16-bit UTF-16 code units** (RFC 8785 §3.2.3). Note: supplementary code points (`U+10000+`, encoded as surrogate pairs `0xD800..0xDFFF`) sort *before* BMP code points `U+E000..U+FFFF` (e.g., `U+1F600` before `U+FFFD`).
       * Format numbers per ECMAScript / IEEE 754 shortest round-trip rules (RFC 8785 §3.2.2.3): `1.0` -> `1`, `-0.0` -> `0`, scientific notation for `|x| < 1e-6` or `|x| >= 1e21`, reject `NaN`/`Infinity`.
       * Strings: MUST NOT escape `/` (`/` stays `/`); escape only `"`, `\`, and `U+0000..U+001F` (using `\b`, `\t`, `\n`, `\f`, `\r`, or lowercase `\u00xx`); emit raw UTF-8 for printable non-ASCII characters.
       * **Swift Mandate:** MUST use a dedicated pure-Swift JSON AST parser/serializer (never default `JSONSerialization` alone, which conflates `NSNumber` booleans/ints and escapes `\/`).
     * `BODY_SHA256 = lowercaseHex(SHA256(jcsUtf8Bytes))`.
   * `POST` with non-JSON body: `lowercaseHex(SHA256(rawBodyBytes))`.
8. **Vary Header String (`VARY_STRING`):**
   * Lowercase configured `varyHeaders` names and sort by ASCII code order.
   * For each header, look up its value (case-insensitively) from outgoing request headers (foreground) or merged `runtime_headers.json` + static endpoint headers (background).
   * Trim leading/trailing whitespace and collapse runs of internal ASCII whitespace (`[ \t\r\n]+`) to a single space `' '`. If missing, use `""` and emit debug diagnostic `warn_missing_vary_header`.
   * Join as `lowercaseName=normalizedValue` separated by `;`.
9. **User Scope (`USER_SCOPE`):**
   * If `userId` is null or empty: `"anonymous"`.
   * Otherwise: `lowercaseHex(SHA256(utf8(userId)))`.
10. **Final Cache Key:**
```text
canonical_string = "$METHOD|$NORMALIZED_URL|$BODY_SHA256|$VARY_STRING|$USER_SCOPE"
cache_key        = lowercaseHex(SHA256(utf8(canonical_string)))
```

---

## 6. Pigeon Platform Channel Contract

Schema lives in `packages/native_prefetch/pigeons/native_prefetch_api.dart` and generates typed Swift, Kotlin, and Dart bindings in Phase 1.

| Method | Direction | Purpose & Semantics |
| :--- | :--- | :--- |
| `attach(AttachRequest)` | Dart -> Native | Single critical-path IPC (`< 3 ms`). Validates App Group / storage dirs, unwraps DEK if `encryptBodiesAtRest: true`, returns `AttachResult(cacheDirPath, configDirPath, unwrappedDekBytes?)`. |
| `configure(ConfigureRequest)` | Dart -> Native | Compares `manifestSha256`, writes `manifest.json` atomically (iOS `beginBackgroundTask`), updates `WorkManager` / `BGAppRefreshTask` schedules. |
| `setDefaultHeaders(Map<String, String>)` | Dart -> Native | Atomically persists `runtime_headers.json` (iOS `beginBackgroundTask`). |
| `setUserScope(String?)` | Dart -> Native | Updates persisted `userScope` in `manifest.json` / config state. |
| `setStaticAuthHeaders(Map<String, String>)` | Dart -> Native | Mode 1: stores scoped headers securely in Keychain / Tink vault. |
| `setManagedAuth(ManagedAuthRequest)` | Dart -> Native | Mode 2: stores OAuth2 access token + refresh config in Keychain / Tink vault and increments `tokenGeneration`. |
| `getAuthSnapshot()` | Dart -> Native | Mode 2: returns `AuthSnapshot(accessToken?, tokenGeneration)`. |
| `refreshAccessToken(int expectedGeneration)` | Dart -> Native | Mode 2: invokes single-flight native `AuthRefreshCoordinator` with double-checked locking; returns updated `AuthSnapshot`. |
| `writeEntry(WriteEntryRequest)` | Dart -> Native | Optional guarded foreground `writeThroughOnNetwork` helper (iOS `beginBackgroundTask`). |
| `clearAll()` | Dart -> Native | Wipes Keychain/Tink vault, deletes `entries/`, `tags/`, `logs/`, `backoff.json`, cancels OS schedules, resets `tokenGeneration`. |
| `getStats()` | Dart -> Native | Returns entry count, total cache bytes, backoff host count, last prefetch timestamp. |
| `getRecentLogs(int limit)` | Dart -> Native | Reads up to `limit` (max 200) PII-redacted log entries sorted newest-first. |
| `triggerManualPrefetch(String endpointId, Map<String, String> params)` | Dart -> Native | Debug/inspector trigger invoking native engine directly. |

---

## 7. Trigger Subsystem & Platform Integration Contracts

### 7.1 Standardized Push Payload Contract
Embedded under key `"native_prefetch"` (JSON object on APNs; JSON-encoded string inside FCM `data["native_prefetch"]`):
```json
{
  "endpoints": [
    { "id": "chat_thread", "params": { "threadId": "42" } }
  ],
  "invalidate": ["inbox_summary"],
  "max_wait_ms": 2000,
  "jitter_ms": 0
}
```
* `invalidate` MUST execute *before* fetching `endpoints` via O(k) `tags/<endpointId>/` deletion.
* `max_wait_ms`: defaults to `2000` in iOS NSE; hard-capped at `5000` for interactive push payloads; hard safety abort at `25000 ms` before Apple's ~30s extension termination.
* `jitter_ms`: randomized delay `[0, jitter_ms]` applied before fetching (capped at remaining execution deadline; `0` default for NSE).

### 7.2 iOS Contracts (`NativePrefetchCore`)
1. **Standalone NSE:** `PrefetchNotificationServiceExtension` base class requiring only `override var appGroupId: String`.
2. **Composable NSE:** `NativePrefetchExtension.prefetchIfNeeded(userInfo:appGroupId:completion:)` and `NativePrefetchExtension.cancelActive()` for apps subclassing vendor push SDKs (OneSignal, Braze, FCM).
3. **Silent Push (`content-available: 1`):** `NativePrefetchBackground.handleRemoteNotification(userInfo:appGroupId:completion:)` invoked from `AppDelegate`.
4. **`BGAppRefreshTask`:** Registered against `BGTaskSchedulerPermittedIdentifiers`; rescheduled on `sceneDidEnterBackground`; immediate `URLSession` task cancellation inside `task.expirationHandler`.

### 7.3 Android Contracts (`dev.nativeprefetch`)
* **Mandatory Security & Filtering Rules:**
  1. `NativePrefetchFcmReceiver` MUST declare `android:permission="com.google.android.c2dm.permission.SEND"`.
  2. `onReceive()` MUST return immediately if `intent.hasExtra("wrapped_intent")` (filters Firebase `NOTIFICATION_DISMISS` analytics broadcasts).
  3. `onReceive()` MUST complete in `< 15 ms` with zero network I/O and enqueue an expedited `WorkManager` `OneTimeWorkRequest` (`OutOfQuotaPolicy.RUN_AS_NON_EXPEDITED_WORK_REQUEST`) backed by `NativePrefetchPushWorker`.
* **Three Verified Coexistence Modes with `firebase_messaging`:**
  * **Mode A (Pure Zero-Engine Replacement, Recommended):** Removes `FlutterFirebaseMessagingReceiver` via `tools:node="remove"` and sets `native_prefetch.forward_foreground_to_flutterfire = true`. Forwards foreground messages to `FlutterFirebaseRemoteMessageLiveData`, persists tap-open payloads for `getInitialMessage()` / `onMessageOpenedApp`, never invokes `FlutterFirebaseMessagingBackgroundService`, and optionally clears stale `io.flutter.firebase.messaging.callback` handles.
  * **Mode B (Parallel Broadcast Hook):** Runs alongside `FlutterFirebaseMessagingReceiver` with `forward_foreground_to_flutterfire = false` when the app still relies on Dart `onBackgroundMessage`.
  * **Mode C (Standalone Native FCM):** Direct receiver or `NativePrefetchEngine.enqueuePushWork(context, dataMap)` from custom `FirebaseMessagingService`.
* **Periodic Scheduling:** `NativePrefetchPeriodicWorker` (`CoroutineWorker`) scheduled via `ExistingPeriodicWorkPolicy.UPDATE` (minimum 15m OS interval), `NetworkType.CONNECTED` (or `UNMETERED`), `requiresBatteryNotLow = true`, bounded concurrency via `Semaphore(permits = 3)`.

---

## 8. Native HTTP Execution Engine & Operational Safeguards

### 8.1 Platform HTTP Clients
* **iOS:** `URLSession` with `.ephemeral` configuration and `urlCache = nil` (HTTP/2 & HTTP/3 native).
* **Android:** `HttpURLConnection` / `HttpsURLConnection` on `Dispatchers.IO` (0 KB added binary size; no OkHttp transitive conflicts).
  * **Explicit Gzip Handling:** Do not override automatic gzip blindly; inspect `connection.contentEncoding` — if `"gzip"` (case-insensitive), wrap stream in `GZIPInputStream`, store uncompressed bytes, and strip `content-encoding` and stale `content-length`.
  * **Forced Socket Cleanup:** Run inside `withTimeoutOrNull(timeoutMs)` with `finally { connection.disconnect() }`.

### 8.2 Mandatory Response Header Sanitization
Before writing `.npf` metadata, strip (case-insensitively):
* **Cookie / Session Denylist:** `set-cookie`, `set-cookie2`.
* **Hop-by-Hop & Transport Headers:** `connection`, `keep-alive`, `proxy-authenticate`, `proxy-authorization`, `te`, `trailer`, `transfer-encoding`, `upgrade`, `content-encoding`, and compressed `content-length`.

### 8.3 Operational Safeguards
* **Freshness Cooldown:** Skip fetch and log `skip_cooldown` if `nowMs - existing.fetchedAtMs < minRefreshGapSeconds * 1000`.
* **Conditional Requests:** Attach `If-None-Match` and/or `If-Modified-Since` from existing `.npf` metadata when present.
* **Host Circuit Breaker (`429` / `503`):** Parse `Retry-After` (delta-seconds or IMF-fixdate HTTP-date; default `60s` if missing; cap `3600s`), persist `backoffUntilMs` in `backoff.json`, skip subsequent requests for that host while `nowMs < backoffUntilMs` (`skip_host_backoff`).
* **Body Size Limits:** Streaming read aborted if bytes exceed `5 MB` (default) or `2 MB` (inside iOS NSE), logging `err_body_too_large`.
* **Concurrency Caps:** Max `2` concurrent fetches in iOS NSE; max `3` concurrent fetches in `WorkManager` / `BGAppRefreshTask`.
* **Extensibility Hooks:** Pure-native `NativeAuthProvider` and `NativeRequestSigner` (Swift protocols & Kotlin interfaces) invoked before request execution.

---

## 9. Security, Authentication & Privacy Specification

### 9.1 SSRF & Template Injection Controls
* Unknown `endpoint_id` -> reject, log `err_unknown_endpoint`.
* Every `{param}` value MUST match its endpoint `paramValidators[name]` or the default regex `^[a-zA-Z0-9_-]{1,128}$`. Reject non-matching values with `err_invalid_param`.
* Path/query substitutions MUST be RFC 3986 percent-encoded.
* `POST` `bodyTemplate` substitutions MUST traverse the parsed JSON AST and replace string placeholders before RFC 8785 JCS serialization (never raw string interpolation).

### 9.2 Dual-Mode Auth & `AuthRefreshCoordinator`
* **Mode 1 (Native Provider / Static Scoped Headers):** App retains auth SDK ownership; native NEVER calls `/auth/refresh`.
* **Mode 2 (Managed Native OAuth2 Vault):**
  * Single-flight `AuthRefreshCoordinator` (Swift `actor` / Kotlin `Mutex`) owns all `401` refreshes.
  * Double-checked locking: if `expectedGeneration < currentGeneration`, immediately return the already-rotated `AuthSnapshot` without network I/O.
  * On refresh success, atomically store new access/refresh tokens, increment `tokenGeneration`, and retry the failed request at most once.
  * **iOS NSE Guard:** `allowTokenRefreshInExtension` defaults to `false` (NSE `401` logs `err_auth_nse_skip` and aborts). When explicitly enabled, cross-process coordination uses a non-blocking timed `flock` on `<config_root>/auth.lock`.

### 9.3 Credential Storage & OEM Keystore Recovery
* **iOS:** Shared Keychain (`kSecAttrAccessGroup`), `kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`.
* **Android:** Google Tink (`tink-android`) with `AndroidKeysetManager` + Android Keystore (NEVER deprecated `EncryptedSharedPreferences`).
  * Catch `KeyPermanentlyInvalidatedException`, `AEADBadTagException`, and `GeneralSecurityException`: atomically delete corrupted keyset + `vault.bin`, log `err_keystore_reset`, and cleanly re-initialize without crashing.

### 9.4 PII-Redacted Diagnostics & Error Code Registry
Diagnostic files in `logs/<timestamp_ms>_<uuid>.json` (capped at 200 files, oldest pruned) MUST contain ONLY:
`timestampMs`, `endpointId`, `urlTemplateRedacted` (template path only — never raw query values or params), `statusCode`, `latencyMs`, `bodyBytes`, `source`, `outcome`, `errorCode`.
Authorization headers, cookies, tokens, and response bodies MUST NEVER be logged.

**Standard Error / Outcome Codes:**
* `ok_200`, `ok_304`, `skip_cooldown`, `skip_host_backoff`, `skip_pre_first_unlock`
* `miss_304_unlinked`, `warn_missing_vary_header`
* `err_unknown_endpoint`, `err_invalid_param`, `err_body_too_large`, `err_timeout`, `err_network`, `err_http_4xx`, `err_http_5xx`
* `err_auth_nse_skip`, `err_auth_refresh_failed`, `err_keystore_reset`, `err_npf_corrupt_or_tampered`

---

## 10. Foreground Client Adapters & Developer Tooling

### 10.1 Cache Policies & Diagnostic Headers
* Policies: `cacheFirst`, `consumeOnce`, `networkFirst`, `cacheOnly`, `networkOnly`.
* Per-request override via `NativePrefetch.policyHeader` (`x-native-prefetch-policy`), which MUST be stripped before forwarding to the network.
* Injected response headers on cache hit:
  * `x-native-prefetch`: `hit` (or `fallback-hit` on `networkFirst` network error)
  * `x-native-prefetch-source`: `ios_nse | ios_bg_task | ios_silent_push | android_push | android_wm | foreground`
  * `x-native-prefetch-age`: integer seconds `max(0, (nowMs - fetchedAtMs) ~/ 1000)`

### 10.2 Adapter Requirements
1. **`native_prefetch_dio`:** Intercepts `GET`, `HEAD`, allowlisted `POST`. Supports `options.data` as `Map`, `List`, raw JSON `String`, or DTOs exposing `toJson()` -> RFC 8785 JCS. Decryption & `jsonDecode` for bodies `> 50 KB` MUST run in `Isolate.run(...)`. On `networkFirst` `connectionError`/`connectionTimeout`, resolves from cache via `handler.resolve(...)`.
2. **`native_prefetch_http`:** Extends `http.BaseClient`. MUST clone `request.headers` into a mutable map before stripping `x-native-prefetch-policy` to avoid `UnsupportedError` on unmodifiable maps. Returns `http.StreamedResponse`.
3. **`native_prefetch_rhttp`:** Extends `SimpleInterceptor` (`beforeRequest` / `onError`). Maps `.npf` `Map<String, List<String>>` directly to `rhttp` `HttpHeaders` and handles `HttpExpectBody.text`, `.bytes`, and `.stream` via `Interceptor.resolve(...)`.

### 10.3 Tooling
* **`dart run native_prefetch:doctor`:** Static auditor validating:
  1. Matching iOS App Group & Keychain Access Group IDs across Runner and NSE `.entitlements`.
  2. `BGTaskSchedulerPermittedIdentifiers` in `Info.plist`.
  3. `NativePrefetchCore` linked in NSE (SwiftPM or CocoaPods) and **zero** `Flutter.framework` linkage/embedding in NSE.
  4. `AndroidManifest.xml` declaring `android:permission="com.google.android.c2dm.permission.SEND"`, valid Mode A/B receiver config, and `WorkManager` setup.
* **`NativePrefetchInspectorSheet`:** Debug modal bottom sheet displaying cached entries, TTL remaining, size, encrypted badge, source, recent redacted logs, per-host `backoff.json`, and manual invalidate/trigger buttons.

---

## 11. Implementation Phases & Exit Gates (v1.0)

| Phase | Deliverables | Mandatory Exit Gate |
| :--- | :--- | :--- |
| **Phase 0 (Init)** | Monorepo workspace, `NativePrefetchCore` SwiftPM/CocoaPods skeleton, `docs/SPEC.md`, `docs/harness.md`, `docs/adr/`, agent guides, starter `canonicalization_vectors.json` | `flutter pub get`, `flutter analyze`, and `flutter test` pass across all 4 Dart/Flutter packages. |
| **Phase 1 (Core & Spec)** | 80+ vectors in `spec/canonicalization_vectors.json`, Dart canonicalizer (UTF-8 query + RFC 8785 JCS), `NPF1` codec + AES-256-GCM decryptor (`Isolate.run` > 50 KB), O(k) tag invalidator, two-phase `attach()`/`configure()`, Pigeon schema & codegen | 100% vector pass in `dart test`; AEAD tamper tests fail closed; Pigeon bindings generated cleanly. |
| **Phase 2 (Android Native)** | Pure Kotlin canonicalizer, `NativePrefetchEngine` (`HttpURLConnection` + gzip + sanitization + `304` + backoff + jitter + eviction), Tink/Keystore vault + OEM reset, `AuthRefreshCoordinator`, `NativePrefetchFcmReceiver` (Modes A/B/C), `WorkManager` workers | 100% vector pass in `./gradlew test`; cross-runtime `.npf` compatibility with Dart; `wrapped_intent` & SSRF fuzz tests pass. |
| **Phase 3 (iOS Native)** | Pure-Swift `NativePrefetchCore` (custom JCS AST, `URLSession`, CryptoKit AEAD, Keychain vault, `AuthRefreshCoordinator` actor, NSE standalone + composable APIs, silent push, `BGAppRefreshTask`, `beginBackgroundTask` write guards) | 100% vector pass in `swift test`; zero `Flutter.framework` linkage; Xcode Instruments NSE peak RSS `< 8 MB` on 500 KB encrypted payload. |
| **Phase 4 (Adapters & UI)** | `native_prefetch_dio`, `native_prefetch_http`, `native_prefetch_rhttp`, `NativePrefetchInspectorSheet` | Full adapter unit & policy test suites (`cacheFirst`, `consumeOnce`, `networkFirst`, `cacheOnly`, `networkOnly`, `>50 KB` isolate decode, unmodifiable headers). |
| **Phase 5 (`doctor`, Stress & v1.0)** | `dart run native_prefetch:doctor`, 2,000-iteration concurrency stress test, physical-device cold-start benchmark app, release prep | Zero corrupt reads & zero `0xdead10cc` across 2,000 stress iterations; single-flight 401 refresh verified; benchmark report recorded in `docs/harness.md`. |
