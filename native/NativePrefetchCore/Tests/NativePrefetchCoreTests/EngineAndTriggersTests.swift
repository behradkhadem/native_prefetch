import Foundation
import XCTest
@testable import NativePrefetchCore

private final class MockHttpTransport: NativePrefetchHttpTransport, @unchecked Sendable {
    private let handler: @Sendable (URLRequest, Int, TimeInterval) async throws -> NativeHttpResponse

    init(_ handler: @escaping @Sendable (URLRequest, Int, TimeInterval) async throws -> NativeHttpResponse) {
        self.handler = handler
    }

    func execute(
        request: URLRequest,
        maxBodyBytes: Int,
        timeoutSeconds: TimeInterval
    ) async throws -> NativeHttpResponse {
        try await handler(request, maxBodyBytes, timeoutSeconds)
    }
}

final class EngineAndTriggersTests: XCTestCase {
    private var tempRoot: URL!
    private var store: NpfDiskStore!
    private var vault: NativePrefetchVault!
    private var coordinator: AuthRefreshCoordinator!

    override func setUpWithError() throws {
        NativePrefetchHooks.shared.reset()
        tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("npf_engine_tests_\(UUID().uuidString)", isDirectory: true)
        store = NpfDiskStore(
            configRoot: tempRoot.appendingPathComponent("config", isDirectory: true),
            cacheRoot: tempRoot.appendingPathComponent("cache", isDirectory: true)
        )
        try store.ensureDirectories()
        vault = NativePrefetchVault(storage: InMemoryKeychainStorage())
        coordinator = AuthRefreshCoordinator(vault: vault, lockFileUrl: store.authLockFileUrl)
    }

    override func tearDownWithError() throws {
        NativePrefetchHooks.shared.reset()
        try? FileManager.default.removeItem(at: tempRoot)
    }

    private func writeSampleManifest(allowRefreshInExtension: Bool = false) throws {
        let json = """
        {
          "schemaVersion": 1,
          "manifestSha256": "hash_v1",
          "config": {
            "maxCacheSizeMb": 50,
            "allowTokenRefreshInExtension": \(allowRefreshInExtension ? "true" : "false"),
            "enableDebugLogs": true,
            "encryptBodiesAtRest": true
          },
          "userScope": "anonymous",
          "endpoints": [
            {
              "id": "chat_thread",
              "method": "GET",
              "trigger": "on_push",
              "urlTemplate": "https://api.example.com/v1/threads/{threadId}/messages",
              "ttlSeconds": 1800,
              "requiresAuth": false,
              "varyHeaders": ["Accept-Language"],
              "paramValidators": { "threadId": "^[0-9a-fA-F-]{2,64}$" },
              "minRefreshGapSeconds": 60
            },
            {
              "id": "search_post",
              "method": "POST",
              "trigger": "on_push",
              "urlTemplate": "https://api.example.com/v1/search",
              "ttlSeconds": 600,
              "requiresAuth": false,
              "bodyTemplate": { "query": "{q}", "limit": 10 }
            }
          ]
        }
        """
        try store.writeManifestIfChanged(manifestJson: json, manifestSha256: "hash_v1")
        try store.writeRuntimeHeaders(["Accept-Language": "en-US"])
    }

    func testSsrfAndParamValidationRejectsMaliciousInputs() async throws {
        try writeSampleManifest()
        let transport = MockHttpTransport { _, _, _ in
            XCTFail("Network must not be called for invalid params or unknown endpoints")
            return NativeHttpResponse(statusCode: 200, headers: [:], body: Data())
        }
        let engine = NativePrefetchEngine(diskStore: store, vault: vault, authCoordinator: coordinator, transport: transport)

        let unknown = await engine.prefetchEndpoint(endpointId: "https://evil.com/steal", params: [:], source: "ios_nse")
        XCTAssertEqual(unknown.errorCode, "err_unknown_endpoint")

        let traversal = await engine.prefetchEndpoint(endpointId: "chat_thread", params: ["threadId": "../admin"], source: "ios_nse")
        XCTAssertEqual(traversal.errorCode, "err_invalid_param")
    }

    func testHeaderSanitizationAndCooldownAndBackoff() async throws {
        try writeSampleManifest()
        let nowHolder = NSLock()
        let currentNowMs: Int64 = 1_700_000_000_000

        let transport = MockHttpTransport { req, _, _ in
            if req.url?.path.contains("threads/ab12") == true {
                return NativeHttpResponse(
                    statusCode: 200,
                    headers: [
                        "Content-Type": ["application/json"],
                        "Set-Cookie": ["session=secret"],
                        "Set-Cookie2": ["session2=secret"],
                        "Connection": ["keep-alive"],
                        "Transfer-Encoding": ["chunked"],
                        "ETag": ["\"etag1\""]
                    ],
                    body: Data("{\"items\":[]}".utf8)
                )
            }
            return NativeHttpResponse(statusCode: 429, headers: ["Retry-After": ["120"]], body: Data())
        }

        let engine = NativePrefetchEngine(
            diskStore: store,
            vault: vault,
            authCoordinator: coordinator,
            transport: transport,
            clockMs: {
                nowHolder.lock()
                defer { nowHolder.unlock() }
                return currentNowMs
            }
        )

        // 1. 200 OK persists sanitized headers (no Set-Cookie / hop-by-hop)
        let ok = await engine.prefetchEndpoint(endpointId: "chat_thread", params: ["threadId": "ab12"], source: "ios_nse", inExtension: true)
        XCTAssertEqual(ok.outcome, "ok_200")
        XCTAssertEqual(ok.statusCode, 200)

        let canonical = try RequestCanonicalizer.canonicalize(
            method: "GET",
            url: "https://api.example.com/v1/threads/ab12/messages",
            varyHeaders: ["Accept-Language"],
            requestHeaders: ["Accept-Language": "en-US"]
        )
        let dek = try vault.getOrCreateDek()
        let entry = try XCTUnwrap(try store.readEntry(for: canonical.cacheKey, dek: dek))
        XCTAssertNil(entry.metadata.headers["set-cookie"])
        XCTAssertNil(entry.metadata.headers["set-cookie2"])
        XCTAssertNil(entry.metadata.headers["connection"])
        XCTAssertNil(entry.metadata.headers["transfer-encoding"])
        XCTAssertEqual(entry.metadata.headers["content-type"], ["application/json"])

        // 2. Immediate repeat hits freshness cooldown (`minRefreshGapSeconds = 60`)
        let cooled = await engine.prefetchEndpoint(endpointId: "chat_thread", params: ["threadId": "ab12"], source: "ios_nse", inExtension: true)
        XCTAssertEqual(cooled.errorCode, "skip_cooldown")

        // 3. 429 Retry-After triggers host backoff
        let throttled = await engine.prefetchEndpoint(endpointId: "search_post", params: ["q": "hello"], source: "ios_nse", inExtension: true)
        XCTAssertEqual(throttled.statusCode, 429)

        let skipped = await engine.prefetchEndpoint(endpointId: "search_post", params: ["q": "hello"], source: "ios_nse", inExtension: true)
        XCTAssertEqual(skipped.errorCode, "skip_host_backoff")
    }

    func testNse2MbBodyLimitAndInvalidateBeforeFetch() async throws {
        try writeSampleManifest()
        // Seed an existing entry under `chat_thread` that should be invalidated before fetch.
        let seedKey = RequestCanonicalizer.sha256Hex("seed_old")
        let seedMeta = NpfMetadata(
            endpointId: "chat_thread",
            userScope: "anonymous",
            method: "GET",
            normalizedUrl: "https://api.example.com/v1/threads/old/messages",
            statusCode: 200,
            headers: [:],
            fetchedAtMs: 1_000,
            expiresAtMs: 9_999_999_999_999,
            source: "ios_nse"
        )
        try store.writeEntry(cacheKey: seedKey, metadata: seedMeta, body: Data("old".utf8), dek: nil)

        let transport = MockHttpTransport { _, maxBodyBytes, _ in
            XCTAssertEqual(maxBodyBytes, NativePrefetchEngine.nseMaxBodyBytes, "NSE must enforce 2 MB body cap")
            throw HttpTransportError.bodyTooLarge(maxBytes: maxBodyBytes)
        }
        let engine = NativePrefetchEngine(diskStore: store, vault: vault, authCoordinator: coordinator, transport: transport)

        let exp = expectation(description: "NSE payload completes")
        let payload = PushPrefetchPayload(
            endpoints: [PushEndpointRequest(id: "chat_thread", params: ["threadId": "cd34"])],
            invalidate: ["chat_thread"],
            maxWaitMs: 2000,
            jitterMs: 0
        )

        NativePrefetchExtension.runPayload(payload: payload, engine: engine, source: "ios_nse", inExtension: true) { results in
            XCTAssertEqual(results.count, 1)
            XCTAssertEqual(results.first?.errorCode, "err_body_too_large")
            exp.fulfill()
        }

        await fulfillment(of: [exp], timeout: 5.0)
        XCTAssertNil(try store.readEntry(for: seedKey, dek: nil), "invalidate list must clear old entries before fetch")
    }
}
