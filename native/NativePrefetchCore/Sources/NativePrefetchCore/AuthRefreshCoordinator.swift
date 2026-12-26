import Darwin
import Foundation

/// Errors thrown during Mode 2 OAuth2 token refresh.
public enum AuthRefreshError: Error, Equatable, LocalizedError {
    case skippedInExtension
    case notConfigured
    case lockTimeout
    case refreshHttpFailed(Int)
    case missingAccessTokenInResponse
    case networkError(String)

    public var errorDescription: String? {
        switch self {
        case .skippedInExtension: return "Token refresh is disabled in iOS extensions."
        case .notConfigured: return "Managed OAuth2 refresh URL is not configured."
        case .lockTimeout: return "Timed out waiting for cross-process auth.lock."
        case .refreshHttpFailed(let status): return "OAuth2 refresh endpoint returned HTTP \(status)."
        case .missingAccessTokenInResponse: return "Access token path not found in refresh response."
        case .networkError(let msg): return "OAuth2 refresh network error: \(msg)"
        }
    }
}

/// Transport closure used by `AuthRefreshCoordinator` for OAuth2 refresh HTTP calls.
public typealias AuthRefreshTransport = @Sendable (URLRequest) async throws -> (statusCode: Int, body: Data)

/// Single-flight Mode 2 OAuth2 token refresh coordinator (`docs/SPEC.md` §9.2).
///
/// Guarantees:
/// - In-process coalescing via Swift `actor` isolation + double-checked `tokenGeneration`.
/// - Cross-process safety when `allowTokenRefreshInExtension == true` via non-blocking timed
///   POSIX `flock` on `<config_root>/auth.lock`.
public actor AuthRefreshCoordinator {
    private let vault: NativePrefetchVault
    private let lockFileUrl: URL
    private let transport: AuthRefreshTransport
    private let lockTimeoutMs: Int64
    private var inFlightRefresh: Task<AuthSnapshot, Error>?

    public init(
        vault: NativePrefetchVault,
        lockFileUrl: URL,
        lockTimeoutMs: Int64 = 2500,
        transport: AuthRefreshTransport? = nil
    ) {
        self.vault = vault
        self.lockFileUrl = lockFileUrl
        self.lockTimeoutMs = lockTimeoutMs
        self.transport = transport ?? Self.defaultTransport
    }

    /// Refreshes the Mode 2 OAuth2 access token if `expectedGeneration` matches the
    /// vault's current `tokenGeneration`. Otherwise returns the already-rotated snapshot
    /// with zero network I/O.
    public func refreshAccessToken(
        expectedGeneration: Int64,
        inExtension: Bool = false,
        allowInExtension: Bool = false
    ) async throws -> AuthSnapshot {
        if inExtension && !allowInExtension {
            throw AuthRefreshError.skippedInExtension
        }

        // Fast-path double-checked lock inside actor.
        let beforeLock = try vault.getAuthSnapshot()
        if beforeLock.tokenGeneration > expectedGeneration {
            return beforeLock
        }

        // Coalesce concurrent in-process callers onto the active refresh task so
        // Swift actor reentrancy never causes same-process `flock` self-contention.
        if let existingTask = inFlightRefresh {
            return try await existingTask.value
        }

        let task = Task<AuthSnapshot, Error> {
            try await self.performLockedRefresh(expectedGeneration: expectedGeneration)
        }
        inFlightRefresh = task
        defer { inFlightRefresh = nil }
        return try await task.value
    }

    private func performLockedRefresh(expectedGeneration: Int64) async throws -> AuthSnapshot {
        // Cross-process non-blocking timed flock when running in extension or coordinating with one.
        let lockFd = try await acquireTimedFlock(url: lockFileUrl, timeoutMs: lockTimeoutMs)
        defer { releaseFlock(fd: lockFd) }

        // Re-check vault after acquiring cross-process lock.
        let afterLock = try vault.getAuthSnapshot()
        if afterLock.tokenGeneration > expectedGeneration {
            return afterLock
        }

        guard let record = try vault.getManagedAuth(),
              let refreshUrlStr = record.state.refreshUrl,
              !refreshUrlStr.isEmpty,
              let refreshUrl = URL(string: refreshUrlStr)
        else {
            throw AuthRefreshError.notConfigured
        }

        var request = URLRequest(url: refreshUrl)
        request.httpMethod = record.state.refreshMethod.uppercased()
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.timeoutInterval = 15

        if let templateStr = record.state.refreshBodyTemplateJson, !templateStr.isEmpty {
            let refreshToken = record.state.refreshToken ?? ""
            let parsedTemplate = try JsonParser.parse(templateStr)
            let substituted = parsedTemplate.substitutingPlaceholders([
                "refresh_token": refreshToken,
                "refreshToken": refreshToken
            ])
            let canonicalBody = try JcsSerializer.canonicalize(substituted)
            request.httpBody = Data(canonicalBody.utf8)
        } else if let refreshToken = record.state.refreshToken {
            let bodyObj: JsonValue = .object(["refresh_token": .string(refreshToken)])
            let canonicalBody = try JcsSerializer.canonicalize(bodyObj)
            request.httpBody = Data(canonicalBody.utf8)
        }

        let response: (statusCode: Int, body: Data)
        do {
            response = try await transport(request)
        } catch {
            throw AuthRefreshError.networkError(error.localizedDescription)
        }

        guard (200...299).contains(response.statusCode) else {
            throw AuthRefreshError.refreshHttpFailed(response.statusCode)
        }

        let responseJson = try JsonParser.parse(response.body)
        guard let newAccessToken = JsonParser.extractString(
            atPath: record.state.accessTokenJsonPath,
            in: responseJson
        ), !newAccessToken.isEmpty else {
            throw AuthRefreshError.missingAccessTokenInResponse
        }

        let newRefreshToken = JsonParser.extractString(
            atPath: record.state.refreshTokenJsonPath,
            in: responseJson
        )

        return try vault.updateTokens(
            accessToken: newAccessToken,
            refreshToken: newRefreshToken
        )
    }

    // MARK: - Cross-Process Timed POSIX `flock`

    private func acquireTimedFlock(url: URL, timeoutMs: Int64) async throws -> Int32 {
        let parent = url.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)

        let fd = open(url.path, O_CREAT | O_RDWR, S_IRUSR | S_IWUSR)
        guard fd >= 0 else {
            throw AuthRefreshError.lockTimeout
        }

        let deadline = Date().addingTimeInterval(Double(max(100, timeoutMs)) / 1000.0)
        while true {
            if flock(fd, LOCK_EX | LOCK_NB) == 0 {
                return fd
            }
            if errno != EWOULDBLOCK && errno != EINTR {
                close(fd)
                throw AuthRefreshError.lockTimeout
            }
            if Date() >= deadline {
                close(fd)
                throw AuthRefreshError.lockTimeout
            }
            try await Task.sleep(nanoseconds: 15_000_000) // 15 ms poll
        }
    }

    private func releaseFlock(fd: Int32) {
        flock(fd, LOCK_UN)
        close(fd)
    }

    private static let defaultTransport: AuthRefreshTransport = { request in
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let (data, response) = try await session.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        return (status, data)
    }
}
