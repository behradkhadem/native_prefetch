import Foundation

#if canImport(UserNotifications)
import UserNotifications
#endif

#if canImport(BackgroundTasks) && os(iOS)
import BackgroundTasks
#endif

/// Shared pure-Swift runtime wiring `NpfDiskStore`, `NativePrefetchVault`,
/// `AuthRefreshCoordinator`, and `NativePrefetchEngine` for an App Group.
public final class NativePrefetchRuntime: @unchecked Sendable {
    public let diskStore: NpfDiskStore
    public let vault: NativePrefetchVault
    public let authCoordinator: AuthRefreshCoordinator
    public let transport: URLSessionHttpTransport
    public let engine: NativePrefetchEngine

    private static let cacheLock = NSLock()
    private static var cachedRuntimes: [String: NativePrefetchRuntime] = [:]

    public init(
        diskStore: NpfDiskStore,
        vault: NativePrefetchVault,
        transport: URLSessionHttpTransport = URLSessionHttpTransport()
    ) {
        self.diskStore = diskStore
        self.vault = vault
        self.transport = transport
        self.authCoordinator = AuthRefreshCoordinator(
            vault: vault,
            lockFileUrl: diskStore.authLockFileUrl
        )
        self.engine = NativePrefetchEngine(
            diskStore: diskStore,
            vault: vault,
            authCoordinator: self.authCoordinator,
            transport: transport
        )
    }

    /// Returns a cached runtime for the given iOS App Group and optional Keychain Access Group.
    public static func shared(
        appGroupId: String,
        keychainAccessGroup: String? = nil
    ) throws -> NativePrefetchRuntime {
        let key = "\(appGroupId)|\(keychainAccessGroup ?? "")"
        cacheLock.lock()
        if let existing = cachedRuntimes[key] {
            cacheLock.unlock()
            return existing
        }
        cacheLock.unlock()

        let store = try NpfDiskStore(appGroupId: appGroupId)
        try store.ensureDirectories()
        let vault = NativePrefetchVault(accessGroup: keychainAccessGroup)
        let runtime = NativePrefetchRuntime(diskStore: store, vault: vault)

        cacheLock.lock()
        cachedRuntimes[key] = runtime
        cacheLock.unlock()
        return runtime
    }
}

/// Composable iOS `UNNotificationServiceExtension` helper (`docs/SPEC.md` §7.2).
///
/// Designed for apps subclassing vendor push SDKs (OneSignal, Braze, FCM) as well as
/// `PrefetchNotificationServiceExtension`. Enforces:
/// - `invalidate` before fetching `endpoints`
/// - `max_wait_ms` (default 2000 ms, capped at 5000 ms, hard safety abort at 25000 ms)
/// - `2 MB` body cap and max `2` concurrent requests
/// - Immediate `cancelActive()` support from `serviceExtensionTimeWillExpire()`
public final class NativePrefetchExtension: @unchecked Sendable {
    public static let hardSafetyAbortMs: Int64 = 25_000

    private static let taskLock = NSLock()
    private static var activeTask: Task<Void, Never>?
    private static var activeTransport: URLSessionHttpTransport?

    /// Executes background prefetching if `userInfo` contains a `"native_prefetch"` payload.
    /// Invokes `completion` once all endpoints finish, `max_wait_ms` expires, or `cancelActive()` is called.
    public static func prefetchIfNeeded(
        userInfo: [AnyHashable: Any],
        appGroupId: String,
        keychainAccessGroup: String? = nil,
        completion: @escaping @Sendable ([PrefetchTriggerResult]) -> Void
    ) {
        guard let payload = PushPrefetchPayload.parse(fromUserInfo: userInfo, defaultMaxWaitMs: 2000) else {
            completion([])
            return
        }

        let runtime: NativePrefetchRuntime
        do {
            runtime = try NativePrefetchRuntime.shared(
                appGroupId: appGroupId,
                keychainAccessGroup: keychainAccessGroup
            )
        } catch {
            completion([])
            return
        }

        runPayload(
            payload: payload,
            engine: runtime.engine,
            transport: runtime.transport,
            source: "ios_nse",
            inExtension: true,
            completion: completion
        )
    }

    /// Testable entry point accepting an injected `NativePrefetchEngine`.
    public static func runPayload(
        payload: PushPrefetchPayload,
        engine: NativePrefetchEngine,
        transport: URLSessionHttpTransport? = nil,
        source: String = "ios_nse",
        inExtension: Bool = true,
        completion: @escaping @Sendable ([PrefetchTriggerResult]) -> Void
    ) {
        let effectiveWaitMs = min(payload.maxWaitMs, hardSafetyAbortMs)
        let completionGate = CompletionOnce<[PrefetchTriggerResult]>(completion)

        let workTask = Task {
            let results = await engine.prefetchBatch(
                requests: payload.endpoints,
                invalidateEndpoints: payload.invalidate,
                source: source,
                inExtension: inExtension,
                maxConcurrency: inExtension ? 2 : 3,
                timeoutSeconds: Double(effectiveWaitMs) / 1000.0,
                jitterMs: payload.jitterMs
            )
            completionGate.fire(results)
        }

        taskLock.lock()
        activeTask = workTask
        activeTransport = transport
        taskLock.unlock()

        // Deadline guard so NSE always delivers the notification well before Apple's ~30s cutoff.
        DispatchQueue.global(qos: .userInitiated).asyncAfter(
            deadline: .now() + .milliseconds(Int(effectiveWaitMs))
        ) {
            if !completionGate.isCompleted {
                workTask.cancel()
                transport?.cancelAll()
                completionGate.fire([])
            }
        }
    }

    /// Immediately cancels all active NSE prefetch tasks and in-flight `URLSession` tasks.
    public static func cancelActive() {
        taskLock.lock()
        let task = activeTask
        let transport = activeTransport
        activeTask = nil
        activeTransport = nil
        taskLock.unlock()

        task?.cancel()
        transport?.cancelAll()
    }
}

/// Thread-safe one-shot completion gate.
private final class CompletionOnce<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var completed = false
    private let handler: @Sendable (Value) -> Void

    init(_ handler: @escaping @Sendable (Value) -> Void) {
        self.handler = handler
    }

    var isCompleted: Bool {
        lock.lock()
        defer { lock.unlock() }
        return completed
    }

    func fire(_ value: Value) {
        lock.lock()
        if completed {
            lock.unlock()
            return
        }
        completed = true
        lock.unlock()
        handler(value)
    }
}

#if canImport(UserNotifications) && os(iOS)
/// Standalone `UNNotificationServiceExtension` base class (`docs/SPEC.md` §7.2).
///
/// Subclass in your Notification Service Extension target and override `appGroupId`
/// (and optionally `keychainAccessGroup`):
/// ```swift
/// final class NotificationService: PrefetchNotificationServiceExtension {
///     override var appGroupId: String { "group.com.example.myapp" }
/// }
/// ```
open class PrefetchNotificationServiceExtension: UNNotificationServiceExtension {
    open var appGroupId: String {
        fatalError("Subclasses of PrefetchNotificationServiceExtension must override `appGroupId`.")
    }

    open var keychainAccessGroup: String? { nil }

    private var contentHandler: ((UNNotificationContent) -> Void)?
    private var bestAttemptContent: UNMutableNotificationContent?

    open override func didReceive(
        _ request: UNNotificationRequest,
        withContentHandler contentHandler: @escaping (UNNotificationContent) -> Void
    ) {
        self.contentHandler = contentHandler
        self.bestAttemptContent = request.content.mutableCopy() as? UNMutableNotificationContent

        guard let bestAttempt = self.bestAttemptContent else {
            contentHandler(request.content)
            return
        }

        NativePrefetchExtension.prefetchIfNeeded(
            userInfo: request.content.userInfo,
            appGroupId: appGroupId,
            keychainAccessGroup: keychainAccessGroup
        ) { _ in
            contentHandler(bestAttempt)
        }
    }

    open override func serviceExtensionTimeWillExpire() {
        NativePrefetchExtension.cancelActive()
        if let contentHandler, let bestAttemptContent {
            contentHandler(bestAttemptContent)
        }
    }
}
#endif

/// iOS silent push (`content-available: 1`) and `BGAppRefreshTask` coordinator (`docs/SPEC.md` §7.2).
public enum NativePrefetchBackground {
    public static let defaultBgTaskIdentifier = "dev.nativeprefetch.refresh"

    /// Handles silent remote notifications (`application(_:didReceiveRemoteNotification:fetchCompletionHandler:)`).
    public static func handleRemoteNotification(
        userInfo: [AnyHashable: Any],
        appGroupId: String,
        keychainAccessGroup: String? = nil,
        completion: @escaping @Sendable (_ hasNewData: Bool) -> Void
    ) {
        guard let payload = PushPrefetchPayload.parse(fromUserInfo: userInfo, defaultMaxWaitMs: 5000) else {
            completion(false)
            return
        }
        guard let runtime = try? NativePrefetchRuntime.shared(
            appGroupId: appGroupId,
            keychainAccessGroup: keychainAccessGroup
        ) else {
            completion(false)
            return
        }

        Task {
            let results = await runtime.engine.prefetchBatch(
                requests: payload.endpoints,
                invalidateEndpoints: payload.invalidate,
                source: "ios_silent_push",
                inExtension: false,
                maxConcurrency: 3,
                timeoutSeconds: 20.0,
                jitterMs: payload.jitterMs
            )
            let updated = results.contains { $0.outcome == "ok_200" || $0.outcome == "ok_304" }
            completion(updated)
        }
    }

    #if canImport(BackgroundTasks) && os(iOS)
    /// Registers the periodic `BGAppRefreshTask` handler. Call once during `application(_:didFinishLaunchingWithOptions:)`.
    public static func registerPeriodicTask(
        identifier: String = defaultBgTaskIdentifier,
        appGroupId: String,
        keychainAccessGroup: String? = nil
    ) {
        BGTaskScheduler.shared.register(forTaskWithIdentifier: identifier, using: nil) { task in
            guard let refreshTask = task as? BGAppRefreshTask else {
                task.setTaskCompleted(success: false)
                return
            }
            handleAppRefreshTask(
                refreshTask,
                identifier: identifier,
                appGroupId: appGroupId,
                keychainAccessGroup: keychainAccessGroup
            )
        }
    }

    /// Schedules the next `BGAppRefreshTask` using the minimum periodic `intervalSeconds`
    /// configured in `manifest.json` (minimum 15 minutes per iOS OS constraints).
    public static func schedulePeriodicRefreshIfNeeded(
        identifier: String = defaultBgTaskIdentifier,
        manifest: PrefetchManifest?
    ) {
        guard let manifest else { return }
        let periodicIntervals = manifest.endpoints
            .filter { $0.trigger == "periodic" || $0.trigger == "both" }
            .compactMap { $0.intervalSeconds }
        guard let minInterval = periodicIntervals.min() else {
            BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: identifier)
            return
        }

        let request = BGAppRefreshTaskRequest(identifier: identifier)
        request.earliestBeginDate = Date(timeIntervalSinceNow: TimeInterval(max(900, minInterval)))
        try? BGTaskScheduler.shared.submit(request)
    }

    public static func cancelPeriodicRefresh(identifier: String = defaultBgTaskIdentifier) {
        BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: identifier)
    }

    private static func handleAppRefreshTask(
        _ task: BGAppRefreshTask,
        identifier: String,
        appGroupId: String,
        keychainAccessGroup: String?
    ) {
        guard let runtime = try? NativePrefetchRuntime.shared(
            appGroupId: appGroupId,
            keychainAccessGroup: keychainAccessGroup
        ), let manifest = runtime.diskStore.readManifest() else {
            task.setTaskCompleted(success: false)
            return
        }

        // Re-schedule next periodic occurrence immediately.
        schedulePeriodicRefreshIfNeeded(identifier: identifier, manifest: manifest)

        let periodicRequests = manifest.endpoints
            .filter { $0.trigger == "periodic" || $0.trigger == "both" }
            .map { PushEndpointRequest(id: $0.id) }

        if periodicRequests.isEmpty {
            task.setTaskCompleted(success: true)
            return
        }

        let work = Task {
            let results = await runtime.engine.prefetchBatch(
                requests: periodicRequests,
                source: "ios_bg_task",
                inExtension: false,
                maxConcurrency: 3,
                timeoutSeconds: 20.0
            )
            let ok = !Task.isCancelled && results.allSatisfy { $0.outcome != "error" }
            task.setTaskCompleted(success: ok)
        }

        // Spec §7.2: immediate URLSession task cancellation inside expirationHandler.
        task.expirationHandler = {
            work.cancel()
            runtime.transport.cancelAll()
        }
    }
    #endif
}
