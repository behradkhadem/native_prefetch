# Android Setup Guide

On Android (API 24+), `native_prefetch` executes background prefetches in **pure Kotlin** using `NativePrefetchFcmReceiver` and expedited `WorkManager` workers—with **zero `FlutterEngine` startup** and **zero BroadcastReceiver ANRs**.

---

## 1. Requirements

* `minSdk` **24** or higher in `android/app/build.gradle.kts` (or `build.gradle`).
* `INTERNET` permission (standard in Flutter apps).

---

## 2. How `NativePrefetchFcmReceiver` Works (Zero ANR)

`native_prefetch` merges `NativePrefetchFcmReceiver` into your app's `AndroidManifest.xml` with:

* `android:permission="com.google.android.c2dm.permission.SEND"` (rejects spoofed broadcasts from third-party apps).
* Immediate early return when `intent.hasExtra("wrapped_intent")` (prevents double-processing FCM wrapped intents).
* Zero network I/O and zero `goAsync()` waits inside `onReceive()`.
* Hands off allowlisted `native_prefetch` payloads to an expedited `WorkManager` `OneTimeWorkRequest` (`NativePrefetchPushWorker`) in **< 15 ms**.

---

## 3. Coexisting with `firebase_messaging` (Mode A vs Mode B)

### Mode A — Standalone Receiver (Default, Zero Code Required)

If you use standard FCM data messages with `native_prefetch` payload keys, `NativePrefetchFcmReceiver` works out of the box alongside `firebase_messaging` without modifying your `FirebaseMessagingService`.

### Mode B — Forwarding from Custom `FirebaseMessagingService`

If your app intercepts FCM messages in a custom `FirebaseMessagingService` (or receives push payloads from a non-FCM provider like HMS/OneSignal), hand the payload map directly to `NativePrefetchRuntime`:

```kotlin
import dev.nativeprefetch.NativePrefetchRuntime

class MyMessagingService : FirebaseMessagingService() {
    override fun onMessageReceived(message: RemoteMessage) {
        val data = message.data
        if (data.containsKey("native_prefetch")) {
            NativePrefetchRuntime.enqueuePushPrefetch(
                context = applicationContext,
                payload = data,
            )
        }
        // Continue normal notification handling...
    }
}
```

---

## 4. Storage Layout & Google Tink Vault

`native_prefetch` strictly separates durable configuration from purgeable cache:

| Category | Android Directory | Contents |
| :--- | :--- | :--- |
| **Config Root** | `context.noBackupFilesDir/native_prefetch/config/` | `manifest.json`, `runtime_headers.json`, `backoff.json`, Tink-encrypted `vault.bin` |
| **Cache Root** | `context.cacheDir/native_prefetch/` | `entries/<sha256>.npf`, `tags/<endpointId>/<key>`, `logs/*.json` |

### OEM Keystore Corruption Recovery

Unlike deprecated `EncryptedSharedPreferences`, `native_prefetch` uses **Google Tink (`tink-android`)** backed by Android Keystore. If an OEM firmware update or biometric reset invalidates the Keystore key (`KeyPermanentlyInvalidatedException`, `AEADBadTagException`, or `GeneralSecurityException`), `NativePrefetchVault` automatically:

1. Wipes the corrupted keyset and `vault.bin`.
2. Records a PII-redacted `err_keystore_reset` diagnostic log.
3. Re-initializes cleanly without crashing the app or background worker.

---

## 5. Periodic Scheduling (`WorkManager`)

Endpoints declared with `PrefetchEndpoint.scheduled(...)` are automatically registered with `WorkManager` as unique periodic work (`NativePrefetchPeriodicWorker`) when `NativePrefetch.configure(...)` syncs a changed `manifestSha256`. Calling `NativePrefetch.clearAll()` cancels all scheduled work.

---

## 6. ProGuard / R8

`native_prefetch` ships with consumer ProGuard rules for its Pigeon bindings, `WorkManager` workers, and Tink primitives. If you register custom native `NativeAuthProvider` or `NativeRequestSigner` classes, keep their constructors if instantiated via reflection.

---

## 7. Verify with `doctor`

Run:

```bash
dart run native_prefetch:doctor
```

The auditor checks `minSdk >= 24`, manifest receiver permissions (`com.google.android.c2dm.permission.SEND`), and `AndroidManifest.xml` configuration.
