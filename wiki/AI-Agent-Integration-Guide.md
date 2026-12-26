# AI Agent Integration Guide

This page is written specifically for **AI coding agents** (Claude Code, Cursor, Windsurf, GitHub Copilot, Antigravity, Gemini CLI) integrating `native_prefetch` into a user's Flutter application.

---

## 1. Quick Decision Tree

1. **Which adapter package should I add?**
   * App uses `dio` → add `native_prefetch` + `native_prefetch_dio` (`NativePrefetchDioInterceptor`)
   * App uses `package:http` → add `native_prefetch` + `native_prefetch_http` (`NativePrefetchHttpClient`)
   * App uses `rhttp` → add `native_prefetch` + `native_prefetch_rhttp` (`NativePrefetchRhttpInterceptor`)
   * Never add unused adapters.
2. **Which auth mode should I configure?**
   * Static API key / non-rotating token → **Mode 1:** `NativePrefetch.setStaticAuthHeaders({...})`
   * OAuth2 with rotating refresh tokens → **Mode 2:** `NativePrefetch.setManagedAuth(AuthCredentials.bearer(...))` and route foreground `401` refreshes through `NativePrefetch.refreshAccessToken(expectedGeneration: ...)`
3. **Which `PrefetchEndpoint` factory should I use?**
   * Push-triggered `GET` → `PrefetchEndpoint.onPush(id:, urlTemplate:, ttl:, paramValidators:, requiresAuth:, varyHeaders:)`
   * Push-triggered `POST` (JSON) → `PrefetchEndpoint.onPushPost(id:, urlTemplate:, bodyTemplate:, ttl:, paramValidators:, requiresAuth:, varyHeaders:)`
   * Periodic background `GET` → `PrefetchEndpoint.scheduled(id:, url:, interval:, ttl:, requiresAuth:, varyHeaders:)`

---

## 2. Exact Public API Cheatsheet (v1.0.0)

```dart
// Startup (Phase A1: await; Phase A2: unawaited)
await NativePrefetch.attach(
  iosAppGroupId: 'group.com.example.app',
  iosKeychainAccessGroup: 'TEAMID.com.example.app.shared',
  encryptBodiesAtRest: true,
);

unawaited(
  NativePrefetch.configure(
    config: const NativePrefetchConfig(
      maxCacheSizeMb: 50,
      allowTokenRefreshInExtension: false,
      enableDebugLogs: false,
      encryptBodiesAtRest: true,
    ),
    endpoints: [ /* PrefetchEndpoint.onPush / onPushPost / scheduled */ ],
  ),
);

// Runtime context sync
await NativePrefetch.setDefaultHeaders({'Accept-Language': 'en-US'});
await NativePrefetch.setUserScope(userId); // null/empty => 'anonymous'

// Auth
await NativePrefetch.setStaticAuthHeaders({'Authorization': 'Bearer ...'});
await NativePrefetch.setManagedAuth(AuthCredentials.bearer(accessToken: '...', refreshConfig: ...));
final AuthSnapshot snap = await NativePrefetch.getAuthSnapshot();
final AuthSnapshot next = await NativePrefetch.refreshAccessToken(expectedGeneration: snap.tokenGeneration);

// Cache management & diagnostics
final int deleted = await NativePrefetch.invalidateEndpoint('home_feed');
await NativePrefetch.clearAll(); // Call on logout!
final PrefetchStats stats = await NativePrefetch.getStats();
final List<PrefetchLogEntry> logs = await NativePrefetch.getRecentLogs(limit: 50);
await NativePrefetchInspectorSheet.show(context);
```

### `PrefetchPolicy` Enum Values
* `PrefetchPolicy.cacheFirst` (`'cacheFirst'`)
* `PrefetchPolicy.consumeOnce` (`'consumeOnce'`)
* `PrefetchPolicy.networkFirst` (`'networkFirst'`)
* `PrefetchPolicy.cacheOnly` (`'cacheOnly'`)
* `PrefetchPolicy.networkOnly` (`'networkOnly'`)

Per-request override header: `NativePrefetch.policyHeader` (`'x-native-prefetch-policy'`).

---

## 3. Non-Negotiable Pitfalls to Avoid

1. **DO NOT** invent `PrefetchEndpoint(trigger: ...)` — always use the named factories `PrefetchEndpoint.onPush`, `PrefetchEndpoint.onPushPost`, or `PrefetchEndpoint.scheduled`.
2. **DO NOT** await `NativePrefetch.configure(...)` on the cold-start critical path — wrap it in `unawaited(...)`. Only `await NativePrefetch.attach(...)`.
3. **DO NOT** link `Flutter.framework` or the `native_prefetch` Flutter plugin into an iOS `UNNotificationServiceExtension` target — link **only** `NativePrefetchCore`.
4. **DO NOT** pass arbitrary URLs in push payloads — always declare an allowlisted `endpoint_id` + `paramValidators` regex.
5. **DO NOT** forget `NativePrefetch.clearAll()` in the app's logout flow.
6. **DO NOT** forget to pass matching `varyHeaders` to both `PrefetchEndpoint` and the HTTP adapter, and sync values via `NativePrefetch.setDefaultHeaders(...)`.

---

## 4. Verification Checklist After Integration

Run these commands in the user's Flutter app after making changes:

```bash
flutter pub get
dart run native_prefetch:doctor
flutter analyze
flutter test
```

If contributing to the `native_prefetch` repository itself, also read [`AGENTS.md`](../AGENTS.md), [`docs/SPEC.md`](../docs/SPEC.md), and [`docs/harness.md`](../docs/harness.md).
