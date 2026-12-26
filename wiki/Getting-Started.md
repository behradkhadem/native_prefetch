# Getting Started

This guide walks through installing `native_prefetch`, wiring two-phase startup, declaring allowlisted endpoints, connecting your HTTP client adapter, and triggering your first background prefetch.

---

## 1. Prerequisites

* **Flutter:** 3.32+ / **Dart:** 3.8+
* **iOS:** 15.0+ (App Group + Keychain Access Group required for NSE/background sharing)
* **Android:** `minSdk` 24+ (Android 7.0+)

---

## 2. Add Dependencies

Install `native_prefetch` plus **only** the adapter package for your HTTP client:

```yaml
dependencies:
  native_prefetch: ^1.0.0

  # Choose ONE (or more if your app uses multiple clients):
  native_prefetch_dio: ^1.0.0
  # native_prefetch_http: ^1.0.0
  # native_prefetch_rhttp: ^1.0.0
```

---

## 3. Two-Phase Startup (`attach` + `configure`)

`native_prefetch` splits initialization into two phases so your cold start stays fast:

1. **Phase A1 — `NativePrefetch.attach(...)` (Critical path, `< 3 ms`):**
   Issues a single lightweight Pigeon RPC that resolves `<cache_root>`, `<config_root>`, and (when `encryptBodiesAtRest: true`) unwraps the AES-256-GCM Data Encryption Key (DEK) into memory. Immediately after `attach()` resolves, foreground adapters can read `.npf` cache hits directly via `dart:io` with zero platform-channel overhead.
2. **Phase A2 — `NativePrefetch.configure(...)` (Non-blocking via `unawaited`):**
   Deterministically serializes your `NativePrefetchConfig` and `List<PrefetchEndpoint>` using RFC 8785 JCS and computes `manifestSha256`. If `<config_root>/manifest.json` already matches `manifestSha256`, `configure()` returns immediately without calling native code or writing to disk.

```dart
import 'dart:async';
import 'package:flutter/widgets.dart';
import 'package:native_prefetch/native_prefetch.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();

  // Phase A1: Await before your first HTTP call (< 3 ms)
  await NativePrefetch.attach(
    iosAppGroupId: 'group.com.example.myapp',
    iosKeychainAccessGroup: 'TEAMID.com.example.myapp.shared',
    encryptBodiesAtRest: true,
  );

  // Phase A2: Deferred, non-blocking manifest & OS schedule sync
  unawaited(
    NativePrefetch.configure(
      config: const NativePrefetchConfig(
        maxCacheSizeMb: 50,
        allowTokenRefreshInExtension: false,
        enableDebugLogs: false,
        encryptBodiesAtRest: true,
      ),
      endpoints: [
        // Push-triggered GET with regex-validated path param
        PrefetchEndpoint.onPush(
          id: 'order_detail',
          urlTemplate: 'https://api.example.com/v1/orders/{orderId}',
          ttl: const Duration(minutes: 30),
          paramValidators: {'orderId': RegExp(r'^[a-zA-Z0-9_-]{1,64}$')},
          requiresAuth: true,
          varyHeaders: const ['Accept-Language'],
        ),

        // Push-triggered POST with JSON body template (RFC 8785 JCS canonicalized)
        PrefetchEndpoint.onPushPost(
          id: 'feed_query',
          urlTemplate: 'https://api.example.com/v1/feed/query',
          bodyTemplate: const {
            'cursor': '{cursor}',
            'limit': 20,
          },
          ttl: const Duration(minutes: 15),
          paramValidators: {'cursor': RegExp(r'^[a-zA-Z0-9=_-]{1,128}$')},
          requiresAuth: true,
        ),

        // Periodic OS-scheduled GET (BGAppRefreshTask / WorkManager)
        PrefetchEndpoint.scheduled(
          id: 'home_feed',
          url: 'https://api.example.com/v1/feed',
          interval: const Duration(hours: 2),
          ttl: const Duration(hours: 4),
          jitter: const Duration(seconds: 15),
          minRefreshGap: const Duration(minutes: 10),
        ),
      ],
    ),
  );

  runApp(const MyApp());
}
```

---

## 4. Sync Runtime Headers & User Scope

If your endpoints use `varyHeaders` (for example `Accept-Language` or `X-Currency`), or if your app supports multiple signed-in users, sync them whenever they change:

```dart
// Keep background varyHeaders in parity with foreground requests
await NativePrefetch.setDefaultHeaders({
  'Accept-Language': 'en-US',
});

// Scope cache keys to the active user (hashed with SHA-256; never stored raw)
await NativePrefetch.setUserScope(currentUser.id);

// On logout: wipe vault, cache entries, tags, logs, and OS schedules
await NativePrefetch.clearAll();
```

---

## 5. Wire Your HTTP Client Adapter

See **[HTTP Adapters & Policies](HTTP-Adapters.md)** for full options, or attach one line to your client:

```dart
final dio = Dio()
  ..interceptors.add(
    NativePrefetchDioInterceptor(
      defaultPolicy: PrefetchPolicy.cacheFirst,
      varyHeaders: const ['Accept-Language'],
    ),
  );
```

When a request hits a fresh `.npf` entry, the adapter returns immediately and injects diagnostic response headers:

* `x-native-prefetch: hit` (or `fallback-hit` for `networkFirst` offline fallback)
* `x-native-prefetch-source: ios_nse | ios_bg_task | ios_silent_push | android_push | android_wm | foreground`
* `x-native-prefetch-age: <seconds>`

---

## 6. Send a Push Prefetch Trigger

Your backend sends a standard APNs or FCM data payload containing `native_prefetch` with an allowlisted `endpoint_id` and `params`:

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

> **Security:** Arbitrary URLs in push payloads are never accepted. Every `endpoint_id` must exist in `manifest.json`, and every parameter must match its `paramValidators` regex.

---

## 7. Verify Your Setup

Run the built-in static auditor from your Flutter app root:

```bash
dart run native_prefetch:doctor
```

Then proceed to **[iOS Setup Guide](iOS-Setup-Guide.md)** and **[Android Setup Guide](Android-Setup-Guide.md)** to configure native background triggers.
