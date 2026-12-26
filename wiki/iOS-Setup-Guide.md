# iOS Setup Guide

`native_prefetch` runs iOS background prefetching through **`NativePrefetchCore`** — a 100% pure-Swift package with **zero `Flutter.framework` dependency**. This keeps your `UNNotificationServiceExtension` (NSE) under **8 MB peak RSS** (well below Apple's 24 MB Jetsam limit) and avoids `0xdead10cc` crashes.

---

## 1. Enable App Groups & Keychain Sharing

In Xcode, configure **both** your main `Runner` target **and** your `NotificationServiceExtension` target with:

1. **App Groups** capability:
   * Add `group.<your.bundle.id>` (e.g. `group.com.example.myapp`).
2. **Keychain Sharing** capability:
   * Add `<TEAMID>.<your.bundle.id>.shared` (e.g. `ABCDE12345.com.example.myapp.shared`).

Pass these exact identifiers to `NativePrefetch.attach(...)` in Dart:

```dart
await NativePrefetch.attach(
  iosAppGroupId: 'group.com.example.myapp',
  iosKeychainAccessGroup: 'ABCDE12345.com.example.myapp.shared',
  encryptBodiesAtRest: true,
);
```

---

## 2. Configure `Runner/Info.plist`

Enable background fetch / remote notifications and register the `BGTaskScheduler` identifier:

```xml
<key>UIBackgroundModes</key>
<array>
  <string>fetch</string>
  <string>remote-notification</string>
</array>

<key>BGTaskSchedulerPermittedIdentifiers</key>
<array>
  <string>dev.nativeprefetch.refresh</string>
</array>
```

---

## 3. Add `NativePrefetchCore` to Your `UNNotificationServiceExtension`

### Critical Rule: Zero `Flutter.framework` in NSE

Never link `Flutter.framework` or `native_prefetch` (the Flutter plugin) into your `NotificationServiceExtension` target. Link **only** the standalone `NativePrefetchCore` Swift package (via SwiftPM or CocoaPods).

#### Option A: CocoaPods (`ios/Podfile`)

```ruby
target 'NotificationServiceExtension' do
  use_frameworks! :linkage => :static
  pod 'NativePrefetchCore', :path => '../path/to/native/NativePrefetchCore'
end
```

#### Option B: Swift Package Manager (Xcode)

Add `native/NativePrefetchCore` as a local/remote Swift Package dependency and link the `NativePrefetchCore` library product **only** to `NotificationServiceExtension` (and `Runner` if needed).

---

## 4. Implement `NotificationService.swift` (NSE)

Inside your `UNNotificationServiceExtension`:

```swift
import UserNotifications
import NativePrefetchCore

final class NotificationService: UNNotificationServiceExtension {
    private var contentHandler: ((UNNotificationContent) -> Void)?
    private var bestAttemptContent: UNMutableNotificationContent?

    override func didReceive(
        _ request: UNNotificationRequest,
        withContentHandler contentHandler: @escaping (UNNotificationContent) -> Void
    ) {
        self.contentHandler = contentHandler
        self.bestAttemptContent = request.content.mutableCopy() as? UNMutableNotificationContent

        guard let bestAttemptContent = bestAttemptContent else {
            contentHandler(request.content)
            return
        }

        let userInfo = request.content.userInfo
        Task {
            await NativePrefetchEngine.handleNotificationExtension(
                userInfo: userInfo,
                appGroupId: "group.com.example.myapp",
                keychainAccessGroup: "ABCDE12345.com.example.myapp.shared",
                timeoutSeconds: 18
            )
            contentHandler(bestAttemptContent)
        }
    }

    override func serviceExtensionTimeWillExpire() {
        if let contentHandler = contentHandler, let bestAttemptContent = bestAttemptContent {
            contentHandler(bestAttemptContent)
        }
    }
}
```

> **Why `timeoutSeconds: 18`?** Apple grants NSE ~30 seconds total; capping prefetch at 18 seconds guarantees clean completion and leaves headroom before `serviceExtensionTimeWillExpire()`.

---

## 5. `BGAppRefreshTask` & Silent Push in `AppDelegate.swift`

Register `BGTaskScheduler` during `didFinishLaunchingWithOptions` and forward silent push (`content-available: 1`) payloads to `NativePrefetchCore`:

```swift
import BackgroundTasks
import NativePrefetchCore
import UIKit

// In application(_:didFinishLaunchingWithOptions:)
BGTaskScheduler.shared.register(
    forTaskWithIdentifier: "dev.nativeprefetch.refresh",
    using: nil
) { task in
    guard let refreshTask = task as? BGAppRefreshTask else { return }
    NativePrefetchEngine.handleBgAppRefresh(
        task: refreshTask,
        appGroupId: "group.com.example.myapp",
        keychainAccessGroup: "ABCDE12345.com.example.myapp.shared"
    )
}

// In application(_:didReceiveRemoteNotification:fetchCompletionHandler:)
override func application(
    _ application: UIApplication,
    didReceiveRemoteNotification userInfo: [AnyHashable: Any],
    fetchCompletionHandler completionHandler: @escaping (UIBackgroundFetchResult) -> Void
) {
    Task {
        let fetched = await NativePrefetchEngine.handleSilentPush(
            userInfo: userInfo,
            appGroupId: "group.com.example.myapp",
            keychainAccessGroup: "ABCDE12345.com.example.myapp.shared"
        )
        completionHandler(fetched ? .newData : .noData)
    }
}
```

---

## 6. iOS Suspension Safety (`0xdead10cc`)

All foreground writes to the App Group container (`manifest.json`, `runtime_headers.json`, and optional `writeThroughOnNetwork`) are automatically wrapped by the Flutter plugin in `UIApplication.shared.beginBackgroundTask` (see [ADR-0006](../docs/adr/0006-ios-extension-safe-core-and-main-app-background-task-guard.md)).

---

## 7. Verify with `doctor`

Run:

```bash
dart run native_prefetch:doctor
```

The auditor checks:
* Matching App Group IDs between `Runner` and NSE entitlements
* Keychain Access Group configuration
* `BGTaskSchedulerPermittedIdentifiers` and `UIBackgroundModes` in `Info.plist`
* Zero `Flutter.framework` linkage in NSE targets
