import Foundation

/// Standalone pure-Swift core for `native_prefetch`.
///
/// Architectural invariants:
/// 1. This module MUST NOT import `Flutter` or depend on `Flutter.framework`,
///    allowing safe linking into `UNNotificationServiceExtension` targets
///    within Apple's 24 MB memory ceiling.
/// 2. This module MUST remain `APPLICATION_EXTENSION_API_ONLY`-safe (no
///    main-app-only UIApplication APIs).
public enum NativePrefetchCoreVersion {
    public static let current = "0.1.0"
    public static let npfMagic = "NPF1"
    public static let maxMetadataBytes = 65_536
}

/// Pluggable pure-native authentication header provider (Mode 1).
public protocol NativeAuthProvider: Sendable {
    func authHeaders(
        for endpointId: String,
        completion: @escaping @Sendable ([String: String]?) -> Void
    )
}

/// Pluggable pure-native request signer (HMAC, App Check, DPoP).
public protocol NativeRequestSigner: Sendable {
    func sign(
        request: URLRequest,
        completion: @escaping @Sendable (URLRequest) -> Void
    )
}

/// Thread-safe registry for optional pure-native Mode 1 auth and request signing hooks.
public final class NativePrefetchHooks: @unchecked Sendable {
    public static let shared = NativePrefetchHooks()

    private let lock = NSLock()
    private var _authProvider: NativeAuthProvider?
    private var _requestSigner: NativeRequestSigner?

    private init() {}

    public var authProvider: NativeAuthProvider? {
        get {
            lock.lock()
            defer { lock.unlock() }
            return _authProvider
        }
        set {
            lock.lock()
            defer { lock.unlock() }
            _authProvider = newValue
        }
    }

    public var requestSigner: NativeRequestSigner? {
        get {
            lock.lock()
            defer { lock.unlock() }
            return _requestSigner
        }
        set {
            lock.lock()
            defer { lock.unlock() }
            _requestSigner = newValue
        }
    }

    public func reset() {
        lock.lock()
        defer { lock.unlock() }
        _authProvider = nil
        _requestSigner = nil
    }
}
