import CryptoKit
import Foundation
import Security

/// Errors thrown by `NativePrefetchVault`.
public enum VaultError: Error, Equatable, LocalizedError {
    case preFirstUnlock
    case keychainStatus(OSStatus)
    case encodingError(String)

    public var errorDescription: String? {
        switch self {
        case .preFirstUnlock:
            return "Keychain item unavailable before first device unlock (errSecInteractionNotAllowed)."
        case .keychainStatus(let status):
            return "Keychain operation failed with OSStatus \(status)."
        case .encodingError(let msg):
            return "Vault serialization error: \(msg)"
        }
    }
}

/// Abstraction over Keychain persistence so macOS `swift test` can run deterministically
/// without requiring code-signed Keychain Access Group entitlements.
public protocol KeychainStorage: Sendable {
    func read(account: String) throws -> Data?
    func write(_ data: Data, account: String) throws
    func delete(account: String) throws
}

/// Production iOS/macOS Keychain storage using `kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`
/// and optional shared `kSecAttrAccessGroup`.
public final class SystemKeychainStorage: KeychainStorage, @unchecked Sendable {
    public let service: String
    public let accessGroup: String?

    public init(service: String = "dev.nativeprefetch.vault", accessGroup: String? = nil) {
        self.service = service
        self.accessGroup = (accessGroup?.isEmpty == true) ? nil : accessGroup
    }

    private func baseQuery(account: String) -> [String: Any] {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        if let accessGroup {
            query[kSecAttrAccessGroup as String] = accessGroup
        }
        return query
    }

    public func read(account: String) throws -> Data? {
        var query = baseQuery(account: account)
        query[kSecReturnData as String] = kCFBooleanTrue
        query[kSecMatchLimit as String] = kSecMatchLimitOne

        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound {
            return nil
        }
        if status == errSecInteractionNotAllowed {
            throw VaultError.preFirstUnlock
        }
        guard status == errSecSuccess else {
            throw VaultError.keychainStatus(status)
        }
        return result as? Data
    }

    public func write(_ data: Data, account: String) throws {
        var query = baseQuery(account: account)
        let updateAttrs: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        ]

        let updateStatus = SecItemUpdate(query as CFDictionary, updateAttrs as CFDictionary)
        if updateStatus == errSecSuccess {
            return
        }
        if updateStatus == errSecInteractionNotAllowed {
            throw VaultError.preFirstUnlock
        }
        if updateStatus == errSecItemNotFound {
            query[kSecValueData as String] = data
            query[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            let addStatus = SecItemAdd(query as CFDictionary, nil)
            if addStatus == errSecInteractionNotAllowed {
                throw VaultError.preFirstUnlock
            }
            guard addStatus == errSecSuccess else {
                throw VaultError.keychainStatus(addStatus)
            }
            return
        }
        throw VaultError.keychainStatus(updateStatus)
    }

    public func delete(account: String) throws {
        let status = SecItemDelete(baseQuery(account: account) as CFDictionary)
        if status == errSecSuccess || status == errSecItemNotFound {
            return
        }
        if status == errSecInteractionNotAllowed {
            throw VaultError.preFirstUnlock
        }
        throw VaultError.keychainStatus(status)
    }
}

/// Thread-safe in-memory Keychain backend for unit tests.
public final class InMemoryKeychainStorage: KeychainStorage, @unchecked Sendable {
    private let lock = NSLock()
    private var store: [String: Data] = [:]
    public var simulatePreFirstUnlock: Bool {
        get {
            lock.lock()
            defer { lock.unlock() }
            return _simulatePreFirstUnlock
        }
        set {
            lock.lock()
            defer { lock.unlock() }
            _simulatePreFirstUnlock = newValue
        }
    }
    private var _simulatePreFirstUnlock = false

    public init() {}

    public func read(account: String) throws -> Data? {
        lock.lock()
        defer { lock.unlock() }
        if _simulatePreFirstUnlock { throw VaultError.preFirstUnlock }
        return store[account]
    }

    public func write(_ data: Data, account: String) throws {
        lock.lock()
        defer { lock.unlock() }
        if _simulatePreFirstUnlock { throw VaultError.preFirstUnlock }
        store[account] = data
    }

    public func delete(account: String) throws {
        lock.lock()
        defer { lock.unlock() }
        if _simulatePreFirstUnlock { throw VaultError.preFirstUnlock }
        store.removeValue(forKey: account)
    }
}

/// Secure vault storing the 32-byte AES-256-GCM DEK, Mode 1 static auth headers,
/// and Mode 2 managed OAuth2 credentials + monotonic `tokenGeneration`.
public final class NativePrefetchVault: @unchecked Sendable {
    private static let accountDek = "dek_v1"
    private static let accountStaticHeaders = "static_headers_v1"
    private static let accountManagedAuth = "managed_auth_v1"

    private let storage: KeychainStorage
    private let lock = NSLock()

    public init(storage: KeychainStorage) {
        self.storage = storage
    }

    public convenience init(accessGroup: String?) {
        self.init(storage: SystemKeychainStorage(accessGroup: accessGroup))
    }

    /// Returns the persisted 32-byte DEK, generating and storing a new CSPRNG key if absent.
    public func getOrCreateDek() throws -> Data {
        lock.lock()
        defer { lock.unlock() }

        if let existing = try storage.read(account: Self.accountDek), existing.count == NpfCodec.dekLength {
            return existing
        }
        let key = SymmetricKey(size: .bits256)
        let dek = key.withUnsafeBytes { Data($0) }
        try storage.write(dek, account: Self.accountDek)
        return dek
    }

    /// Reads the existing DEK without creating one.
    public func readDek() throws -> Data? {
        lock.lock()
        defer { lock.unlock() }
        guard let existing = try storage.read(account: Self.accountDek),
              existing.count == NpfCodec.dekLength
        else {
            return nil
        }
        return existing
    }

    // MARK: - Mode 1 Static Auth Headers

    public func setStaticAuthHeaders(_ headers: [String: String]) throws {
        lock.lock()
        defer { lock.unlock() }
        var obj: [String: JsonValue] = Dictionary(minimumCapacity: headers.count)
        for (k, v) in headers {
            obj[k] = .string(v)
        }
        let json = try JcsSerializer.canonicalize(.object(obj))
        try storage.write(Data(json.utf8), account: Self.accountStaticHeaders)
    }

    public func getStaticAuthHeaders() throws -> [String: String] {
        lock.lock()
        defer { lock.unlock() }
        guard let data = try storage.read(account: Self.accountStaticHeaders),
              let str = String(data: data, encoding: .utf8),
              let obj = try? JsonParser.parseObject(str)
        else {
            return [:]
        }
        var out: [String: String] = Dictionary(minimumCapacity: obj.count)
        for (k, v) in obj {
            if let s = v.stringValue {
                out[k] = s
            }
        }
        return out
    }

    // MARK: - Mode 2 Managed OAuth2 Credentials

    @discardableResult
    public func setManagedAuth(_ state: ManagedAuthState) throws -> Int64 {
        lock.lock()
        defer { lock.unlock() }
        let currentGen = (try? readManagedAuthRecordUnlocked()?.generation) ?? 0
        let nextGen = currentGen + 1
        try writeManagedAuthRecordUnlocked(state: state, generation: nextGen)
        return nextGen
    }

    public func getManagedAuth() throws -> (state: ManagedAuthState, generation: Int64)? {
        lock.lock()
        defer { lock.unlock() }
        return try readManagedAuthRecordUnlocked()
    }

    public func getAuthSnapshot() throws -> AuthSnapshot {
        lock.lock()
        defer { lock.unlock() }
        if let rec = try readManagedAuthRecordUnlocked() {
            return AuthSnapshot(accessToken: rec.state.accessToken, tokenGeneration: rec.generation)
        }
        return AuthSnapshot(accessToken: nil, tokenGeneration: 0)
    }

    @discardableResult
    public func updateTokens(accessToken: String, refreshToken: String?) throws -> AuthSnapshot {
        lock.lock()
        defer { lock.unlock() }
        guard let current = try readManagedAuthRecordUnlocked() else {
            let newState = ManagedAuthState(accessToken: accessToken, refreshToken: refreshToken)
            try writeManagedAuthRecordUnlocked(state: newState, generation: 1)
            return AuthSnapshot(accessToken: accessToken, tokenGeneration: 1)
        }
        let updated = ManagedAuthState(
            accessToken: accessToken,
            refreshUrl: current.state.refreshUrl,
            refreshMethod: current.state.refreshMethod,
            refreshBodyTemplateJson: current.state.refreshBodyTemplateJson,
            refreshToken: refreshToken ?? current.state.refreshToken,
            accessTokenJsonPath: current.state.accessTokenJsonPath,
            refreshTokenJsonPath: current.state.refreshTokenJsonPath
        )
        let nextGen = current.generation + 1
        try writeManagedAuthRecordUnlocked(state: updated, generation: nextGen)
        return AuthSnapshot(accessToken: accessToken, tokenGeneration: nextGen)
    }

    public func clearAll() throws {
        lock.lock()
        defer { lock.unlock() }
        try storage.delete(account: Self.accountDek)
        try storage.delete(account: Self.accountStaticHeaders)
        try storage.delete(account: Self.accountManagedAuth)
    }

    // MARK: - Private Unlocked Serialization Helpers

    private func readManagedAuthRecordUnlocked() throws -> (state: ManagedAuthState, generation: Int64)? {
        guard let data = try storage.read(account: Self.accountManagedAuth),
              let str = String(data: data, encoding: .utf8),
              let root = try? JsonParser.parse(str),
              let accessToken = root.string(for: "accessToken")
        else {
            return nil
        }
        let state = ManagedAuthState(
            accessToken: accessToken,
            refreshUrl: root.string(for: "refreshUrl"),
            refreshMethod: root.string(for: "refreshMethod") ?? "POST",
            refreshBodyTemplateJson: root.string(for: "refreshBodyTemplateJson"),
            refreshToken: root.string(for: "refreshToken"),
            accessTokenJsonPath: root.string(for: "accessTokenJsonPath") ?? "access_token",
            refreshTokenJsonPath: root.string(for: "refreshTokenJsonPath") ?? "refresh_token"
        )
        let gen = root.int64(for: "tokenGeneration") ?? 1
        return (state, gen)
    }

    private func writeManagedAuthRecordUnlocked(state: ManagedAuthState, generation: Int64) throws {
        var dict: [String: JsonValue] = [
            "accessToken": .string(state.accessToken),
            "refreshMethod": .string(state.refreshMethod),
            "accessTokenJsonPath": .string(state.accessTokenJsonPath),
            "refreshTokenJsonPath": .string(state.refreshTokenJsonPath),
            "tokenGeneration": .int(generation)
        ]
        if let refreshUrl = state.refreshUrl { dict["refreshUrl"] = .string(refreshUrl) }
        if let refreshBody = state.refreshBodyTemplateJson { dict["refreshBodyTemplateJson"] = .string(refreshBody) }
        if let refreshToken = state.refreshToken { dict["refreshToken"] = .string(refreshToken) }

        let json = try JcsSerializer.canonicalize(.object(dict))
        try storage.write(Data(json.utf8), account: Self.accountManagedAuth)
    }
}
