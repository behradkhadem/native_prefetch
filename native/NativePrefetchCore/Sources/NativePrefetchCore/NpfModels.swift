import Foundation

/// Global configuration parsed from `manifest.json`.
public struct PrefetchGlobalConfig: Equatable, Sendable {
    public let maxCacheSizeMb: Int
    public let allowTokenRefreshInExtension: Bool
    public let enableDebugLogs: Bool
    public let encryptBodiesAtRest: Bool

    public init(
        maxCacheSizeMb: Int = 50,
        allowTokenRefreshInExtension: Bool = false,
        enableDebugLogs: Bool = false,
        encryptBodiesAtRest: Bool = true
    ) {
        self.maxCacheSizeMb = maxCacheSizeMb
        self.allowTokenRefreshInExtension = allowTokenRefreshInExtension
        self.enableDebugLogs = enableDebugLogs
        self.encryptBodiesAtRest = encryptBodiesAtRest
    }
}

/// Declarative endpoint allowlist entry parsed from `manifest.json`.
public struct PrefetchEndpointConfig: Equatable, Sendable {
    public let id: String
    public let method: String
    public let trigger: String
    public let urlTemplate: String
    public let ttlSeconds: Int64
    public let intervalSeconds: Int64?
    public let requiresAuth: Bool
    public let varyHeaders: [String]
    public let paramValidators: [String: String]
    public let bodyTemplate: JsonValue?
    public let jitterMs: Int64
    public let minRefreshGapSeconds: Int64

    public init(
        id: String,
        method: String = "GET",
        trigger: String = "on_push",
        urlTemplate: String,
        ttlSeconds: Int64 = 1800,
        intervalSeconds: Int64? = nil,
        requiresAuth: Bool = false,
        varyHeaders: [String] = [],
        paramValidators: [String: String] = [:],
        bodyTemplate: JsonValue? = nil,
        jitterMs: Int64 = 0,
        minRefreshGapSeconds: Int64 = 0
    ) {
        self.id = id
        self.method = method
        self.trigger = trigger
        self.urlTemplate = urlTemplate
        self.ttlSeconds = ttlSeconds
        self.intervalSeconds = intervalSeconds
        self.requiresAuth = requiresAuth
        self.varyHeaders = varyHeaders
        self.paramValidators = paramValidators
        self.bodyTemplate = bodyTemplate
        self.jitterMs = jitterMs
        self.minRefreshGapSeconds = minRefreshGapSeconds
    }
}

/// Complete `manifest.json` model.
public struct PrefetchManifest: Equatable, Sendable {
    public let schemaVersion: Int
    public let manifestSha256: String
    public let config: PrefetchGlobalConfig
    public let userScope: String
    public let endpoints: [PrefetchEndpointConfig]

    public init(
        schemaVersion: Int = 1,
        manifestSha256: String = "",
        config: PrefetchGlobalConfig = PrefetchGlobalConfig(),
        userScope: String = "anonymous",
        endpoints: [PrefetchEndpointConfig] = []
    ) {
        self.schemaVersion = schemaVersion
        self.manifestSha256 = manifestSha256
        self.config = config
        self.userScope = userScope
        self.endpoints = endpoints
    }

    public func findEndpoint(id: String) -> PrefetchEndpointConfig? {
        endpoints.first { $0.id == id }
    }

    public static func fromJsonString(_ json: String) throws -> PrefetchManifest {
        let root = try JsonParser.parse(json)
        guard case .object = root else {
            throw JcsFormatError.expectedObject
        }

        let schemaVersion = root.int(for: "schemaVersion") ?? 1
        let manifestSha256 = root.string(for: "manifestSha256") ?? ""
        let userScope = root.string(for: "userScope") ?? "anonymous"

        let config: PrefetchGlobalConfig
        if let cfgVal = root["config"], case .object = cfgVal {
            config = PrefetchGlobalConfig(
                maxCacheSizeMb: cfgVal.int(for: "maxCacheSizeMb") ?? 50,
                allowTokenRefreshInExtension: cfgVal.bool(for: "allowTokenRefreshInExtension") ?? false,
                enableDebugLogs: cfgVal.bool(for: "enableDebugLogs") ?? false,
                encryptBodiesAtRest: cfgVal.bool(for: "encryptBodiesAtRest") ?? true
            )
        } else {
            config = PrefetchGlobalConfig()
        }

        var endpoints: [PrefetchEndpointConfig] = []
        if let epArray = root.array(for: "endpoints") {
            for item in epArray {
                guard case .object = item,
                      let id = item.string(for: "id"),
                      let urlTemplate = item.string(for: "urlTemplate")
                else {
                    continue
                }
                let method = item.string(for: "method") ?? "GET"
                let trigger = item.string(for: "trigger") ?? "on_push"
                let ttlSeconds = item.int64(for: "ttlSeconds") ?? 1800
                let intervalSeconds = item.int64(for: "intervalSeconds")
                let requiresAuth = item.bool(for: "requiresAuth") ?? false
                let varyHeaders = item.array(for: "varyHeaders")?.compactMap { $0.stringValue } ?? []

                var validators: [String: String] = [:]
                if let valDict = item.object(for: "paramValidators") {
                    for (k, v) in valDict {
                        if let s = v.stringValue {
                            validators[k] = s
                        }
                    }
                }

                let bodyTemplate: JsonValue?
                if let bt = item["bodyTemplate"], case .object = bt {
                    bodyTemplate = bt
                } else {
                    bodyTemplate = nil
                }

                let jitterMs = item.int64(for: "jitterMs") ?? 0
                let minRefreshGapSeconds = item.int64(for: "minRefreshGapSeconds") ?? 0

                endpoints.append(
                    PrefetchEndpointConfig(
                        id: id,
                        method: method,
                        trigger: trigger,
                        urlTemplate: urlTemplate,
                        ttlSeconds: ttlSeconds,
                        intervalSeconds: intervalSeconds,
                        requiresAuth: requiresAuth,
                        varyHeaders: varyHeaders,
                        paramValidators: validators,
                        bodyTemplate: bodyTemplate,
                        jitterMs: jitterMs,
                        minRefreshGapSeconds: minRefreshGapSeconds
                    )
                )
            }
        }

        return PrefetchManifest(
            schemaVersion: schemaVersion,
            manifestSha256: manifestSha256,
            config: config,
            userScope: userScope,
            endpoints: endpoints
        )
    }
}

/// Metadata JSON header stored inside an `NPF1` file (`docs/SPEC.md` §4.2).
public struct NpfMetadata: Equatable, Sendable {
    public let v: Int
    public let endpointId: String
    public let userScope: String
    public let method: String
    public let normalizedUrl: String
    public let statusCode: Int
    public let headers: [String: [String]]
    public let etag: String?
    public let lastModified: String?
    public let fetchedAtMs: Int64
    public let expiresAtMs: Int64
    public let source: String

    public init(
        v: Int = 1,
        endpointId: String,
        userScope: String,
        method: String,
        normalizedUrl: String,
        statusCode: Int,
        headers: [String: [String]],
        etag: String? = nil,
        lastModified: String? = nil,
        fetchedAtMs: Int64,
        expiresAtMs: Int64,
        source: String
    ) {
        self.v = v
        self.endpointId = endpointId
        self.userScope = userScope
        self.method = method
        self.normalizedUrl = normalizedUrl
        self.statusCode = statusCode
        self.headers = headers
        self.etag = etag
        self.lastModified = lastModified
        self.fetchedAtMs = fetchedAtMs
        self.expiresAtMs = expiresAtMs
        self.source = source
    }

    public func toJsonValue() -> JsonValue {
        var headerEntries: [String: JsonValue] = Dictionary(minimumCapacity: headers.count)
        for (k, values) in headers {
            headerEntries[k.lowercased()] = .array(values.map { .string($0) })
        }
        var dict: [String: JsonValue] = [
            "v": .int(Int64(v)),
            "endpointId": .string(endpointId),
            "userScope": .string(userScope),
            "method": .string(method),
            "normalizedUrl": .string(normalizedUrl),
            "statusCode": .int(Int64(statusCode)),
            "headers": .object(headerEntries),
            "fetchedAtMs": .int(fetchedAtMs),
            "expiresAtMs": .int(expiresAtMs),
            "source": .string(source)
        ]
        if let etag { dict["etag"] = .string(etag) }
        if let lastModified { dict["lastModified"] = .string(lastModified) }
        return .object(dict)
    }

    public func toJsonString() throws -> String {
        try JcsSerializer.canonicalize(toJsonValue())
    }

    public static func fromJsonData(_ data: Data) throws -> NpfMetadata {
        let root = try JsonParser.parse(data)
        guard case .object = root else {
            throw NpfCodecError.corruptOrTampered("Metadata root is not a JSON object.")
        }
        guard let version = root.int(for: "v"), version == 1 else {
            throw NpfCodecError.corruptOrTampered("Unsupported NPF metadata version.")
        }
        guard let endpointId = root.string(for: "endpointId"),
              let userScope = root.string(for: "userScope"),
              let method = root.string(for: "method"),
              let normalizedUrl = root.string(for: "normalizedUrl"),
              let statusCode = root.int(for: "statusCode"),
              let fetchedAtMs = root.int64(for: "fetchedAtMs"),
              let expiresAtMs = root.int64(for: "expiresAtMs"),
              let source = root.string(for: "source")
        else {
            throw NpfCodecError.corruptOrTampered("Missing required NPF metadata fields.")
        }

        var headers: [String: [String]] = [:]
        if let rawHeaders = root.object(for: "headers") {
            for (k, v) in rawHeaders {
                if let arr = v.arrayValue {
                    headers[k.lowercased()] = arr.compactMap { $0.stringValue }
                } else if let str = v.stringValue {
                    headers[k.lowercased()] = [str]
                }
            }
        }

        return NpfMetadata(
            v: version,
            endpointId: endpointId,
            userScope: userScope,
            method: method,
            normalizedUrl: normalizedUrl,
            statusCode: statusCode,
            headers: headers,
            etag: root.string(for: "etag"),
            lastModified: root.string(for: "lastModified"),
            fetchedAtMs: fetchedAtMs,
            expiresAtMs: expiresAtMs,
            source: source
        )
    }
}

/// Decoded `NPF1` file contents.
public struct DecodedNpfEntry: Equatable, Sendable {
    public let metadata: NpfMetadata
    public let body: Data
    public let isEncrypted: Bool

    public init(metadata: NpfMetadata, body: Data, isEncrypted: Bool) {
        self.metadata = metadata
        self.body = body
        self.isEncrypted = isEncrypted
    }
}

/// Per-host `Retry-After` backoff record persisted in `backoff.json`.
public struct BackoffEntry: Equatable, Sendable {
    public let backoffUntilMs: Int64
    public let reasonStatus: Int

    public init(backoffUntilMs: Int64, reasonStatus: Int) {
        self.backoffUntilMs = backoffUntilMs
        self.reasonStatus = reasonStatus
    }
}

/// PII-redacted diagnostic log record persisted under `logs/<timestamp_ms>_<uuid>.json`.
public struct PrefetchLogRecord: Equatable, Sendable {
    public let timestampMs: Int64
    public let endpointId: String
    public let urlTemplateRedacted: String
    public let statusCode: Int?
    public let latencyMs: Int64
    public let bodyBytes: Int64
    public let source: String
    public let outcome: String
    public let errorCode: String?

    public init(
        timestampMs: Int64,
        endpointId: String,
        urlTemplateRedacted: String,
        statusCode: Int? = nil,
        latencyMs: Int64,
        bodyBytes: Int64,
        source: String,
        outcome: String,
        errorCode: String? = nil
    ) {
        self.timestampMs = timestampMs
        self.endpointId = endpointId
        self.urlTemplateRedacted = urlTemplateRedacted
        self.statusCode = statusCode
        self.latencyMs = latencyMs
        self.bodyBytes = bodyBytes
        self.source = source
        self.outcome = outcome
        self.errorCode = errorCode
    }

    public func toJsonString() throws -> String {
        var dict: [String: JsonValue] = [
            "timestampMs": .int(timestampMs),
            "endpointId": .string(endpointId),
            "urlTemplateRedacted": .string(urlTemplateRedacted),
            "latencyMs": .int(latencyMs),
            "bodyBytes": .int(bodyBytes),
            "source": .string(source),
            "outcome": .string(outcome)
        ]
        if let statusCode { dict["statusCode"] = .int(Int64(statusCode)) }
        if let errorCode { dict["errorCode"] = .string(errorCode) }
        return try JcsSerializer.canonicalize(.object(dict))
    }

    public static func fromJsonString(_ json: String) throws -> PrefetchLogRecord {
        let root = try JsonParser.parse(json)
        return PrefetchLogRecord(
            timestampMs: root.int64(for: "timestampMs") ?? 0,
            endpointId: root.string(for: "endpointId") ?? "",
            urlTemplateRedacted: root.string(for: "urlTemplateRedacted") ?? "",
            statusCode: root.int(for: "statusCode"),
            latencyMs: root.int64(for: "latencyMs") ?? 0,
            bodyBytes: root.int64(for: "bodyBytes") ?? 0,
            source: root.string(for: "source") ?? "",
            outcome: root.string(for: "outcome") ?? "",
            errorCode: root.string(for: "errorCode")
        )
    }
}

/// Summary statistics for the shared `.npf` cache and backoff state.
public struct PrefetchStats: Equatable, Sendable {
    public let entryCount: Int64
    public let totalCacheBytes: Int64
    public let backoffHostCount: Int64
    public let lastPrefetchTimestampMs: Int64?

    public init(
        entryCount: Int64,
        totalCacheBytes: Int64,
        backoffHostCount: Int64,
        lastPrefetchTimestampMs: Int64?
    ) {
        self.entryCount = entryCount
        self.totalCacheBytes = totalCacheBytes
        self.backoffHostCount = backoffHostCount
        self.lastPrefetchTimestampMs = lastPrefetchTimestampMs
    }
}

/// Outcome of a single endpoint prefetch execution.
public struct PrefetchTriggerResult: Equatable, Sendable {
    public let endpointId: String
    public let outcome: String
    public let statusCode: Int?
    public let errorCode: String?
    public let latencyMs: Int64
    public let bodyBytes: Int64

    public init(
        endpointId: String,
        outcome: String,
        statusCode: Int? = nil,
        errorCode: String? = nil,
        latencyMs: Int64,
        bodyBytes: Int64
    ) {
        self.endpointId = endpointId
        self.outcome = outcome
        self.statusCode = statusCode
        self.errorCode = errorCode
        self.latencyMs = latencyMs
        self.bodyBytes = bodyBytes
    }
}

/// Mode 2 managed OAuth2 credential and refresh configuration.
public struct ManagedAuthState: Equatable, Sendable {
    public let accessToken: String
    public let refreshUrl: String?
    public let refreshMethod: String
    public let refreshBodyTemplateJson: String?
    public let refreshToken: String?
    public let accessTokenJsonPath: String
    public let refreshTokenJsonPath: String

    public init(
        accessToken: String,
        refreshUrl: String? = nil,
        refreshMethod: String = "POST",
        refreshBodyTemplateJson: String? = nil,
        refreshToken: String? = nil,
        accessTokenJsonPath: String = "access_token",
        refreshTokenJsonPath: String = "refresh_token"
    ) {
        self.accessToken = accessToken
        self.refreshUrl = refreshUrl
        self.refreshMethod = refreshMethod
        self.refreshBodyTemplateJson = refreshBodyTemplateJson
        self.refreshToken = refreshToken
        self.accessTokenJsonPath = accessTokenJsonPath
        self.refreshTokenJsonPath = refreshTokenJsonPath
    }
}

/// Snapshot of Mode 2 native auth state.
public struct AuthSnapshot: Equatable, Sendable {
    public let accessToken: String?
    public let tokenGeneration: Int64

    public init(accessToken: String?, tokenGeneration: Int64) {
        self.accessToken = accessToken
        self.tokenGeneration = tokenGeneration
    }
}

/// Individual endpoint request inside a `"native_prefetch"` push payload.
public struct PushEndpointRequest: Equatable, Sendable {
    public let id: String
    public let params: [String: String]

    public init(id: String, params: [String: String] = [:]) {
        self.id = id
        self.params = params
    }
}

/// Standardized `"native_prefetch"` push payload (`docs/SPEC.md` §7.1).
public struct PushPrefetchPayload: Equatable, Sendable {
    public let endpoints: [PushEndpointRequest]
    public let invalidate: [String]
    public let maxWaitMs: Int64
    public let jitterMs: Int64

    public init(
        endpoints: [PushEndpointRequest],
        invalidate: [String] = [],
        maxWaitMs: Int64 = 2000,
        jitterMs: Int64 = 0
    ) {
        self.endpoints = endpoints
        self.invalidate = invalidate
        self.maxWaitMs = maxWaitMs
        self.jitterMs = jitterMs
    }

    public static func parse(fromUserInfo userInfo: [AnyHashable: Any], defaultMaxWaitMs: Int64 = 2000) -> PushPrefetchPayload? {
        guard let raw = userInfo["native_prefetch"] else { return nil }
        if let jsonStr = raw as? String {
            return parse(fromJsonString: jsonStr, defaultMaxWaitMs: defaultMaxWaitMs)
        }
        if let dict = raw as? [String: Any] {
            return parse(fromDictionary: dict, defaultMaxWaitMs: defaultMaxWaitMs)
        }
        return nil
    }

    public static func parse(fromJsonString json: String, defaultMaxWaitMs: Int64 = 2000) -> PushPrefetchPayload? {
        guard let root = try? JsonParser.parse(json), case .object = root else { return nil }

        let invalidate = root.array(for: "invalidate")?.compactMap { $0.stringValue } ?? []
        let rawMaxWait = root.int64(for: "max_wait_ms") ?? defaultMaxWaitMs
        let maxWaitMs = max(100, min(rawMaxWait, 5000))
        let jitterMs = max(0, root.int64(for: "jitter_ms") ?? 0)

        var endpoints: [PushEndpointRequest] = []
        if let arr = root.array(for: "endpoints") {
            for item in arr {
                guard let id = item.string(for: "id"), !id.isEmpty else { continue }
                var params: [String: String] = [:]
                if let pObj = item.object(for: "params") {
                    for (k, v) in pObj {
                        if let s = v.stringValue {
                            params[k] = s
                        } else if let n = v.int64Value {
                            params[k] = String(n)
                        } else if let b = v.boolValue {
                            params[k] = b ? "true" : "false"
                        }
                    }
                }
                endpoints.append(PushEndpointRequest(id: id, params: params))
            }
        }

        return PushPrefetchPayload(
            endpoints: endpoints,
            invalidate: invalidate,
            maxWaitMs: maxWaitMs,
            jitterMs: jitterMs
        )
    }

    private static func parse(fromDictionary dict: [String: Any], defaultMaxWaitMs: Int64) -> PushPrefetchPayload {
        let invalidate = (dict["invalidate"] as? [Any])?.compactMap { $0 as? String } ?? []
        let rawMaxWait: Int64
        if let num = dict["max_wait_ms"] as? NSNumber {
            rawMaxWait = num.int64Value
        } else {
            rawMaxWait = defaultMaxWaitMs
        }
        let maxWaitMs = max(100, min(rawMaxWait, 5000))

        let jitterMs: Int64
        if let num = dict["jitter_ms"] as? NSNumber {
            jitterMs = max(0, num.int64Value)
        } else {
            jitterMs = 0
        }

        var endpoints: [PushEndpointRequest] = []
        if let arr = dict["endpoints"] as? [[String: Any]] {
            for item in arr {
                guard let id = item["id"] as? String, !id.isEmpty else { continue }
                var params: [String: String] = [:]
                if let pDict = item["params"] as? [String: Any] {
                    for (k, v) in pDict {
                        if let s = v as? String {
                            params[k] = s
                        } else if let n = v as? NSNumber {
                            params[k] = n.stringValue
                        }
                    }
                }
                endpoints.append(PushEndpointRequest(id: id, params: params))
            }
        }

        return PushPrefetchPayload(
            endpoints: endpoints,
            invalidate: invalidate,
            maxWaitMs: maxWaitMs,
            jitterMs: jitterMs
        )
    }
}
