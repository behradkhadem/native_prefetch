import Foundation

/// Thrown when input cannot be parsed as valid RFC 8259 / I-JSON or serialized per RFC 8785 JCS.
public enum JcsFormatError: Error, Equatable, LocalizedError {
    case invalidSyntax(String)
    case nonFiniteNumber(String)
    case expectedObject
    case loneSurrogate(String)

    public var errorDescription: String? {
        switch self {
        case .invalidSyntax(let msg): return "Invalid JSON syntax: \(msg)"
        case .nonFiniteNumber(let msg): return "Non-finite number not allowed in RFC 8785 JCS: \(msg)"
        case .expectedObject: return "Expected JSON object."
        case .loneSurrogate(let msg): return "Lone UTF-16 surrogate not allowed in I-JSON: \(msg)"
        }
    }
}

/// Pure-Swift JSON AST used for strict RFC 8785 JCS canonicalization,
/// safe `bodyTemplate` placeholder substitution, and zero-`JSONSerialization`
/// parsing (avoiding `NSNumber` bool/int conflation and `\/` escaping).
public indirect enum JsonValue: Equatable, Sendable {
    case null
    case bool(Bool)
    case number(Double, Int64?)
    case string(String)
    case array([JsonValue])
    case object([String: JsonValue])

    public static func int(_ value: Int64) -> JsonValue {
        .number(Double(value), value)
    }

    public static func double(_ value: Double) -> JsonValue {
        .number(value, nil)
    }

    public var stringValue: String? {
        if case .string(let v) = self { return v }
        return nil
    }

    public var boolValue: Bool? {
        if case .bool(let v) = self { return v }
        return nil
    }

    public var int64Value: Int64? {
        if case .number(let d, let l) = self {
            return l ?? Int64(d)
        }
        return nil
    }

    public var intValue: Int? {
        int64Value.map { Int($0) }
    }

    public var doubleValue: Double? {
        if case .number(let d, _) = self { return d }
        return nil
    }

    public var arrayValue: [JsonValue]? {
        if case .array(let items) = self { return items }
        return nil
    }

    public var objectValue: [String: JsonValue]? {
        if case .object(let dict) = self { return dict }
        return nil
    }

    public subscript(key: String) -> JsonValue? {
        guard case .object(let dict) = self else { return nil }
        return dict[key]
    }

    public func string(for key: String) -> String? {
        self[key]?.stringValue
    }

    public func int64(for key: String) -> Int64? {
        self[key]?.int64Value
    }

    public func int(for key: String) -> Int? {
        self[key]?.intValue
    }

    public func bool(for key: String) -> Bool? {
        self[key]?.boolValue
    }

    public func object(for key: String) -> [String: JsonValue]? {
        self[key]?.objectValue
    }

    public func array(for key: String) -> [JsonValue]? {
        self[key]?.arrayValue
    }

    /// Recursively substitutes `{paramName}` placeholders in string leaves without
    /// raw string interpolation, preserving valid JSON AST structure.
    public func substitutingPlaceholders(_ params: [String: String]) -> JsonValue {
        switch self {
        case .string(let raw):
            var result = raw
            for (key, value) in params {
                let token = "{\(key)}"
                if result.contains(token) {
                    result = result.replacingOccurrences(of: token, with: value)
                }
            }
            return .string(result)
        case .array(let items):
            return .array(items.map { $0.substitutingPlaceholders(params) })
        case .object(let dict):
            var updated: [String: JsonValue] = Dictionary(minimumCapacity: dict.count)
            for (k, v) in dict {
                updated[k] = v.substitutingPlaceholders(params)
            }
            return .object(updated)
        case .null, .bool, .number:
            return self
        }
    }
}

/// Strict RFC 8259 / I-JSON (RFC 7493) parser producing `JsonValue`.
public enum JsonParser {
    public static func parse(_ input: String) throws -> JsonValue {
        var state = ParserState(input)
        state.skipWhitespace()
        let value = try state.parseValue()
        state.skipWhitespace()
        if !state.isAtEnd {
            throw JcsFormatError.invalidSyntax("Unexpected trailing character at byte offset \(state.pos).")
        }
        return value
    }

    public static func parse(_ data: Data) throws -> JsonValue {
        guard let str = String(data: data, encoding: .utf8) else {
            throw JcsFormatError.invalidSyntax("Input is not valid UTF-8.")
        }
        return try parse(str)
    }

    public static func parseObject(_ input: String) throws -> [String: JsonValue] {
        guard case .object(let dict) = try parse(input) else {
            throw JcsFormatError.expectedObject
        }
        return dict
    }

    /// Resolves a dot-separated path (e.g. `data.access_token`) in `root`.
    public static func extractString(atPath dotPath: String, in root: JsonValue) -> String? {
        guard !dotPath.isEmpty else { return nil }
        let segments = dotPath.split(separator: ".", omittingEmptySubsequences: false).map(String.init)
        var current: JsonValue? = root
        for segment in segments {
            switch current {
            case .object(let dict):
                current = dict[segment]
            case .array(let items):
                guard let idx = Int(segment), idx >= 0, idx < items.count else { return nil }
                current = items[idx]
            default:
                return nil
            }
        }
        return current?.stringValue
    }

    private struct ParserState {
        let bytes: [UInt8]
        var pos: Int = 0

        init(_ input: String) {
            self.bytes = Array(input.utf8)
        }

        var isAtEnd: Bool { pos >= bytes.count }

        mutating func skipWhitespace() {
            while pos < bytes.count {
                switch bytes[pos] {
                case 0x20, 0x09, 0x0D, 0x0A: // ' ', '\t', '\r', '\n'
                    pos += 1
                default:
                    return
                }
            }
        }

        mutating func parseValue() throws -> JsonValue {
            guard pos < bytes.count else {
                throw JcsFormatError.invalidSyntax("Unexpected end of JSON input.")
            }
            switch bytes[pos] {
            case 0x7B: // '{'
                return try parseObject()
            case 0x5B: // '['
                return try parseArray()
            case 0x22: // '"'
                return .string(try parseString())
            case 0x74: // 't'
                return try parseLiteral([0x74, 0x72, 0x75, 0x65], value: .bool(true))
            case 0x66: // 'f'
                return try parseLiteral([0x66, 0x61, 0x6C, 0x73, 0x65], value: .bool(false))
            case 0x6E: // 'n'
                return try parseLiteral([0x6E, 0x75, 0x6C, 0x6C], value: .null)
            case 0x2D, 0x30...0x39: // '-', '0'...'9'
                return try parseNumber()
            default:
                throw JcsFormatError.invalidSyntax("Unexpected byte 0x\(String(bytes[pos], radix: 16)) at offset \(pos).")
            }
        }

        private mutating func parseLiteral(_ expected: [UInt8], value: JsonValue) throws -> JsonValue {
            guard pos + expected.count <= bytes.count else {
                throw JcsFormatError.invalidSyntax("Truncated literal at offset \(pos).")
            }
            for i in 0..<expected.count {
                if bytes[pos + i] != expected[i] {
                    throw JcsFormatError.invalidSyntax("Invalid literal at offset \(pos).")
                }
            }
            pos += expected.count
            return value
        }

        private mutating func parseObject() throws -> JsonValue {
            pos += 1 // '{'
            skipWhitespace()
            var dict: [String: JsonValue] = [:]
            if pos < bytes.count && bytes[pos] == 0x7D { // '}'
                pos += 1
                return .object(dict)
            }
            while true {
                skipWhitespace()
                guard pos < bytes.count && bytes[pos] == 0x22 else {
                    throw JcsFormatError.invalidSyntax("Expected string key at offset \(pos).")
                }
                let key = try parseString()
                skipWhitespace()
                guard pos < bytes.count && bytes[pos] == 0x3A else { // ':'
                    throw JcsFormatError.invalidSyntax("Expected ':' after key at offset \(pos).")
                }
                pos += 1
                skipWhitespace()
                let value = try parseValue()
                dict[key] = value
                skipWhitespace()
                guard pos < bytes.count else {
                    throw JcsFormatError.invalidSyntax("Unterminated JSON object.")
                }
                switch bytes[pos] {
                case 0x2C: // ','
                    pos += 1
                case 0x7D: // '}'
                    pos += 1
                    return .object(dict)
                default:
                    throw JcsFormatError.invalidSyntax("Expected ',' or '}' at offset \(pos).")
                }
            }
        }

        private mutating func parseArray() throws -> JsonValue {
            pos += 1 // '['
            skipWhitespace()
            var items: [JsonValue] = []
            if pos < bytes.count && bytes[pos] == 0x5D { // ']'
                pos += 1
                return .array(items)
            }
            while true {
                skipWhitespace()
                items.append(try parseValue())
                skipWhitespace()
                guard pos < bytes.count else {
                    throw JcsFormatError.invalidSyntax("Unterminated JSON array.")
                }
                switch bytes[pos] {
                case 0x2C: // ','
                    pos += 1
                case 0x5D: // ']'
                    pos += 1
                    return .array(items)
                default:
                    throw JcsFormatError.invalidSyntax("Expected ',' or ']' at offset \(pos).")
                }
            }
        }

        private mutating func parseString() throws -> String {
            pos += 1 // opening '"'
            var out: [UInt8] = []
            while pos < bytes.count {
                let b = bytes[pos]
                pos += 1
                if b == 0x22 { // '"'
                    guard let decoded = String(bytes: out, encoding: .utf8) else {
                        throw JcsFormatError.invalidSyntax("Invalid UTF-8 in JSON string.")
                    }
                    return decoded
                } else if b == 0x5C { // '\\'
                    guard pos < bytes.count else {
                        throw JcsFormatError.invalidSyntax("Unterminated escape sequence.")
                    }
                    let esc = bytes[pos]
                    pos += 1
                    switch esc {
                    case 0x22: out.append(0x22) // '"'
                    case 0x5C: out.append(0x5C) // '\\'
                    case 0x2F: out.append(0x2F) // '/'
                    case 0x62: out.append(0x08) // '\b'
                    case 0x66: out.append(0x0C) // '\f'
                    case 0x6E: out.append(0x0A) // '\n'
                    case 0x72: out.append(0x0D) // '\r'
                    case 0x74: out.append(0x09) // '\t'
                    case 0x75: // '\uXXXX'
                        let unit = try parseHex4()
                        if unit >= 0xD800 && unit <= 0xDBFF {
                            // High surrogate: must be followed by \uXXXX low surrogate.
                            guard pos + 2 <= bytes.count,
                                  bytes[pos] == 0x5C,
                                  bytes[pos + 1] == 0x75
                            else {
                                throw JcsFormatError.loneSurrogate("Unpaired high surrogate \\u\(String(unit, radix: 16)).")
                            }
                            pos += 2
                            let low = try parseHex4()
                            guard low >= 0xDC00 && low <= 0xDFFF else {
                                throw JcsFormatError.loneSurrogate("Invalid low surrogate \\u\(String(low, radix: 16)).")
                            }
                            let scalarVal = 0x10000 + ((UInt32(unit) - 0xD800) << 10) + (UInt32(low) - 0xDC00)
                            guard let scalar = UnicodeScalar(scalarVal) else {
                                throw JcsFormatError.loneSurrogate("Invalid surrogate scalar.")
                            }
                            out.append(contentsOf: String(scalar).utf8)
                        } else if unit >= 0xDC00 && unit <= 0xDFFF {
                            throw JcsFormatError.loneSurrogate("Unpaired low surrogate \\u\(String(unit, radix: 16)).")
                        } else {
                            guard let scalar = UnicodeScalar(unit) else {
                                throw JcsFormatError.invalidSyntax("Invalid Unicode scalar \\u\(String(unit, radix: 16)).")
                            }
                            out.append(contentsOf: String(scalar).utf8)
                        }
                    default:
                        throw JcsFormatError.invalidSyntax("Invalid escape '\\\(UnicodeScalar(esc))' at offset \(pos - 1).")
                    }
                } else if b < 0x20 {
                    throw JcsFormatError.invalidSyntax("Unescaped control character 0x\(String(b, radix: 16)) at offset \(pos - 1).")
                } else {
                    out.append(b)
                }
            }
            throw JcsFormatError.invalidSyntax("Unterminated JSON string.")
        }

        private mutating func parseHex4() throws -> UInt16 {
            guard pos + 4 <= bytes.count else {
                throw JcsFormatError.invalidSyntax("Incomplete \\u escape at offset \(pos).")
            }
            var result: UInt16 = 0
            for _ in 0..<4 {
                let b = bytes[pos]
                pos += 1
                let digit: UInt16
                switch b {
                case 0x30...0x39: digit = UInt16(b - 0x30)
                case 0x41...0x46: digit = UInt16(b - 0x41 + 10)
                case 0x61...0x66: digit = UInt16(b - 0x61 + 10)
                default:
                    throw JcsFormatError.invalidSyntax("Invalid hex digit in \\u escape at offset \(pos - 1).")
                }
                result = (result << 4) | digit
            }
            return result
        }

        private mutating func parseNumber() throws -> JsonValue {
            let start = pos
            if bytes[pos] == 0x2D { // '-'
                pos += 1
            }
            guard pos < bytes.count else {
                throw JcsFormatError.invalidSyntax("Invalid number at offset \(start).")
            }
            if bytes[pos] == 0x30 { // '0'
                pos += 1
            } else if bytes[pos] >= 0x31 && bytes[pos] <= 0x39 {
                while pos < bytes.count && bytes[pos] >= 0x30 && bytes[pos] <= 0x39 {
                    pos += 1
                }
            } else {
                throw JcsFormatError.invalidSyntax("Invalid number at offset \(start).")
            }

            var isFloat = false
            if pos < bytes.count && bytes[pos] == 0x2E { // '.'
                isFloat = true
                pos += 1
                guard pos < bytes.count && bytes[pos] >= 0x30 && bytes[pos] <= 0x39 else {
                    throw JcsFormatError.invalidSyntax("Expected digit after decimal point at offset \(pos).")
                }
                while pos < bytes.count && bytes[pos] >= 0x30 && bytes[pos] <= 0x39 {
                    pos += 1
                }
            }

            if pos < bytes.count && (bytes[pos] == 0x65 || bytes[pos] == 0x45) { // 'e' / 'E'
                isFloat = true
                pos += 1
                if pos < bytes.count && (bytes[pos] == 0x2B || bytes[pos] == 0x2D) {
                    pos += 1
                }
                guard pos < bytes.count && bytes[pos] >= 0x30 && bytes[pos] <= 0x39 else {
                    throw JcsFormatError.invalidSyntax("Expected exponent digit at offset \(pos).")
                }
                while pos < bytes.count && bytes[pos] >= 0x30 && bytes[pos] <= 0x39 {
                    pos += 1
                }
            }

            let raw = String(bytes: bytes[start..<pos], encoding: .ascii) ?? ""
            guard let doubleVal = Double(raw) else {
                throw JcsFormatError.invalidSyntax("Invalid number '\(raw)'.")
            }
            if doubleVal.isNaN || doubleVal.isInfinite {
                throw JcsFormatError.nonFiniteNumber(raw)
            }
            let longVal: Int64? = (!isFloat && raw != "-0") ? Int64(raw) : nil
            return .number(doubleVal, longVal)
        }
    }
}

/// Strict RFC 8785 JSON Canonicalization Scheme (JCS) serializer.
///
/// Implements RFC 8785 §3.2:
/// - Object keys sorted by unsigned 16-bit UTF-16 code units (§3.2.3).
/// - Numbers formatted per ECMAScript `Number::toString` / IEEE 754 shortest round-trip (§3.2.2.3).
/// - Strings leave `/` unescaped and escape control chars U+0000...U+001F (§3.2.2.2).
/// - Rejects `NaN`, `Infinity`, and `-Infinity`.
public enum JcsSerializer {
    private static let maxSafeInt: Int64 = 9_007_199_254_740_991

    public static func canonicalize(_ value: JsonValue) throws -> String {
        var out = ""
        try writeValue(value, into: &out)
        return out
    }

    public static func canonicalizeJsonString(_ rawJson: String) throws -> String {
        let parsed = try JsonParser.parse(rawJson)
        return try canonicalize(parsed)
    }

    public static func canonicalizeToData(_ value: JsonValue) throws -> Data {
        Data(try canonicalize(value).utf8)
    }

    /// Compares two strings by unsigned 16-bit UTF-16 code units (RFC 8785 §3.2.3).
    public static func compareUtf16CodeUnits(_ a: String, _ b: String) -> Bool {
        a.utf16.lexicographicallyPrecedes(b.utf16)
    }

    private static func writeValue(_ value: JsonValue, into out: inout String) throws {
        switch value {
        case .null:
            out.append("null")
        case .bool(let flag):
            out.append(flag ? "true" : "false")
        case .number(let doubleVal, let longVal):
            if let lv = longVal, lv >= -maxSafeInt, lv <= maxSafeInt {
                out.append(String(lv))
            } else {
                out.append(try formatDouble(doubleVal))
            }
        case .string(let str):
            writeString(str, into: &out)
        case .array(let items):
            out.append("[")
            for (idx, item) in items.enumerated() {
                if idx > 0 { out.append(",") }
                try writeValue(item, into: &out)
            }
            out.append("]")
        case .object(let dict):
            let sortedKeys = dict.keys.sorted(by: compareUtf16CodeUnits)
            out.append("{")
            for (idx, key) in sortedKeys.enumerated() {
                if idx > 0 { out.append(",") }
                writeString(key, into: &out)
                out.append(":")
                try writeValue(dict[key]!, into: &out)
            }
            out.append("}")
        }
    }

    /// Formats an IEEE 754 binary64 `value` per ECMAScript `Number::toString` /
    /// RFC 8785 §3.2.2.3.
    internal static func formatDouble(_ value: Double) throws -> String {
        if value.isNaN || value.isInfinite {
            throw JcsFormatError.nonFiniteNumber("\(value)")
        }
        if value == 0.0 {
            // Handles both +0.0 and -0.0.
            return "0"
        }

        let negative = value < 0.0
        let absVal = negative ? -value : value
        let prefix = negative ? "-" : ""

        // ECMAScript Number::toString / RFC 8785 §3.2.2.3 requires "5e-324" for 2^-1074.
        if absVal == Double.leastNonzeroMagnitude {
            return "\(prefix)5e-324"
        }

        // Swift's String(Double) produces the shortest exact round-trip decimal representation.
        let raw = String(absVal)
        let lowerRaw = raw.lowercased()

        let s: String
        let n: Int

        if let eIndex = lowerRaw.firstIndex(of: "e") {
            let mantissa = String(lowerRaw[..<eIndex])
            let expStr = String(lowerRaw[lowerRaw.index(after: eIndex)...])
            let exp = Int(expStr) ?? 0
            let digits = mantissa.replacingOccurrences(of: ".", with: "")
            s = trimTrailingZeros(digits)
            n = exp + 1
        } else if let dotIndex = lowerRaw.firstIndex(of: ".") {
            let intPart = String(lowerRaw[..<dotIndex])
            let fracPart = String(lowerRaw[lowerRaw.index(after: dotIndex)...])
            let allDigits = intPart + fracPart
            var firstNonZeroOffset = 0
            for ch in allDigits {
                if ch != "0" { break }
                firstNonZeroOffset += 1
            }
            n = intPart.count - firstNonZeroOffset
            let startIdx = allDigits.index(allDigits.startIndex, offsetBy: firstNonZeroOffset)
            s = trimTrailingZeros(String(allDigits[startIdx...]))
        } else {
            s = trimTrailingZeros(lowerRaw)
            n = lowerRaw.count
        }

        let k = s.count
        if k <= n && n <= 21 {
            return prefix + s + String(repeating: "0", count: n - k)
        } else if n > 0 && n <= 21 {
            let splitIdx = s.index(s.startIndex, offsetBy: n)
            return prefix + s[..<splitIdx] + "." + s[splitIdx...]
        } else if n > -6 && n <= 0 {
            return prefix + "0." + String(repeating: "0", count: -n) + s
        } else {
            let exp = n - 1
            let expSign = exp >= 0 ? "+" : "-"
            let expDigits = String(abs(exp))
            if k == 1 {
                return "\(prefix)\(s)e\(expSign)\(expDigits)"
            } else {
                let first = s[s.startIndex]
                let rest = s[s.index(after: s.startIndex)...]
                return "\(prefix)\(first).\(rest)e\(expSign)\(expDigits)"
            }
        }
    }

    private static func trimTrailingZeros(_ digits: String) -> String {
        var end = digits.endIndex
        while end > digits.startIndex {
            let prev = digits.index(before: end)
            if digits[prev] != "0" { break }
            end = prev
        }
        return String(digits[..<end])
    }

    private static func writeString(_ value: String, into out: inout String) {
        out.append("\"")
        for scalar in value.unicodeScalars {
            let code = scalar.value
            switch code {
            case 0x08: out.append("\\b")
            case 0x09: out.append("\\t")
            case 0x0A: out.append("\\n")
            case 0x0C: out.append("\\f")
            case 0x0D: out.append("\\r")
            case 0x22: out.append("\\\"")
            case 0x5C: out.append("\\\\")
            default:
                if code < 0x20 {
                    let hex = String(code, radix: 16, uppercase: false)
                    out.append("\\u00")
                    if hex.count == 1 { out.append("0") }
                    out.append(hex)
                } else {
                    out.unicodeScalars.append(scalar)
                }
            }
        }
        out.append("\"")
    }
}
