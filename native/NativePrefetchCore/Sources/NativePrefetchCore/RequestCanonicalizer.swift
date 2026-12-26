import CryptoKit
import Foundation

/// Complete breakdown of a canonicalized HTTP request and its `.npf` cache key.
public struct CanonicalizedRequest: Equatable, Sendable {
    public let method: String
    public let normalizedUrl: String
    public let bodySha256: String
    public let varyString: String
    public let userScope: String
    public let canonicalString: String
    public let cacheKey: String
    public let jcsCanonicalBody: String?
    public let missingVaryHeaders: [String]

    public init(
        method: String,
        normalizedUrl: String,
        bodySha256: String,
        varyString: String,
        userScope: String,
        canonicalString: String,
        cacheKey: String,
        jcsCanonicalBody: String? = nil,
        missingVaryHeaders: [String] = []
    ) {
        self.method = method
        self.normalizedUrl = normalizedUrl
        self.bodySha256 = bodySha256
        self.varyString = varyString
        self.userScope = userScope
        self.canonicalString = canonicalString
        self.cacheKey = cacheKey
        self.jcsCanonicalBody = jcsCanonicalBody
        self.missingVaryHeaders = missingVaryHeaders
    }
}

/// Errors thrown during URL or request canonicalization.
public enum CanonicalizerError: Error, Equatable, LocalizedError {
    case invalidUrl(String)

    public var errorDescription: String? {
        switch self {
        case .invalidUrl(let msg): return "Invalid URL: \(msg)"
        }
    }
}

/// Request body input accepted by `RequestCanonicalizer`.
public enum CanonicalRequestBody: Sendable {
    case json(JsonValue)
    case string(String)
    case data(Data)
}

/// Deterministic URL, RFC 8785 JCS body, `Vary`, and user-scope canonicalizer.
///
/// Implements `docs/SPEC.md` §5.1 identically to Dart and Kotlin.
public enum RequestCanonicalizer {
    private static let hexUpper: [UInt8] = Array("0123456789ABCDEF".utf8)
    private static let hexLower: [UInt8] = Array("0123456789abcdef".utf8)

    public static func sha256Hex(_ data: Data) -> String {
        let digest = SHA256.hash(data: data)
        var out: [UInt8] = []
        out.reserveCapacity(64)
        for byte in digest {
            out.append(hexLower[Int(byte >> 4)])
            out.append(hexLower[Int(byte & 0x0F)])
        }
        return String(bytes: out, encoding: .ascii)!
    }

    public static func sha256Hex(_ text: String) -> String {
        sha256Hex(Data(text.utf8))
    }

    /// Computes the persisted `userScope` value (`"anonymous"` or SHA-256 hex).
    public static func hashUserScope(_ userId: String?) -> String {
        guard let userId, !userId.isEmpty else { return "anonymous" }
        return sha256Hex(userId)
    }

    /// Returns `true` if `contentType` denotes a JSON media type
    /// (`application/json` or any `+json` subtype, ignoring `; charset=...`).
    public static func isJsonContentType(_ contentType: String?) -> Bool {
        guard let contentType, !contentType.isEmpty else { return false }
        let essence: String
        if let semi = contentType.firstIndex(of: ";") {
            essence = String(contentType[..<semi]).trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        } else {
            essence = contentType.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        }
        return essence == "application/json" || essence.hasSuffix("+json")
    }

    /// Canonicalizes an HTTP request per `docs/SPEC.md` §5.1.
    public static func canonicalize(
        method: String,
        url: String,
        body: CanonicalRequestBody? = nil,
        contentType: String? = nil,
        varyHeaders: [String] = [],
        requestHeaders: [String: String] = [:],
        userId: String? = nil,
        prehashedUserScope: String? = nil
    ) throws -> CanonicalizedRequest {
        let normMethod = method.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        let normalizedUrl = try normalizeUrl(url)

        var bodySha256 = ""
        var jcsCanonicalBody: String? = nil

        if normMethod != "GET" && normMethod != "HEAD", let body {
            if isJsonContentType(contentType) {
                let jcs = try canonicalizeJsonBody(body)
                if !jcs.isEmpty {
                    jcsCanonicalBody = jcs
                    bodySha256 = sha256Hex(jcs)
                }
            } else {
                let rawData = extractRawData(body)
                if !rawData.isEmpty {
                    bodySha256 = sha256Hex(rawData)
                }
            }
        }

        let (varyString, missing) = canonicalizeVaryHeaders(varyHeaders, requestHeaders: requestHeaders)
        let userScope = prehashedUserScope ?? hashUserScope(userId)
        let canonicalString = "\(normMethod)|\(normalizedUrl)|\(bodySha256)|\(varyString)|\(userScope)"
        let cacheKey = sha256Hex(canonicalString)

        return CanonicalizedRequest(
            method: normMethod,
            normalizedUrl: normalizedUrl,
            bodySha256: bodySha256,
            varyString: varyString,
            userScope: userScope,
            canonicalString: canonicalString,
            cacheKey: cacheKey,
            jcsCanonicalBody: jcsCanonicalBody,
            missingVaryHeaders: missing
        )
    }

    /// Normalizes a URL per `docs/SPEC.md` §5.1 steps 2–6.
    public static func normalizeUrl(_ rawUrl: String) throws -> String {
        let withoutFragment: String
        if let hashIdx = rawUrl.firstIndex(of: "#") {
            withoutFragment = String(rawUrl[..<hashIdx])
        } else {
            withoutFragment = rawUrl
        }

        let beforeQuery: String
        let rawQuery: String?
        if let qIdx = withoutFragment.firstIndex(of: "?") {
            beforeQuery = String(withoutFragment[..<qIdx])
            rawQuery = String(withoutFragment[withoutFragment.index(after: qIdx)...])
        } else {
            beforeQuery = withoutFragment
            rawQuery = nil
        }

        guard let schemeRange = beforeQuery.range(of: "://"),
              schemeRange.lowerBound > beforeQuery.startIndex
        else {
            throw CanonicalizerError.invalidUrl("URL must include a scheme (e.g. https://): \(rawUrl)")
        }

        let scheme = String(beforeQuery[..<schemeRange.lowerBound]).lowercased()
        let afterScheme = String(beforeQuery[schemeRange.upperBound...])

        let rawAuthority: String
        let rawPath: String
        if let slashIdx = afterScheme.firstIndex(of: "/") {
            rawAuthority = String(afterScheme[..<slashIdx])
            rawPath = String(afterScheme[slashIdx...])
        } else {
            rawAuthority = afterScheme
            rawPath = ""
        }

        let normalizedAuthority = try normalizeAuthority(scheme: scheme, authority: rawAuthority)
        let normalizedPath = normalizePath(rawPath)
        let normalizedQuery = normalizeQuery(rawQuery)

        if normalizedQuery.isEmpty {
            return "\(scheme)://\(normalizedAuthority)\(normalizedPath)"
        } else {
            return "\(scheme)://\(normalizedAuthority)\(normalizedPath)?\(normalizedQuery)"
        }
    }

    /// Percent-encodes UTF-8 string strictly per RFC 3986 unreserved characters
    /// (`A-Z a-z 0-9 - . _ ~`) using uppercase hex escapes (`%XX`).
    public static func rfc3986PercentEncode(_ input: String) -> String {
        rfc3986PercentEncodeBytes(Array(input.utf8))
    }

    private static func normalizeAuthority(scheme: String, authority: String) throws -> String {
        let host: String
        var port: String? = nil

        if authority.hasPrefix("[") {
            guard let closeIdx = authority.firstIndex(of: "]") else {
                throw CanonicalizerError.invalidUrl("Invalid IPv6 host in authority: \(authority)")
            }
            host = String(authority[...closeIdx]).lowercased()
            let afterClose = authority.index(after: closeIdx)
            if afterClose < authority.endIndex && authority[afterClose] == ":" {
                port = String(authority[authority.index(after: afterClose)...])
            }
        } else if let colonIdx = authority.lastIndex(of: ":") {
            host = String(authority[..<colonIdx]).lowercased()
            port = String(authority[authority.index(after: colonIdx)...])
        } else {
            host = authority.lowercased()
        }

        guard let p = port, !p.isEmpty else {
            return host
        }
        if (scheme == "https" && p == "443") || (scheme == "http" && p == "80") {
            return host
        }
        return "\(host):\(p)"
    }

    private static func normalizePath(_ rawPath: String) -> String {
        if rawPath.isEmpty || rawPath == "/" { return "/" }
        var stack: [String] = []
        for segment in rawPath.split(separator: "/", omittingEmptySubsequences: false).map(String.init) {
            if segment.isEmpty || segment == "." { continue }
            if segment == ".." {
                if !stack.isEmpty { stack.removeLast() }
                continue
            }
            stack.append(segment)
        }
        return stack.isEmpty ? "/" : "/" + stack.joined(separator: "/")
    }

    private struct QueryPair {
        let encodedKey: String
        let encodedValue: String
        let keyUtf8: [UInt8]
        let valueUtf8: [UInt8]
    }

    private static func normalizeQuery(_ rawQuery: String?) -> String {
        guard let rawQuery, !rawQuery.isEmpty else { return "" }
        var pairs: [QueryPair] = []
        for part in rawQuery.split(separator: "&", omittingEmptySubsequences: false).map(String.init) {
            if part.isEmpty { continue }
            let rawKey: String
            let rawValue: String
            if let eqIdx = part.firstIndex(of: "=") {
                rawKey = String(part[..<eqIdx])
                rawValue = String(part[part.index(after: eqIdx)...])
            } else {
                rawKey = part
                rawValue = ""
            }

            let decodedKeyBytes = percentDecodeToBytes(rawKey)
            let decodedValueBytes = percentDecodeToBytes(rawValue)

            let encodedKey = rfc3986PercentEncodeBytes(decodedKeyBytes)
            let encodedValue = rfc3986PercentEncodeBytes(decodedValueBytes)

            pairs.append(
                QueryPair(
                    encodedKey: encodedKey,
                    encodedValue: encodedValue,
                    keyUtf8: Array(encodedKey.utf8),
                    valueUtf8: Array(encodedValue.utf8)
                )
            )
        }

        pairs.sort { a, b in
            if a.keyUtf8 != b.keyUtf8 {
                return a.keyUtf8.lexicographicallyPrecedes(b.keyUtf8)
            }
            return a.valueUtf8.lexicographicallyPrecedes(b.valueUtf8)
        }

        return pairs.map { "\($0.encodedKey)=\($0.encodedValue)" }.joined(separator: "&")
    }

    private static func percentDecodeToBytes(_ input: String) -> [UInt8] {
        let utf8 = Array(input.utf8)
        var out: [UInt8] = []
        out.reserveCapacity(utf8.count)
        var i = 0
        while i < utf8.count {
            if utf8[i] == 0x25, i + 2 < utf8.count, // '%'
               let hi = hexValue(utf8[i + 1]),
               let lo = hexValue(utf8[i + 2])
            {
                out.append((hi << 4) | lo)
                i += 3
            } else {
                out.append(utf8[i])
                i += 1
            }
        }
        return out
    }

    private static func rfc3986PercentEncodeBytes(_ bytes: [UInt8]) -> String {
        var out: [UInt8] = []
        out.reserveCapacity(bytes.count)
        for b in bytes {
            if isRfc3986Unreserved(b) {
                out.append(b)
            } else {
                out.append(0x25) // '%'
                out.append(hexUpper[Int(b >> 4)])
                out.append(hexUpper[Int(b & 0x0F)])
            }
        }
        return String(bytes: out, encoding: .ascii)!
    }

    private static func isRfc3986Unreserved(_ b: UInt8) -> Bool {
        (b >= 0x41 && b <= 0x5A) || // A-Z
            (b >= 0x61 && b <= 0x7A) || // a-z
            (b >= 0x30 && b <= 0x39) || // 0-9
            b == 0x2D || // -
            b == 0x2E || // .
            b == 0x5F || // _
            b == 0x7E // ~
    }

    private static func hexValue(_ b: UInt8) -> UInt8? {
        switch b {
        case 0x30...0x39: return b - 0x30
        case 0x41...0x46: return b - 0x41 + 10
        case 0x61...0x66: return b - 0x61 + 10
        default: return nil
        }
    }

    private static func canonicalizeJsonBody(_ body: CanonicalRequestBody) throws -> String {
        switch body {
        case .json(let value):
            return try JcsSerializer.canonicalize(value)
        case .string(let str):
            guard !str.isEmpty else { return "" }
            return try JcsSerializer.canonicalizeJsonString(str)
        case .data(let data):
            guard !data.isEmpty else { return "" }
            guard let str = String(data: data, encoding: .utf8) else {
                throw JcsFormatError.invalidSyntax("Body is not valid UTF-8.")
            }
            return try JcsSerializer.canonicalizeJsonString(str)
        }
    }

    private static func extractRawData(_ body: CanonicalRequestBody) -> Data {
        switch body {
        case .data(let data): return data
        case .string(let str): return Data(str.utf8)
        case .json(let value):
            return (try? JcsSerializer.canonicalizeToData(value)) ?? Data()
        }
    }

    private static func canonicalizeVaryHeaders(
        _ varyHeaders: [String],
        requestHeaders: [String: String]
    ) -> (String, [String]) {
        guard !varyHeaders.isEmpty else { return ("", []) }

        var lowerHeaders: [String: String] = Dictionary(minimumCapacity: requestHeaders.count)
        for (k, v) in requestHeaders {
            lowerHeaders[k.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()] = v
        }

        let uniqueSortedNames = Array(
            Set(varyHeaders.map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() })
        ).sorted()

        var parts: [String] = []
        parts.reserveCapacity(uniqueSortedNames.count)
        var missing: [String] = []

        for name in uniqueSortedNames {
            if let rawValue = lowerHeaders[name] {
                let normalized = collapseAsciiWhitespace(rawValue)
                parts.append("\(name)=\(normalized)")
            } else {
                missing.append(name)
                parts.append("\(name)=")
            }
        }
        return (parts.joined(separator: ";"), missing)
    }

    private static func collapseAsciiWhitespace(_ input: String) -> String {
        var scalars: [Unicode.Scalar] = []
        scalars.reserveCapacity(input.unicodeScalars.count)
        var inWhitespace = false
        for scalar in input.unicodeScalars {
            let v = scalar.value
            if v == 0x20 || v == 0x09 || v == 0x0D || v == 0x0A {
                if !scalars.isEmpty {
                    inWhitespace = true
                }
            } else {
                if inWhitespace {
                    scalars.append(Unicode.Scalar(0x20)!)
                    inWhitespace = false
                }
                scalars.append(scalar)
            }
        }
        return String(String.UnicodeScalarView(scalars))
    }
}
