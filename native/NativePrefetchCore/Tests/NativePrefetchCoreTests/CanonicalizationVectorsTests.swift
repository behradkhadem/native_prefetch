import Foundation
import XCTest
@testable import NativePrefetchCore

final class CanonicalizationVectorsTests: XCTestCase {
    private func loadVectorsFile() throws -> JsonValue {
        let thisFile = URL(fileURLWithPath: #filePath)
        let repoRoot = thisFile
            .deletingLastPathComponent() // NativePrefetchCoreTests
            .deletingLastPathComponent() // Tests
            .deletingLastPathComponent() // NativePrefetchCore
            .deletingLastPathComponent() // native
            .deletingLastPathComponent() // repo root
        let vectorsUrl = repoRoot.appendingPathComponent("spec/canonicalization_vectors.json")
        let data = try Data(contentsOf: vectorsUrl)
        return try JsonParser.parse(data)
    }

    func testAll86ConformanceVectors() throws {
        let root = try loadVectorsFile()
        guard let vectors = root.array(for: "vectors") else {
            XCTFail("Missing 'vectors' array in spec/canonicalization_vectors.json")
            return
        }
        XCTAssertGreaterThanOrEqual(vectors.count, 86, "Expected at least 86 conformance vectors")

        for vector in vectors {
            let id = vector.string(for: "id") ?? "<unknown>"
            guard let input = vector["input"], let expected = vector["expected"] else {
                XCTFail("Malformed vector '\(id)'")
                continue
            }

            let method = input.string(for: "method") ?? "GET"
            let url = input.string(for: "url") ?? ""
            let contentType = input.string(for: "contentType")
            let varyHeaders = input.array(for: "varyHeaders")?.compactMap { $0.stringValue } ?? []
            var requestHeaders: [String: String] = [:]
            if let hdrObj = input.object(for: "requestHeaders") {
                for (k, v) in hdrObj {
                    if let s = v.stringValue { requestHeaders[k] = s }
                }
            }
            let userId = input.string(for: "userId")

            let bodyInput: CanonicalRequestBody?
            if let rawBody = input["body"], rawBody != .null {
                if case .string(let s) = rawBody {
                    bodyInput = .string(s)
                } else {
                    bodyInput = .json(rawBody)
                }
            } else {
                bodyInput = nil
            }

            let actual = try RequestCanonicalizer.canonicalize(
                method: method,
                url: url,
                body: bodyInput,
                contentType: contentType,
                varyHeaders: varyHeaders,
                requestHeaders: requestHeaders,
                userId: userId
            )

            XCTAssertEqual(actual.method, expected.string(for: "method"), "method mismatch for \(id)")
            XCTAssertEqual(actual.normalizedUrl, expected.string(for: "normalizedUrl"), "normalizedUrl mismatch for \(id)")
            XCTAssertEqual(actual.bodySha256, expected.string(for: "bodySha256"), "bodySha256 mismatch for \(id)")
            XCTAssertEqual(actual.varyString, expected.string(for: "varyString"), "varyString mismatch for \(id)")
            XCTAssertEqual(actual.userScope, expected.string(for: "userScope"), "userScope mismatch for \(id)")
            XCTAssertEqual(actual.canonicalString, expected.string(for: "canonicalString"), "canonicalString mismatch for \(id)")
            XCTAssertEqual(actual.cacheKey, expected.string(for: "cacheKey"), "cacheKey mismatch for \(id)")
        }
    }

    func testInvalidJcsInputsAreRejected() throws {
        let root = try loadVectorsFile()
        guard let invalids = root.array(for: "invalid_jcs_json_inputs") else {
            return
        }
        XCTAssertFalse(invalids.isEmpty)
        for item in invalids {
            let raw: String?
            if let s = item.stringValue {
                raw = s
            } else {
                raw = item.string(for: "input")
            }
            guard let raw else { continue }
            XCTAssertThrowsError(try JcsSerializer.canonicalizeJsonString(raw), "Expected failure for invalid JCS input: \(raw)")
        }
    }

    func testNonFiniteNumbersRejected() {
        XCTAssertThrowsError(try JcsSerializer.canonicalize(.double(.nan)))
        XCTAssertThrowsError(try JcsSerializer.canonicalize(.double(.infinity)))
        XCTAssertThrowsError(try JcsSerializer.canonicalize(.double(-.infinity)))
    }
}
