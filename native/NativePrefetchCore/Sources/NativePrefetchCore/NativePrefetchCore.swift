import Foundation

/// Standalone pure-Swift core for `native_prefetch`.
///
/// Architectural invariant: This module MUST NOT import `Flutter` or depend on
/// `Flutter.framework`, allowing safe linking into `UNNotificationServiceExtension`
/// targets within Apple's 24 MB memory ceiling.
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
