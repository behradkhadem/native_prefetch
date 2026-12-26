import CryptoKit
import Foundation
import XCTest
@testable import NativePrefetchCore

final class NpfCodecAndStoreTests: XCTestCase {
    private var tempRoot: URL!
    private var store: NpfDiskStore!
    private var dek: Data!

    override func setUpWithError() throws {
        tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("npf_swift_tests_\(UUID().uuidString)", isDirectory: true)
        let configRoot = tempRoot.appendingPathComponent("config", isDirectory: true)
        let cacheRoot = tempRoot.appendingPathComponent("cache", isDirectory: true)
        store = NpfDiskStore(configRoot: configRoot, cacheRoot: cacheRoot)
        try store.ensureDirectories()
        dek = SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: tempRoot)
    }

    private func sampleMetadata(
        endpointId: String = "chat_thread",
        etag: String? = "\"v1\"",
        fetchedAtMs: Int64 = 1_700_000_000_000,
        expiresAtMs: Int64 = 1_700_001_800_000
    ) -> NpfMetadata {
        NpfMetadata(
            endpointId: endpointId,
            userScope: "anonymous",
            method: "GET",
            normalizedUrl: "https://api.example.com/v1/threads/42",
            statusCode: 200,
            headers: ["content-type": ["application/json"]],
            etag: etag,
            lastModified: "Mon, 21 Dec 2026 07:30:00 GMT",
            fetchedAtMs: fetchedAtMs,
            expiresAtMs: expiresAtMs,
            source: "ios_nse"
        )
    }

    func testUnencryptedAndEncryptedRoundTrip() throws {
        let meta = sampleMetadata()
        let body = Data("{\"messages\":[1,2,3]}".utf8)

        let plain = try NpfCodec.encode(metadata: meta, body: body, dek: nil)
        let decodedPlain = try NpfCodec.decode(plain, dek: nil)
        XCTAssertFalse(decodedPlain.isEncrypted)
        XCTAssertEqual(decodedPlain.metadata, meta)
        XCTAssertEqual(decodedPlain.body, body)

        let enc = try NpfCodec.encode(metadata: meta, body: body, dek: dek)
        let decodedEnc = try NpfCodec.decode(enc, dek: dek)
        XCTAssertTrue(decodedEnc.isEncrypted)
        XCTAssertEqual(decodedEnc.metadata, meta)
        XCTAssertEqual(decodedEnc.body, body)
    }

    func testAeadHeaderAndPayloadTamperFailsClosed() throws {
        let meta = sampleMetadata()
        let body = Data("secret-payload".utf8)
        let encoded = try NpfCodec.encode(metadata: meta, body: body, dek: dek)

        // 1. Tamper with magic byte
        var badMagic = encoded
        badMagic[0] ^= 0xFF
        XCTAssertThrowsError(try NpfCodec.decode(badMagic, dek: dek))

        // 2. Tamper with reserved flag bits
        var badFlags = encoded
        badFlags[4] = 0x01
        XCTAssertThrowsError(try NpfCodec.decode(badFlags, dek: dek))

        // 3. Tamper with metadata JSON (bound as AAD) — e.g. mutate a character in userScope/expiresAtMs
        var badMeta = encoded
        badMeta[20] ^= 0x01
        XCTAssertThrowsError(try NpfCodec.decode(badMeta, dek: dek))

        // 4. Tamper with GCM tag (last byte)
        var badTag = encoded
        badTag[badTag.count - 1] ^= 0x01
        XCTAssertThrowsError(try NpfCodec.decode(badTag, dek: dek))

        // 5. Wrong DEK fails closed
        let wrongDek = SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }
        XCTAssertThrowsError(try NpfCodec.decode(encoded, dek: wrongDek))
    }

    func test304NotModifiedMergesHeadersAndReencryptsWithFreshNonce() throws {
        let key = RequestCanonicalizer.sha256Hex("key_304")
        let meta = sampleMetadata(etag: "\"v1\"", fetchedAtMs: 1_000, expiresAtMs: 5_000)
        let body = Data("{\"ok\":true}".utf8)

        try store.writeEntry(cacheKey: key, metadata: meta, body: body, dek: dek, nowMs: 1_000)
        let beforeBytes = try Data(contentsOf: store.entryUrl(for: key))
        let (_, _, beforeHeaderEnd) = try NpfCodec.decodeMetadataOnly(beforeBytes)
        let beforeNonce = beforeBytes[beforeHeaderEnd..<(beforeHeaderEnd + NpfCodec.nonceLength)]

        let res = try store.applyNotModified(
            cacheKey: key,
            responseHeaders: [
                "ETag": ["\"v2\""],
                "Cache-Control": ["max-age=600"]
            ],
            ttlSeconds: 600,
            source: "ios_bg_task",
            dek: dek,
            nowMs: 2_000
        )
        XCTAssertEqual(res, .updated(bodyBytes: body.count))

        let afterBytes = try Data(contentsOf: store.entryUrl(for: key))
        let (_, _, afterHeaderEnd) = try NpfCodec.decodeMetadataOnly(afterBytes)
        let afterNonce = afterBytes[afterHeaderEnd..<(afterHeaderEnd + NpfCodec.nonceLength)]
        XCTAssertNotEqual(beforeNonce, afterNonce, "304 re-encryption MUST use a fresh 12-byte nonce")

        let decoded = try XCTUnwrap(try store.readEntry(for: key, dek: dek))
        XCTAssertEqual(decoded.body, body)
        XCTAssertEqual(decoded.metadata.etag, "\"v2\"")
        XCTAssertEqual(decoded.metadata.headers["cache-control"], ["max-age=600"])
        XCTAssertEqual(decoded.metadata.fetchedAtMs, 2_000)
        XCTAssertEqual(decoded.metadata.expiresAtMs, 602_000)
    }

    func testOkTagInvalidationAndManifestFastPath() throws {
        let key1 = RequestCanonicalizer.sha256Hex("ep1_a")
        let key2 = RequestCanonicalizer.sha256Hex("ep1_b")
        let keyOther = RequestCanonicalizer.sha256Hex("ep2_a")

        try store.writeEntry(cacheKey: key1, metadata: sampleMetadata(endpointId: "inbox"), body: Data("1".utf8), dek: nil, nowMs: 1000)
        try store.writeEntry(cacheKey: key2, metadata: sampleMetadata(endpointId: "inbox"), body: Data("2".utf8), dek: nil, nowMs: 1000)
        try store.writeEntry(cacheKey: keyOther, metadata: sampleMetadata(endpointId: "profile"), body: Data("3".utf8), dek: nil, nowMs: 1000)

        let removed = store.invalidateEndpoint("inbox")
        XCTAssertEqual(removed, 2)
        XCTAssertNil(try store.readEntry(for: key1, dek: nil))
        XCTAssertNil(try store.readEntry(for: key2, dek: nil))
        XCTAssertNotNil(try store.readEntry(for: keyOther, dek: nil))

        let manifestJson = "{\"schemaVersion\":1,\"manifestSha256\":\"abc123\",\"config\":{},\"userScope\":\"anonymous\",\"endpoints\":[]}"
        XCTAssertTrue(try store.writeManifestIfChanged(manifestJson: manifestJson, manifestSha256: "abc123"))
        XCTAssertFalse(try store.writeManifestIfChanged(manifestJson: manifestJson, manifestSha256: "abc123"))
    }

    func testLogCapAt200Files() {
        for i in 0..<215 {
            store.writeLog(
                PrefetchLogRecord(
                    timestampMs: Int64(1_700_000_000_000 + i),
                    endpointId: "feed",
                    urlTemplateRedacted: "https://api.example.com/v1/feed",
                    statusCode: 200,
                    latencyMs: 12,
                    bodyBytes: 128,
                    source: "ios_nse",
                    outcome: "ok_200"
                )
            )
        }
        let allLogs = store.readRecentLogs(limit: 200)
        XCTAssertEqual(allLogs.count, 200)
        XCTAssertEqual(allLogs.first?.timestampMs, 1_700_000_000_214)
    }
}
