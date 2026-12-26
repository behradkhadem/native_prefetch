import Foundation

/// Raw HTTP response returned by `NativePrefetchHttpTransport`.
public struct NativeHttpResponse: Sendable {
    public let statusCode: Int
    public let headers: [String: [String]]
    public let body: Data

    public init(statusCode: Int, headers: [String: [String]], body: Data) {
        self.statusCode = statusCode
        self.headers = headers
        self.body = body
    }

    public func firstHeader(_ name: String) -> String? {
        let lower = name.lowercased()
        for (k, v) in headers where k.lowercased() == lower {
            return v.first
        }
        return nil
    }
}

/// Errors raised by `NativePrefetchHttpTransport`.
public enum HttpTransportError: Error, Equatable, LocalizedError {
    case bodyTooLarge(maxBytes: Int)
    case timeout
    case cancelled
    case network(String)

    public var errorDescription: String? {
        switch self {
        case .bodyTooLarge(let maxBytes): return "Response body exceeded \(maxBytes) byte cap."
        case .timeout: return "HTTP request timed out."
        case .cancelled: return "HTTP request was cancelled."
        case .network(let msg): return "Network error: \(msg)"
        }
    }
}

/// Pluggable HTTP transport for `NativePrefetchEngine`.
public protocol NativePrefetchHttpTransport: Sendable {
    func execute(
        request: URLRequest,
        maxBodyBytes: Int,
        timeoutSeconds: TimeInterval
    ) async throws -> NativeHttpResponse
}

/// Production `URLSession` transport using `.ephemeral` configuration (`urlCache = nil`)
/// and streaming byte-cap enforcement via `URLSession.bytes(for:)` so oversized responses
/// are aborted immediately without exceeding Apple's 24 MB NSE memory ceiling.
public final class URLSessionHttpTransport: NativePrefetchHttpTransport, @unchecked Sendable {
    private let session: URLSession

    public init(configuration: URLSessionConfiguration? = nil) {
        let cfg = configuration ?? URLSessionConfiguration.ephemeral
        cfg.urlCache = nil
        cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        cfg.httpCookieAcceptPolicy = .never
        cfg.httpShouldSetCookies = false
        self.session = URLSession(configuration: cfg)
    }

    public func execute(
        request: URLRequest,
        maxBodyBytes: Int,
        timeoutSeconds: TimeInterval
    ) async throws -> NativeHttpResponse {
        var req = request
        req.timeoutInterval = timeoutSeconds

        do {
            let (asyncBytes, response) = try await session.bytes(for: req)
            guard let httpResp = response as? HTTPURLResponse else {
                throw HttpTransportError.network("Non-HTTP response received.")
            }

            if httpResp.expectedContentLength > 0 && Int64(maxBodyBytes) < httpResp.expectedContentLength {
                throw HttpTransportError.bodyTooLarge(maxBytes: maxBodyBytes)
            }

            var buffer = Data()
            if httpResp.expectedContentLength > 0 {
                buffer.reserveCapacity(min(Int(httpResp.expectedContentLength), maxBodyBytes))
            }

            for try await byte in asyncBytes {
                if buffer.count >= maxBodyBytes {
                    throw HttpTransportError.bodyTooLarge(maxBytes: maxBodyBytes)
                }
                buffer.append(byte)
            }

            var headers: [String: [String]] = [:]
            for (k, v) in httpResp.allHeaderFields {
                let keyStr = String(describing: k).lowercased()
                let valStr = String(describing: v)
                headers[keyStr, default: []].append(valStr)
            }

            return NativeHttpResponse(
                statusCode: httpResp.statusCode,
                headers: headers,
                body: buffer
            )
        } catch let err as HttpTransportError {
            throw err
        } catch is CancellationError {
            throw HttpTransportError.cancelled
        } catch let urlErr as URLError where urlErr.code == .timedOut {
            throw HttpTransportError.timeout
        } catch let urlErr as URLError where urlErr.code == .cancelled {
            throw HttpTransportError.cancelled
        } catch {
            throw HttpTransportError.network(error.localizedDescription)
        }
    }

    public func cancelAll() {
        session.getAllTasks { tasks in
            for task in tasks {
                task.cancel()
            }
        }
    }
}

/// Lightweight Swift concurrency semaphore for bounding concurrent background fetches.
public actor AsyncSemaphore {
    private var permits: Int
    private var waiters: [CheckedContinuation<Void, Never>] = []

    public init(permits: Int) {
        self.permits = max(1, permits)
    }

    public func acquire() async {
        if permits > 0 {
            permits -= 1
            return
        }
        await withCheckedContinuation { continuation in
            waiters.append(continuation)
        }
    }

    public func release() {
        if !waiters.isEmpty {
            let next = waiters.removeFirst()
            next.resume()
        } else {
            permits += 1
        }
    }
}

/// Zero-engine pure-Swift HTTP prefetch execution engine (`docs/SPEC.md` §8–§9).
public final class NativePrefetchEngine: @unchecked Sendable {
    public static let defaultMaxBodyBytes = 5 * 1024 * 1024 // 5 MB
    public static let nseMaxBodyBytes = 2 * 1024 * 1024 // 2 MB
    public static let defaultParamPattern = "^[a-zA-Z0-9_-]{1,128}$"

    /// Denylisted response headers stripped before persisting `.npf` metadata (`docs/SPEC.md` §8.2).
    public static let strippedResponseHeaders: Set<String> = [
        "set-cookie",
        "set-cookie2",
        "connection",
        "keep-alive",
        "proxy-authenticate",
        "proxy-authorization",
        "te",
        "trailer",
        "transfer-encoding",
        "upgrade",
        "content-encoding",
        "content-length"
    ]

    private let diskStore: NpfDiskStore
    private let vault: NativePrefetchVault
    private let authCoordinator: AuthRefreshCoordinator
    private let transport: NativePrefetchHttpTransport
    private let clockMs: @Sendable () -> Int64

    public init(
        diskStore: NpfDiskStore,
        vault: NativePrefetchVault,
        authCoordinator: AuthRefreshCoordinator,
        transport: NativePrefetchHttpTransport = URLSessionHttpTransport(),
        clockMs: @escaping @Sendable () -> Int64 = { NpfDiskStore.currentEpochMs() }
    ) {
        self.diskStore = diskStore
        self.vault = vault
        self.authCoordinator = authCoordinator
        self.transport = transport
        self.clockMs = clockMs
    }

    /// Executes a single allowlisted endpoint prefetch with all security and operational safeguards.
    public func prefetchEndpoint(
        endpointId: String,
        params: [String: String] = [:],
        source: String,
        inExtension: Bool = false,
        maxBodyBytes: Int? = nil,
        timeoutSeconds: TimeInterval = 15.0,
        jitterOverrideMs: Int64? = nil
    ) async -> PrefetchTriggerResult {
        let startMs = clockMs()
        let effectiveMaxBodyBytes = maxBodyBytes ?? (inExtension ? Self.nseMaxBodyBytes : Self.defaultMaxBodyBytes)

        guard let manifest = diskStore.readManifest(),
              let endpoint = manifest.findEndpoint(id: endpointId)
        else {
            return recordResult(
                endpointId: endpointId,
                urlTemplate: "",
                source: source,
                outcome: "error",
                statusCode: nil,
                errorCode: "err_unknown_endpoint",
                bodyBytes: 0,
                startMs: startMs
            )
        }

        let redactedTemplate = redactUrlTemplate(endpoint.urlTemplate)

        // 1. Validate params against per-param regex or default strict regex (SSRF prevention).
        let builtUrl: String
        do {
            builtUrl = try substituteUrlTemplate(
                template: endpoint.urlTemplate,
                params: params,
                validators: endpoint.paramValidators
            )
        } catch {
            return recordResult(
                endpointId: endpointId,
                urlTemplate: redactedTemplate,
                source: source,
                outcome: "error",
                statusCode: nil,
                errorCode: "err_invalid_param",
                bodyBytes: 0,
                startMs: startMs
            )
        }

        // 2. Host circuit breaker check (`backoff.json`).
        if let host = URL(string: builtUrl)?.host?.lowercased(),
           diskStore.activeBackoff(forHost: host, nowMs: clockMs()) != nil
        {
            return recordResult(
                endpointId: endpointId,
                urlTemplate: redactedTemplate,
                source: source,
                outcome: "skipped",
                statusCode: nil,
                errorCode: "skip_host_backoff",
                bodyBytes: 0,
                startMs: startMs
            )
        }

        // 3. Build POST JSON AST body if configured.
        var bodyData: Data? = nil
        var bodyInput: CanonicalRequestBody? = nil
        var contentType: String? = nil
        if endpoint.method.uppercased() == "POST", let bodyTemplate = endpoint.bodyTemplate {
            do {
                try validateAllParams(params: params, validators: endpoint.paramValidators)
                let substituted = bodyTemplate.substitutingPlaceholders(params)
                let canonicalBody = try JcsSerializer.canonicalize(substituted)
                bodyData = Data(canonicalBody.utf8)
                bodyInput = .string(canonicalBody)
                contentType = "application/json"
            } catch {
                return recordResult(
                    endpointId: endpointId,
                    urlTemplate: redactedTemplate,
                    source: source,
                    outcome: "error",
                    statusCode: nil,
                    errorCode: "err_invalid_param",
                    bodyBytes: 0,
                    startMs: startMs
                )
            }
        }

        // 4. Merge runtime headers for `varyHeaders` parity and compute canonical cache key.
        let runtimeHeaders = diskStore.readRuntimeHeaders()
        let canonical: CanonicalizedRequest
        do {
            canonical = try RequestCanonicalizer.canonicalize(
                method: endpoint.method,
                url: builtUrl,
                body: bodyInput,
                contentType: contentType,
                varyHeaders: endpoint.varyHeaders,
                requestHeaders: runtimeHeaders,
                prehashedUserScope: manifest.userScope
            )
        } catch {
            return recordResult(
                endpointId: endpointId,
                urlTemplate: redactedTemplate,
                source: source,
                outcome: "error",
                statusCode: nil,
                errorCode: "err_invalid_param",
                bodyBytes: 0,
                startMs: startMs
            )
        }

        // 5. Freshness cooldown check.
        let existingMeta = diskStore.readMetadata(for: canonical.cacheKey)
        if let existingMeta, endpoint.minRefreshGapSeconds > 0 {
            let ageMs = clockMs() - existingMeta.fetchedAtMs
            if ageMs >= 0 && ageMs < endpoint.minRefreshGapSeconds * 1000 {
                return recordResult(
                    endpointId: endpointId,
                    urlTemplate: redactedTemplate,
                    source: source,
                    outcome: "skipped",
                    statusCode: nil,
                    errorCode: "skip_cooldown",
                    bodyBytes: 0,
                    startMs: startMs
                )
            }
        }

        // 6. Optional jitter (capped to remaining timeout budget).
        let effectiveJitterMs = jitterOverrideMs ?? endpoint.jitterMs
        if effectiveJitterMs > 0 {
            let cappedJitter = min(effectiveJitterMs, Int64(timeoutSeconds * 500))
            if cappedJitter > 0 {
                let delayMs = Int64.random(in: 0...cappedJitter)
                try? await Task.sleep(nanoseconds: UInt64(delayMs) * 1_000_000)
            }
        }

        // 7. Resolve DEK if encryption is enabled (handles pre-first-unlock gracefully).
        let dek: Data?
        if manifest.config.encryptBodiesAtRest {
            do {
                dek = try vault.getOrCreateDek()
            } catch VaultError.preFirstUnlock {
                return recordResult(
                    endpointId: endpointId,
                    urlTemplate: redactedTemplate,
                    source: source,
                    outcome: "skipped",
                    statusCode: nil,
                    errorCode: "skip_pre_first_unlock",
                    bodyBytes: 0,
                    startMs: startMs
                )
            } catch {
                return recordResult(
                    endpointId: endpointId,
                    urlTemplate: redactedTemplate,
                    source: source,
                    outcome: "error",
                    statusCode: nil,
                    errorCode: "err_keystore_reset",
                    bodyBytes: 0,
                    startMs: startMs
                )
            }
        } else {
            dek = nil
        }

        // 8. Execute HTTP request (with optional Mode 2 single 401 refresh + retry, and 304 ENOENT retry).
        return await executeWithAuthAndConditionalRetry(
            manifest: manifest,
            endpoint: endpoint,
            canonical: canonical,
            redactedTemplate: redactedTemplate,
            runtimeHeaders: runtimeHeaders,
            bodyData: bodyData,
            contentType: contentType,
            existingMeta: existingMeta,
            dek: dek,
            source: source,
            inExtension: inExtension,
            maxBodyBytes: effectiveMaxBodyBytes,
            timeoutSeconds: timeoutSeconds,
            startMs: startMs
        )
    }

    /// Executes a batch of push endpoints with bounded concurrency (`2` in NSE, `3` in background).
    public func prefetchBatch(
        requests: [PushEndpointRequest],
        invalidateEndpoints: [String] = [],
        source: String,
        inExtension: Bool,
        maxConcurrency: Int? = nil,
        timeoutSeconds: TimeInterval = 15.0,
        jitterMs: Int64 = 0
    ) async -> [PrefetchTriggerResult] {
        // Spec §7.1: `invalidate` MUST execute BEFORE fetching `endpoints`.
        for endpointId in invalidateEndpoints {
            diskStore.invalidateEndpoint(endpointId)
        }
        guard !requests.isEmpty else { return [] }

        let limit = maxConcurrency ?? (inExtension ? 2 : 3)
        let semaphore = AsyncSemaphore(permits: limit)

        return await withTaskGroup(of: (Int, PrefetchTriggerResult).self) { group in
            for (index, req) in requests.enumerated() {
                group.addTask {
                    await semaphore.acquire()
                    defer { Task { await semaphore.release() } }
                    let res = await self.prefetchEndpoint(
                        endpointId: req.id,
                        params: req.params,
                        source: source,
                        inExtension: inExtension,
                        timeoutSeconds: timeoutSeconds,
                        jitterOverrideMs: jitterMs > 0 ? jitterMs : nil
                    )
                    return (index, res)
                }
            }
            var indexed: [(Int, PrefetchTriggerResult)] = []
            for await pair in group {
                indexed.append(pair)
            }
            return indexed.sorted { $0.0 < $1.0 }.map { $0.1 }
        }
    }

    // MARK: - Internal Execution Pipeline

    private func executeWithAuthAndConditionalRetry(
        manifest: PrefetchManifest,
        endpoint: PrefetchEndpointConfig,
        canonical: CanonicalizedRequest,
        redactedTemplate: String,
        runtimeHeaders: [String: String],
        bodyData: Data?,
        contentType: String?,
        existingMeta: NpfMetadata?,
        dek: Data?,
        source: String,
        inExtension: Bool,
        maxBodyBytes: Int,
        timeoutSeconds: TimeInterval,
        startMs: Int64
    ) async -> PrefetchTriggerResult {
        var didRetry401 = false
        var didRetry304Unlinked = false
        var useConditionalHeaders = true

        while true {
            var tokenGenerationAtAttempt: Int64 = 0
            let authHeaders: [String: String]
            if endpoint.requiresAuth {
                do {
                    let resolved = try await resolveAuthHeaders(endpointId: endpoint.id)
                    authHeaders = resolved.headers
                    tokenGenerationAtAttempt = resolved.tokenGeneration
                } catch VaultError.preFirstUnlock {
                    return recordResult(
                        endpointId: endpoint.id,
                        urlTemplate: redactedTemplate,
                        source: source,
                        outcome: "skipped",
                        statusCode: nil,
                        errorCode: "skip_pre_first_unlock",
                        bodyBytes: 0,
                        startMs: startMs
                    )
                } catch {
                    return recordResult(
                        endpointId: endpoint.id,
                        urlTemplate: redactedTemplate,
                        source: source,
                        outcome: "error",
                        statusCode: nil,
                        errorCode: "err_auth_refresh_failed",
                        bodyBytes: 0,
                        startMs: startMs
                    )
                }
            } else {
                authHeaders = [:]
            }

            guard let url = URL(string: canonical.normalizedUrl) else {
                return recordResult(
                    endpointId: endpoint.id,
                    urlTemplate: redactedTemplate,
                    source: source,
                    outcome: "error",
                    statusCode: nil,
                    errorCode: "err_invalid_param",
                    bodyBytes: 0,
                    startMs: startMs
                )
            }

            var urlRequest = URLRequest(url: url)
            urlRequest.httpMethod = canonical.method
            if let bodyData {
                urlRequest.httpBody = bodyData
            }
            if let contentType {
                urlRequest.setValue(contentType, forHTTPHeaderField: "Content-Type")
            }
            for (k, v) in runtimeHeaders {
                urlRequest.setValue(v, forHTTPHeaderField: k)
            }
            for (k, v) in authHeaders {
                urlRequest.setValue(v, forHTTPHeaderField: k)
            }
            if useConditionalHeaders, let existingMeta {
                if let etag = existingMeta.etag, !etag.isEmpty {
                    urlRequest.setValue(etag, forHTTPHeaderField: "If-None-Match")
                }
                if let lastMod = existingMeta.lastModified, !lastMod.isEmpty {
                    urlRequest.setValue(lastMod, forHTTPHeaderField: "If-Modified-Since")
                }
            }

            if let signer = NativePrefetchHooks.shared.requestSigner {
                urlRequest = await withCheckedContinuation { cont in
                    signer.sign(request: urlRequest) { signed in
                        cont.resume(returning: signed)
                    }
                }
            }

            let response: NativeHttpResponse
            do {
                response = try await transport.execute(
                    request: urlRequest,
                    maxBodyBytes: maxBodyBytes,
                    timeoutSeconds: timeoutSeconds
                )
            } catch HttpTransportError.bodyTooLarge {
                return recordResult(
                    endpointId: endpoint.id,
                    urlTemplate: redactedTemplate,
                    source: source,
                    outcome: "error",
                    statusCode: nil,
                    errorCode: "err_body_too_large",
                    bodyBytes: 0,
                    startMs: startMs
                )
            } catch HttpTransportError.timeout {
                return recordResult(
                    endpointId: endpoint.id,
                    urlTemplate: redactedTemplate,
                    source: source,
                    outcome: "error",
                    statusCode: nil,
                    errorCode: "err_timeout",
                    bodyBytes: 0,
                    startMs: startMs
                )
            } catch {
                return recordResult(
                    endpointId: endpoint.id,
                    urlTemplate: redactedTemplate,
                    source: source,
                    outcome: "error",
                    statusCode: nil,
                    errorCode: "err_network",
                    bodyBytes: 0,
                    startMs: startMs
                )
            }

            let status = response.statusCode

            // Handle 401 Unauthorized in Mode 2 via single-flight AuthRefreshCoordinator.
            if status == 401 && endpoint.requiresAuth && !didRetry401 && tokenGenerationAtAttempt > 0 {
                didRetry401 = true
                do {
                    _ = try await authCoordinator.refreshAccessToken(
                        expectedGeneration: tokenGenerationAtAttempt,
                        inExtension: inExtension,
                        allowInExtension: manifest.config.allowTokenRefreshInExtension
                    )
                    continue
                } catch AuthRefreshError.skippedInExtension {
                    return recordResult(
                        endpointId: endpoint.id,
                        urlTemplate: redactedTemplate,
                        source: source,
                        outcome: "error",
                        statusCode: 401,
                        errorCode: "err_auth_nse_skip",
                        bodyBytes: 0,
                        startMs: startMs
                    )
                } catch {
                    return recordResult(
                        endpointId: endpoint.id,
                        urlTemplate: redactedTemplate,
                        source: source,
                        outcome: "error",
                        statusCode: 401,
                        errorCode: "err_auth_refresh_failed",
                        bodyBytes: 0,
                        startMs: startMs
                    )
                }
            }

            // Handle 429 Too Many Requests / 503 Service Unavailable host backoff.
            if status == 429 || status == 503 {
                if let host = url.host?.lowercased() {
                    let retrySeconds = Self.parseRetryAfterSeconds(
                        response.firstHeader("retry-after"),
                        nowMs: clockMs()
                    )
                    let untilMs = clockMs() + retrySeconds * 1000
                    try? diskStore.recordHostBackoff(host: host, backoffUntilMs: untilMs, reasonStatus: status)
                }
                return recordResult(
                    endpointId: endpoint.id,
                    urlTemplate: redactedTemplate,
                    source: source,
                    outcome: "error",
                    statusCode: status,
                    errorCode: status >= 500 ? "err_http_5xx" : "err_http_4xx",
                    bodyBytes: 0,
                    startMs: startMs
                )
            }

            // Handle 304 Not Modified.
            if status == 304 {
                let sanitized = Self.sanitizeResponseHeaders(response.headers)
                do {
                    let update = try diskStore.applyNotModified(
                        cacheKey: canonical.cacheKey,
                        responseHeaders: sanitized,
                        ttlSeconds: endpoint.ttlSeconds,
                        source: source,
                        dek: dek,
                        nowMs: clockMs()
                    )
                    switch update {
                    case .updated(let bodyBytes):
                        return recordResult(
                            endpointId: endpoint.id,
                            urlTemplate: redactedTemplate,
                            source: source,
                            outcome: "ok_304",
                            statusCode: 304,
                            errorCode: nil,
                            bodyBytes: Int64(bodyBytes),
                            startMs: startMs
                        )
                    case .missingOriginalEntry:
                        if !didRetry304Unlinked {
                            didRetry304Unlinked = true
                            useConditionalHeaders = false
                            continue
                        }
                        return recordResult(
                            endpointId: endpoint.id,
                            urlTemplate: redactedTemplate,
                            source: source,
                            outcome: "error",
                            statusCode: 304,
                            errorCode: "miss_304_unlinked",
                            bodyBytes: 0,
                            startMs: startMs
                        )
                    }
                } catch {
                    return recordResult(
                        endpointId: endpoint.id,
                        urlTemplate: redactedTemplate,
                        source: source,
                        outcome: "error",
                        statusCode: 304,
                        errorCode: "err_npf_corrupt_or_tampered",
                        bodyBytes: 0,
                        startMs: startMs
                    )
                }
            }

            // Handle 2xx success (persist atomic NPF1).
            if (200...299).contains(status) {
                let nowMs = clockMs()
                let sanitizedHeaders = Self.sanitizeResponseHeaders(response.headers)
                let metadata = NpfMetadata(
                    v: 1,
                    endpointId: endpoint.id,
                    userScope: canonical.userScope,
                    method: canonical.method,
                    normalizedUrl: canonical.normalizedUrl,
                    statusCode: status,
                    headers: sanitizedHeaders,
                    etag: sanitizedHeaders["etag"]?.first,
                    lastModified: sanitizedHeaders["last-modified"]?.first,
                    fetchedAtMs: nowMs,
                    expiresAtMs: nowMs + endpoint.ttlSeconds * 1000,
                    source: source
                )
                do {
                    try diskStore.writeEntry(
                        cacheKey: canonical.cacheKey,
                        metadata: metadata,
                        body: response.body,
                        dek: dek,
                        maxCacheSizeMb: manifest.config.maxCacheSizeMb,
                        nowMs: nowMs
                    )
                } catch {
                    return recordResult(
                        endpointId: endpoint.id,
                        urlTemplate: redactedTemplate,
                        source: source,
                        outcome: "error",
                        statusCode: status,
                        errorCode: "err_network",
                        bodyBytes: 0,
                        startMs: startMs
                    )
                }
                return recordResult(
                    endpointId: endpoint.id,
                    urlTemplate: redactedTemplate,
                    source: source,
                    outcome: "ok_200",
                    statusCode: status,
                    errorCode: nil,
                    bodyBytes: Int64(response.body.count),
                    startMs: startMs
                )
            }

            // Other 4xx / 5xx responses.
            return recordResult(
                endpointId: endpoint.id,
                urlTemplate: redactedTemplate,
                source: source,
                outcome: "error",
                statusCode: status,
                errorCode: status >= 500 ? "err_http_5xx" : "err_http_4xx",
                bodyBytes: 0,
                startMs: startMs
            )
        }
    }

    private func resolveAuthHeaders(endpointId: String) async throws -> (headers: [String: String], tokenGeneration: Int64) {
        // 1. Check Mode 1 pluggable NativeAuthProvider first.
        if let provider = NativePrefetchHooks.shared.authProvider {
            let dynamicHeaders: [String: String]? = await withCheckedContinuation { cont in
                provider.authHeaders(for: endpointId) { headers in
                    cont.resume(returning: headers)
                }
            }
            if let dynamicHeaders, !dynamicHeaders.isEmpty {
                return (dynamicHeaders, 0)
            }
        }

        // 2. Check Mode 2 managed OAuth2 vault.
        let snapshot = try vault.getAuthSnapshot()
        if let token = snapshot.accessToken, !token.isEmpty {
            return (["Authorization": "Bearer \(token)"], snapshot.tokenGeneration)
        }

        // 3. Fall back to Mode 1 static auth headers in vault.
        let staticHeaders = try vault.getStaticAuthHeaders()
        return (staticHeaders, 0)
    }

    // MARK: - Validation, Header Sanitization & Retry-After Helpers

    public static func sanitizeResponseHeaders(_ headers: [String: [String]]) -> [String: [String]] {
        var cleaned: [String: [String]] = [:]
        for (rawKey, values) in headers {
            let lower = rawKey.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if lower.isEmpty || strippedResponseHeaders.contains(lower) {
                continue
            }
            cleaned[lower] = values
        }
        return cleaned
    }

    public static func parseRetryAfterSeconds(_ headerValue: String?, nowMs: Int64) -> Int64 {
        guard let raw = headerValue?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return 60
        }
        if let delta = Int64(raw) {
            return max(1, min(delta, 3600))
        }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(abbreviation: "GMT")
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        if let date = formatter.date(from: raw) {
            let diff = Int64(date.timeIntervalSince1970) - (nowMs / 1000)
            return max(1, min(diff, 3600))
        }
        return 60
    }

    private func substituteUrlTemplate(
        template: String,
        params: [String: String],
        validators: [String: String]
    ) throws -> String {
        let regex = try NSRegularExpression(pattern: "\\{([a-zA-Z0-9_]+)\\}")
        let nsTemplate = template as NSString
        let matches = regex.matches(in: template, range: NSRange(location: 0, length: nsTemplate.length))

        var result = template
        for match in matches.reversed() {
            let nameRange = match.range(at: 1)
            let paramName = nsTemplate.substring(with: nameRange)
            guard let rawValue = params[paramName] else {
                throw CanonicalizerError.invalidUrl("Missing required param '\(paramName)'.")
            }
            try validateParam(name: paramName, value: rawValue, validators: validators)
            let encoded = RequestCanonicalizer.rfc3986PercentEncode(rawValue)
            if let swiftRange = Range(match.range, in: result) {
                result.replaceSubrange(swiftRange, with: encoded)
            }
        }
        return result
    }

    private func validateAllParams(params: [String: String], validators: [String: String]) throws {
        for (name, value) in params {
            try validateParam(name: name, value: value, validators: validators)
        }
    }

    private func validateParam(name: String, value: String, validators: [String: String]) throws {
        let pattern = validators[name] ?? Self.defaultParamPattern
        let regex = try NSRegularExpression(pattern: pattern)
        let range = NSRange(location: 0, length: (value as NSString).length)
        guard regex.firstMatch(in: value, range: range) != nil else {
            throw CanonicalizerError.invalidUrl("Param '\(name)' failed validation.")
        }
    }

    private func redactUrlTemplate(_ template: String) -> String {
        if let qIdx = template.firstIndex(of: "?") {
            return String(template[..<qIdx])
        }
        return template
    }

    private func recordResult(
        endpointId: String,
        urlTemplate: String,
        source: String,
        outcome: String,
        statusCode: Int?,
        errorCode: String?,
        bodyBytes: Int64,
        startMs: Int64
    ) -> PrefetchTriggerResult {
        let nowMs = clockMs()
        let latencyMs = max(0, nowMs - startMs)
        let logRecord = PrefetchLogRecord(
            timestampMs: nowMs,
            endpointId: endpointId,
            urlTemplateRedacted: urlTemplate,
            statusCode: statusCode,
            latencyMs: latencyMs,
            bodyBytes: bodyBytes,
            source: source,
            outcome: outcome,
            errorCode: errorCode
        )
        diskStore.writeLog(logRecord)
        return PrefetchTriggerResult(
            endpointId: endpointId,
            outcome: outcome,
            statusCode: statusCode,
            errorCode: errorCode,
            latencyMs: latencyMs,
            bodyBytes: bodyBytes
        )
    }
}
