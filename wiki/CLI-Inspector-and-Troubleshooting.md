# CLI, Inspector & Troubleshooting

`native_prefetch` includes a static setup auditor (`doctor`), an in-app debug inspector sheet, and a local benchmark harness.

---

## 1. Setup Auditor (`doctor` CLI)

Run from your Flutter app root:

```bash
dart run native_prefetch:doctor
```

What `doctor` validates:
* **iOS:** App Group ID parity between `Runner` and NSE entitlements, Keychain Access Group presence, `Info.plist` `BGTaskSchedulerPermittedIdentifiers` & `UIBackgroundModes`, and **zero `Flutter.framework` linkage** in NSE targets.
* **Android:** `minSdk >= 24`, `NativePrefetchFcmReceiver` permission (`com.google.android.c2dm.permission.SEND`), and manifest integrity.

---

## 2. In-App Live Inspector (`NativePrefetchInspectorSheet`)

Add a debug button in your app to inspect live `.npf` entries, PII-redacted native logs, per-host `backoff.json` state, and trigger/invalidate endpoints manually:

```dart
import 'package:native_prefetch/native_prefetch.dart';

ElevatedButton(
  onPressed: () => NativePrefetchInspectorSheet.show(context),
  child: const Text('Open Prefetch Inspector'),
);
```

You can also query stats and logs programmatically:

```dart
final PrefetchStats stats = await NativePrefetch.getStats();
final List<PrefetchLogEntry> logs = await NativePrefetch.getRecentLogs(limit: 50);
```

---

## 3. Benchmarks

Run the workspace benchmark suite:

```bash
dart run packages/native_prefetch/tool/benchmark.dart
```

Typical targets verified by the suite:
* `NativePrefetch.attach()` critical-path overhead: **< 3 ms**
* Foreground `.npf` cache hit (plaintext or small encrypted): **< 2 ms**
* Large encrypted payload (`> 50 KB`): offloaded to `Isolate.run(...)` with zero UI frame drops
* 2,000-iteration concurrent read/write stress test: **0 corrupt reads**

---

## 4. Troubleshooting Common Issues

| Symptom | Likely Cause | Fix |
| :--- | :--- | :--- |
| **Cache miss even though background log shows `200 OK`** | `varyHeaders` or `userScope` mismatch between background and foreground, or `POST` body not matching `bodyTemplate`. | Ensure `NativePrefetch.setDefaultHeaders(...)` and `NativePrefetch.setUserScope(...)` are called, and pass the same `varyHeaders` to your adapter. |
| **iOS NSE killed by Jetsam (> 24 MB)** | `Flutter.framework` or the Flutter `native_prefetch` plugin was accidentally linked into the NSE target. | Link **only** `NativePrefetchCore` in the NSE target. Verify with `dart run native_prefetch:doctor`. |
| **iOS `0xdead10cc` termination** | Custom code holding an open file lock in the App Group container during app suspension. | Use `NativePrefetch.writeEntry(...)` / `configure(...)` (which wrap writes in `beginBackgroundTask`) and never open SQLite in the App Group. |
| **Android `err_keystore_reset` in logs** | OEM firmware update or lock-screen reset invalidated the Android Keystore master key. | Handled automatically: `NativePrefetchVault` wipes and re-initializes `vault.bin`. Re-sync auth credentials on next foreground launch. |
| **Push trigger ignored** | `endpoint_id` not in `manifest.json`, param failed `paramValidators` regex, or host is in `backoff.json`. | Check `NativePrefetchInspectorSheet` → Recent Logs for exact `outcome` and `errorCode`. |
| **Hot restart returns `missingDek` once** | In-memory DEK was cleared on Flutter hot restart. | Handled automatically: `NativePrefetch.readCachedEntry(...)` lazily re-invokes `attach()` once and retries. |
