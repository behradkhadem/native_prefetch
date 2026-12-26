# Authentication & Security

`native_prefetch` is designed for authenticated, sensitive mobile APIs. It never stores raw credentials in plaintext, never accepts arbitrary URLs from push payloads, and never logs PII.

---

## 1. Dual-Mode Authentication

### Mode 1: Passive Static Headers

Best for API keys, static session tokens, or apps that manage token rotation elsewhere and push fresh headers to native whenever they change:

```dart
await NativePrefetch.setStaticAuthHeaders({
  'Authorization': 'Bearer $accessToken',
});
```

Headers are stored in the **iOS Keychain** (shared via `iosKeychainAccessGroup`) or **Android Google Tink + Keystore vault** (`noBackupFilesDir/native_prefetch/config/vault.bin`).

---

### Mode 2: Native-Coordinated OAuth2 Refresh (`AuthRefreshCoordinator`)

If your backend uses **rotating refresh tokens**, concurrent `401` refreshes between foreground Dart and background Swift/Kotlin would invalidate each other's refresh token.

Mode 2 solves this by making native `AuthRefreshCoordinator` the **single owner** of OAuth2 refreshes, guarded by a cross-process/mutex lock and a monotonic `tokenGeneration` counter:

```dart
// 1. Seed credentials + refresh endpoint after login
await NativePrefetch.setManagedAuth(
  AuthCredentials.bearer(
    accessToken: initialAccessToken,
    refreshConfig: TokenRefreshConfig(
      url: 'https://auth.example.com/oauth/token',
      method: 'POST',
      bodyTemplate: const {
        'grant_type': 'refresh_token',
        'refresh_token': '{refresh_token}',
      },
      refreshToken: initialRefreshToken,
      accessTokenJsonPath: 'access_token',
      refreshTokenJsonPath: 'refresh_token',
    ),
  ),
);

// 2. When foreground Dart receives a 401:
final snapshot = await NativePrefetch.getAuthSnapshot();
final refreshed = await NativePrefetch.refreshAccessToken(
  expectedGeneration: snapshot.tokenGeneration,
);
// If another worker already refreshed (tokenGeneration > expectedGeneration),
// native returns the new token immediately without calling the refresh endpoint twice.
```

> **iOS NSE Default:** `NativePrefetchConfig.allowTokenRefreshInExtension` defaults to `false` to prevent cross-process refresh races inside `UNNotificationServiceExtension`.

---

## 2. Custom Native Auth & Request Signing Hooks

For HMAC request signing, mTLS, or custom enterprise auth schemes that must run in background without Dart, register native hooks directly in Swift (`NativePrefetchCore`) or Kotlin (`dev.nativeprefetch`):

* `NativeAuthProvider` — dynamically supplies auth headers for an `endpointId`.
* `NativeRequestSigner` — signs the outgoing URL/headers/body right before dispatch.

---

## 3. AES-256-GCM Encryption at Rest

When `encryptBodiesAtRest: true` (the default):

* A 256-bit random Data Encryption Key (DEK) is generated natively and stored in iOS Keychain / Android Tink vault.
* Every `.npf` write generates a **fresh 12-byte CSPRNG nonce** (including on `304 Not Modified` re-encryption).
* AES-256-GCM binds `bytes[0 ..< 12 + metadata_len]` (the `NPF1` magic, version, flags, lengths, and JSON metadata) as **Additional Authenticated Data (AAD)**. Tampering with either the metadata header or ciphertext causes instant AEAD verification failure (`NpfReadStatus.corrupt`).
* In foreground Dart, payloads **> 50 KB** automatically offload AES-GCM decryption to `Isolate.run(...)` to avoid UI frame drops (see [ADR-0004](../docs/adr/0004-pure-dart-aes-gcm-cryptography.md)).

---

## 4. Security Boundaries & Hardening

* **No Arbitrary URLs from Push:** Push payloads only pass an allowlisted `endpoint_id` + `params`. Every param is validated against `PrefetchEndpoint.paramValidators` (`RegExp`) before URL or JSON AST substitution.
* **Header Sanitization:** `Set-Cookie`, `Set-Cookie2`, and hop-by-hop headers (`Connection`, `Keep-Alive`, `Proxy-Authenticate`, `Proxy-Authorization`, `TE`, `Trailers`, `Transfer-Encoding`, `Upgrade`) are stripped before persisting `.npf` files.
* **Streaming Body Cap:** Background workers enforce a strict **5 MB** response body cap while streaming to prevent OOM/Jetsam kills.
* **Host Backoff & Storm Protection:** `429 Too Many Requests` / `503 Service Unavailable` `Retry-After` headers are persisted in `backoff.json`; endpoints also support `jitter`, `minRefreshGap`, and a concurrency cap (`Semaphore(3)`).
* **PII-Redacted Logs:** Diagnostic logs in `logs/` never record tokens, cookies, raw query parameter values, or response bodies (capped at 200 files).
* **Logout Wipe:** Call `await NativePrefetch.clearAll()` on sign-out to wipe the Keychain/Tink vault, delete `entries/`, `tags/`, `logs/`, `backoff.json`, cancel OS schedules, and reset `tokenGeneration`.
