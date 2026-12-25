package dev.nativeprefetch.native_prefetch

import android.app.ActivityManager
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.os.Bundle

/**
 * Zero-engine FCM broadcast receiver (`docs/SPEC.md` §7.3).
 *
 * Hard invariants:
 * 1. Manifest declares `android:permission="com.google.android.c2dm.permission.SEND"`.
 * 2. Returns immediately if `intent.hasExtra("wrapped_intent")` (Firebase `NOTIFICATION_DISMISS`).
 * 3. Zero network I/O or `goAsync()` blocking waits; hands off to expedited `WorkManager` in `< 15 ms`.
 * 4. Supports Mode A (optional foreground forwarding to `FlutterFirebaseRemoteMessageLiveData`
 *    when `native_prefetch.forward_foreground_to_flutterfire = true`), Mode B (parallel), and Mode C.
 */
class NativePrefetchFcmReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent?) {
        if (intent == null) return

        // Invariant 2: immediately ignore Firebase NOTIFICATION_DISMISS analytics broadcasts.
        if (shouldIgnoreIntent(intent)) return

        val payloadJson = extractPrefetchPayload(intent.extras)
        if (!payloadJson.isNullOrBlank()) {
            NativePrefetchEngine.enqueuePushPayload(context, payloadJson)
        }

        // Mode A optional foreground forwarding to FlutterFire (never starts background FlutterEngine).
        if (isForwardForegroundEnabled(context) && isAppInForeground(context)) {
            forwardToFlutterFireForegroundIfPresent(intent)
        }
    }

    private fun isForwardForegroundEnabled(context: Context): Boolean {
        return try {
            val appInfo = context.packageManager.getApplicationInfo(
                context.packageName,
                PackageManager.GET_META_DATA,
            )
            appInfo.metaData?.getBoolean(META_FORWARD_FOREGROUND, false) ?: false
        } catch (_: Exception) {
            false
        }
    }

    private fun isAppInForeground(context: Context): Boolean {
        return try {
            val am = context.getSystemService(Context.ACTIVITY_SERVICE) as? ActivityManager
                ?: return false
            val procs = am.runningAppProcesses ?: return false
            val pkg = context.packageName
            procs.any {
                it.processName == pkg &&
                    it.importance == ActivityManager.RunningAppProcessInfo.IMPORTANCE_FOREGROUND
            }
        } catch (_: Exception) {
            false
        }
    }

    /**
     * Best-effort reflection bridge for Mode A coexistence with `firebase_messaging`:
     * forwards foreground messages to `FlutterFirebaseRemoteMessageLiveData` without
     * compile-time dependency on Firebase or ever touching `FlutterFirebaseMessagingBackgroundService`.
     */
    private fun forwardToFlutterFireForegroundIfPresent(intent: Intent) {
        try {
            val remoteMessageCls = Class.forName("com.google.firebase.messaging.RemoteMessage")
            val ctor = remoteMessageCls.getConstructor(Bundle::class.java)
            val remoteMessage = ctor.newInstance(intent.extras ?: return)

            val liveDataCls = Class.forName(
                "io.flutter.plugins.firebase.messaging.FlutterFirebaseRemoteMessageLiveData",
            )
            val getInstance = liveDataCls.getMethod("getInstance")
            val liveData = getInstance.invoke(null)
            val postMethod = liveDataCls.getMethod("postRemoteMessage", remoteMessageCls)
            postMethod.invoke(liveData, remoteMessage)
        } catch (_: Throwable) {
            // FlutterFire not present or signature changed — safely ignore.
        }
    }

    companion object {
        const val EXTRA_WRAPPED_INTENT: String = "wrapped_intent"
        const val META_FORWARD_FOREGROUND: String = "native_prefetch.forward_foreground_to_flutterfire"

        /**
         * Returns `true` if [intent] MUST be ignored immediately (`wrapped_intent` filter).
         */
        fun shouldIgnoreIntent(intent: Intent?): Boolean {
            if (intent == null) return true
            return intent.hasExtra(EXTRA_WRAPPED_INTENT)
        }

        /**
         * Extracts the JSON string under `data["native_prefetch"]` from FCM extras.
         */
        fun extractPrefetchPayload(extras: Bundle?): String? {
            if (extras == null) return null
            val raw = extras.getString(NativePrefetchEngine.PAYLOAD_DATA_KEY)
            return raw?.takeIf { it.isNotBlank() }
        }
    }
}
