# native_prefetch

**Zero-engine native background HTTP prefetching and lock-free atomic `.npf` shared disk caching for Flutter (iOS 15+ and Android API 24+).**

[![License: MIT](https://img.shields.io/badge/License-MIT-blue.svg)](LICENSE)
[![Platform: iOS 15+ | Android API 24+](https://img.shields.io/badge/Platform-iOS%2015%2B%20%7C%20Android%20API%2024%2B-brightgreen.svg)](docs/SPEC.md)
[![Zero Background Flutter Engine](https://img.shields.io/badge/Background%20Engine-Zero%20FlutterEngine-orange.svg)](wiki/Architecture-and-Internals.md)
[![AI Agent Ready](https://img.shields.io/badge/AI%20Agents-llms.txt%20%2B%20Guide-purple.svg)](wiki/AI-Agent-Integration-Guide.md)

`native_prefetch` wakes up in **pure native Swift** (iOS `UNNotificationServiceExtension`, silent push, `BGAppRefreshTask`) or **pure native Kotlin** (Android FCM + expedited `WorkManager`)—without ever spawning a `FlutterEngine` or Dart isolate—fetches your allowlisted API endpoints, encrypts and atomically writes `.npf` (`NPF1`) files to a shared disk dropbox, and lets your foreground Flutter app read them in **< 2 ms** directly via `dart:io` through drop-in adapters for **`dio`**, **`package:http`**, and **`rhttp`**.

---

## Why `native_prefetch`?

Traditional Flutter background prefetching fails in production for four well-known reasons:

1. **iOS 24 MB NSE Jetsam Ceiling:** Booting a `FlutterEngine` inside an iOS `UNNotificationServiceExtension` consumes 35–50+ MB RSS and is killed by Jetsam. `NativePrefetchCore` is a **100% pure-Swift package with zero `Flutter.framework` dependency**, keeping NSE peak RSS under **8 MB**.
2. **iOS `0xdead10cc` Crashes:** Holding SQLite WAL locks across an App Group container when iOS suspends the app triggers instant OS termination (`0xdead10cc`). `native_prefetch` uses a **lock-free atomic `.npf` file dropbox** (write temp file → `fsync` → atomic `rename()`) with zero shared databases, and wraps all foreground iOS App Group writes in `UIApplication.shared.beginBackgroundTask`.
3. **Android FCM Broadcast ANRs:** Running network I/O or `goAsync()` waits in a `BroadcastReceiver` causes ANRs. `NativePrefetchFcmReceiver` enforces `com.google.android.c2dm.permission.SEND`, filters `wrapped_intent`, and hands off to expedited `WorkManager` in **< 15 ms**.
4. **Cache Key Mismatches Across Languages:** Dart, Swift, and Kotlin serialize URLs and JSON differently. All three runtimes implement identical **UTF-8 byte-order query sorting** and strict **RFC 8785 JCS** JSON canonicalization, verified against **86 shared golden vectors** in [`spec/canonicalization_vectors.json`](spec/canonicalization_vectors.json).

---

## Architecture Overview

```mermaid
flowchart LR
    subgraph BG["Background (Zero FlutterEngine)"]
        IOS["iOS Native (Swift)\nNSE / Silent Push / BGAppRefreshTask"]
        AND["Android Native (Kotlin)\nFCM Receiver (<15ms) -> WorkManager"]
    end

    subgraph DISK["Shared Lock-Free Dropbox"]
        CFG["Config Root\nApplication Support / noBackupFilesDir\nmanifest.json, runtime_headers.json, Vault"]
        NPF["Cache Root (Purgeable)\nCaches / cacheDir\nentries/<sha256>.npf (AES-256-GCM)\ntags/<endpointId>/<key>"]
    end

    subgraph FG["Foreground Flutter App"]
        CORE["NativePrefetch.attach() (<3ms)\ndart:io Read-Only Store + AES-GCM"]
        ADP["Drop-In Adapters\ndio | package:http | rhttp"]
    end

    IOS -->|"Atomic tmp->rename"| NPF
    AND -->|"Atomic tmp->rename"| NPF
    CFG -.->|"Read allowlist & auth"| IOS
    CFG -.->|"Read allowlist & auth"| AND
    NPF -->|"Direct dart:io read"| CORE
    CORE --> ADP
```

---

## Packages

| Package | Version | Path | Description |
| :--- | :---: | :--- | :--- |
| `native_prefetch` | `1.0.1` | [`packages/native_prefetch`](packages/native_prefetch) | Core Flutter plugin, `NPF1` codec, canonicalizer, native engines, `doctor` CLI, and `NativePrefetchInspectorSheet` UI |
| `native_prefetch_dio` | `1.0.0` | [`packages/native_prefetch_dio`](packages/native_prefetch_dio) | Drop-in `dio` interceptor adapter (`NativePrefetchDioInterceptor`) |
| `native_prefetch_http` | `1.0.0` | [`packages/native_prefetch_http`](packages/native_prefetch_http) | Drop-in `package:http` client adapter (`NativePrefetchHttpClient`) |
| `native_prefetch_rhttp` | `1.0.0` | [`packages/native_prefetch_rhttp`](packages/native_prefetch_rhttp) | Drop-in `rhttp` interceptor adapter (`NativePrefetchRhttpInterceptor`) |
| `NativePrefetchCore` | `1.0.1` | [`native/NativePrefetchCore`](native/NativePrefetchCore) | Standalone pure-Swift package (zero `Flutter.framework`) for iOS app & NSE targets |

> **Strict Adapter Isolation:** Each adapter package depends **only** on `native_prefetch` and its single HTTP client—zero transitive bloat.

---

## Quick Start

### 1. Install Dependencies

```yaml
dependencies:
  native_prefetch: ^1.0.0
  # Pick the adapter matching your HTTP client:
  native_prefetch_dio: ^1.0.0   # or native_prefetch_http / native_prefetch_rhttp
```

### 2. Two-Phase Startup (`attach` + `configure`)

Call `attach()` on the critical startup path (`< 3 ms`) so foreground HTTP requests can read `.npf` cache hits immediately. Call `configure()` non-blocking via `unawaited(...)`—it hashes your manifest and skips native IPC when unchanged.

```dart
import 'dart:async';
import 'package:native_prefetch/native_prefetch.dart';

Future<void> initPrefetch() async {
  // Phase A1: Critical-path attach (< 3 ms) before your first API call
  await NativePrefetch.attach(
    iosAppGroupId: 'group.com.example.myapp',
    iosKeychainAccessGroup: 'TEAMID.com.example.myapp.shared',
    encryptBodiesAtRest: true,
  );

  // Phase A2: Non-blocking deferred manifest & schedule sync
  unawaited(
    NativePrefetch.configure(
      config: const NativePrefetchConfig(
        maxCacheSizeMb: 50,
        encryptBodiesAtRest: true,
      ),
      endpoints: [
        PrefetchEndpoint.onPush(
          id: 'order_detail',
          urlTemplate: 'https://api.example.com/v1/orders/{orderId}',
          ttl: const Duration(minutes: 30),
          paramValidators: {'orderId': RegExp(r'^[a-zA-Z0-9_-]{1,64}$')},
          requiresAuth: true,
        ),
        PrefetchEndpoint.scheduled(
          id: 'home_feed',
          url: 'https://api.example.com/v1/feed',
          interval: const Duration(hours: 2),
          ttl: const Duration(hours: 4),
        ),
      ],
    ),
  );
}
```

### 3. Wire Your HTTP Client Adapter

```dart
// Dio
final dio = Dio()
  ..interceptors.add(
    NativePrefetchDioInterceptor(
      defaultPolicy: PrefetchPolicy.cacheFirst,
    ),
  );

// package:http
final httpClient = NativePrefetchHttpClient(
  inner: http.Client(),
  defaultPolicy: PrefetchPolicy.cacheFirst,
);

// rhttp
final rhttpClient = await RhttpClient.create(
  interceptors: [
    NativePrefetchRhttpInterceptor(
      defaultPolicy: PrefetchPolicy.cacheFirst,
    ),
  ],
);
```

### 4. Trigger from Push Notifications (Allowlisted Only)

Push payloads **never** supply arbitrary URLs. Send an allowlisted `endpoint_id` and regex-validated `params`:

```json
{
  "native_prefetch": {
    "endpoint_id": "order_detail",
    "params": {
      "orderId": "ord_98765"
    }
  }
}
```

---

## Key Capabilities

* **AES-256-GCM Encryption at Rest:** Response bodies are encrypted with a 256-bit DEK stored in iOS Keychain / Android Google Tink + Keystore. Every write binds `bytes[0 ..< 12 + metadata_len]` as AEAD AAD with a fresh 12-byte CSPRNG nonce. Payloads `> 50 KB` automatically offload decryption to `Isolate.run(...)` to avoid UI jank.
* **Dual-Mode Auth & Single-Flight Native OAuth2 Refresh:**
  * **Mode 1 (Passive Sync):** Push static headers via `NativePrefetch.setStaticAuthHeaders(...)`.
  * **Mode 2 (Native-Coordinated OAuth2):** Store tokens + refresh config via `NativePrefetch.setManagedAuth(...)`. All `401` refreshes route through a native `AuthRefreshCoordinator` with monotonic `tokenGeneration` double-checked locking to prevent rotating refresh-token races.
* **Header Sanitization & SSRF Protection:** Strips `Set-Cookie`, `Set-Cookie2`, and hop-by-hop headers before writing `.npf`. Enforces HTTPS, allowlisted `endpoint_id`, regex-validated params, and `5 MB` streaming body cap.
* **O(k) Tag-Based Invalidation:** `NativePrefetch.invalidateEndpoint('home_feed')` deletes only matching entries via `tags/<endpointId>/<key>` without opening `.npf` files.
* **Setup Auditor (`doctor`) & Live Inspector UI:**
  ```bash
  dart run native_prefetch:doctor
  ```
  And in-app during development:
  ```dart
  await NativePrefetchInspectorSheet.show(context);
  ```

---

## Documentation & Wiki

Full guides are available in [`wiki/`](wiki/Home.md) (ready for GitHub Wiki) and [`docs/`](docs/):

| Guide | Audience | Description |
| :--- | :---: | :--- |
| [Wiki Home](wiki/Home.md) | Humans & AI | Complete navigation hub for all guides |
| [Getting Started](wiki/Getting-Started.md) | Humans & AI | Installation, `attach()`/`configure()`, policies, and first end-to-end flow |
| [iOS Setup Guide](wiki/iOS-Setup-Guide.md) | Humans & AI | App Groups, Keychain, `Info.plist`, NSE + `NativePrefetchCore`, `BGAppRefreshTask` |
| [Android Setup Guide](wiki/Android-Setup-Guide.md) | Humans & AI | FCM Receiver (Mode A & B), `WorkManager`, Tink vault, ProGuard/R8 |
| [HTTP Adapters & Policies](wiki/HTTP-Adapters.md) | Humans & AI | `dio`, `http`, `rhttp`, `PrefetchPolicy`, `Vary` headers, write-through |
| [Authentication & Security](wiki/Authentication-and-Security.md) | Humans & AI | Mode 1 & 2 auth, native hooks, AES-256-GCM AEAD, SSRF & PII rules |
| [Architecture & Internals](wiki/Architecture-and-Internals.md) | Humans & AI | `NPF1` wire format, atomic dropbox, RFC 8785 JCS, `304`, FIFO eviction |
| [CLI, Inspector & Troubleshooting](wiki/CLI-Inspector-and-Troubleshooting.md) | Humans & AI | `doctor` CLI, `NativePrefetchInspectorSheet`, benchmarks, common errors |
| [AI Agent Integration Guide](wiki/AI-Agent-Integration-Guide.md) | **AI Agents** | Decision trees, exact APIs, invariants, pitfalls, and verification checklist |
| [Engineering Specification (`docs/SPEC.md`)](docs/SPEC.md) | Deep Dive | Normative spec (wire format, Pigeon RPCs, algorithms, exit gates) |
| [Architecture Decision Records (`docs/adr/`)](docs/adr/README.md) | Deep Dive | Rationale for every major design choice and platform workaround |
| [Engineering Harness (`docs/harness.md`)](docs/harness.md) | Contributors | Phase tracker, invariant checklist, and chronological verification log |

---

## For AI Coding Agents

If you are an AI coding agent (Claude Code, Cursor, Windsurf, GitHub Copilot, Antigravity, Gemini CLI) integrating or contributing to `native_prefetch`:

* **Index file:** Start with [`llms.txt`](llms.txt) for a compact map of all docs, APIs, and specs.
* **Integrating into a Flutter app:** Read [`wiki/AI-Agent-Integration-Guide.md`](wiki/AI-Agent-Integration-Guide.md) for copy-pasteable patterns, exact method signatures, and platform setup checklists.
* **Contributing to this repo:** Read [`AGENTS.md`](AGENTS.md) (or [`CLAUDE.md`](CLAUDE.md) / [`GEMINI.md`](GEMINI.md)), [`docs/SPEC.md`](docs/SPEC.md), and [`docs/harness.md`](docs/harness.md) before editing code.

---

## Development & Verification

This repository uses Dart Pub Workspaces (`pubspec.yaml`):

```bash
flutter pub get
flutter analyze packages/native_prefetch packages/native_prefetch_dio packages/native_prefetch_http packages/native_prefetch_rhttp
flutter test packages/native_prefetch/test
flutter test packages/native_prefetch_dio/test
flutter test packages/native_prefetch_http/test
flutter test packages/native_prefetch_rhttp/test
dart run packages/native_prefetch/tool/benchmark.dart
```

Native test suites:
```bash
# iOS pure-Swift core (macOS / CI)
swift test && pod lib lint NativePrefetchCore.podspec

# Android pure-Kotlin core
cd packages/native_prefetch/example/android && ./gradlew testDebugUnitTest
```

---

## License

MIT — see [LICENSE](LICENSE).
