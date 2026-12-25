package dev.nativeprefetch.native_prefetch

import kotlin.math.abs

/**
 * Thrown when input cannot be parsed as valid JSON or serialized per RFC 8785 JCS.
 */
class JcsFormatException(message: String, cause: Throwable? = null) :
    IllegalArgumentException(message, cause)

/**
 * Pure-Kotlin JSON AST used for strict RFC 8785 JCS canonicalization,
 * safe `bodyTemplate` placeholder substitution, and zero-dependency JSON parsing
 * across both Android runtime and pure JVM unit tests.
 */
sealed class JsonValue {
    data object JsonNull : JsonValue()
    data class JsonBool(val value: Boolean) : JsonValue()
    data class JsonNumber(val doubleValue: Double, val longValue: Long? = null) : JsonValue() {
        fun asLong(): Long = longValue ?: doubleValue.toLong()
        fun asInt(): Int = longValue?.toInt() ?: doubleValue.toInt()
    }
    data class JsonString(val value: String) : JsonValue()
    data class JsonArray(val items: List<JsonValue>) : JsonValue()
    data class JsonObject(val entries: Map<String, JsonValue>) : JsonValue() {
        operator fun get(key: String): JsonValue? = entries[key]
        fun stringOrNull(key: String): String? = (entries[key] as? JsonString)?.value
        fun longOrNull(key: String): Long? = (entries[key] as? JsonNumber)?.asLong()
        fun intOrNull(key: String): Int? = (entries[key] as? JsonNumber)?.asInt()
        fun boolOrNull(key: String): Boolean? = (entries[key] as? JsonBool)?.value
        fun objectOrNull(key: String): JsonObject? = entries[key] as? JsonObject
        fun arrayOrNull(key: String): JsonArray? = entries[key] as? JsonArray
    }
}

/**
 * Strict RFC 8259 / I-JSON (RFC 7493) parser producing [JsonValue].
 */
object JsonParser {
    fun parse(input: String): JsonValue {
        val state = ParserState(input)
        state.skipWhitespace()
        val value = state.parseValue()
        state.skipWhitespace()
        if (!state.isAtEnd()) {
            throw JcsFormatException("Unexpected trailing character at index ${state.pos}: '${input[state.pos]}'")
        }
        return value
    }

    fun parseObject(input: String): JsonValue.JsonObject {
        return parse(input) as? JsonValue.JsonObject
            ?: throw JcsFormatException("Expected JSON object.")
    }

    /**
     * Resolves a simple dot-separated path (e.g. `data.access_token`) in [root].
     */
    fun extractStringByPath(root: JsonValue, dotPath: String): String? {
        if (dotPath.isEmpty()) return null
        val segments = dotPath.split('.')
        var current: JsonValue? = root
        for (segment in segments) {
            current = when (current) {
                is JsonValue.JsonObject -> current[segment]
                is JsonValue.JsonArray -> {
                    val idx = segment.toIntOrNull() ?: return null
                    current.items.getOrNull(idx)
                }
                else -> return null
            }
        }
        return (current as? JsonValue.JsonString)?.value
    }

    private class ParserState(private val src: String) {
        var pos: Int = 0
        private val len: Int = src.length

        fun isAtEnd(): Boolean = pos >= len

        fun skipWhitespace() {
            while (pos < len) {
                when (src[pos]) {
                    ' ', '\t', '\r', '\n' -> pos++
                    else -> return
                }
            }
        }

        fun parseValue(): JsonValue {
            if (pos >= len) {
                throw JcsFormatException("Unexpected end of JSON input.")
            }
            return when (src[pos]) {
                '{' -> parseObject()
                '[' -> parseArray()
                '"' -> JsonValue.JsonString(parseString())
                't' -> parseLiteral("true", JsonValue.JsonBool(true))
                'f' -> parseLiteral("false", JsonValue.JsonBool(false))
                'n' -> parseLiteral("null", JsonValue.JsonNull)
                '-', in '0'..'9' -> parseNumber()
                else -> throw JcsFormatException("Unexpected character '${src[pos]}' at index $pos.")
            }
        }

        private fun parseLiteral(literal: String, value: JsonValue): JsonValue {
            if (!src.startsWith(literal, pos)) {
                throw JcsFormatException("Expected '$literal' at index $pos.")
            }
            pos += literal.length
            return value
        }

        private fun parseObject(): JsonValue.JsonObject {
            pos++ // '{'
            skipWhitespace()
            val map = LinkedHashMap<String, JsonValue>()
            if (pos < len && src[pos] == '}') {
                pos++
                return JsonValue.JsonObject(map)
            }
            while (true) {
                skipWhitespace()
                if (pos >= len || src[pos] != '"') {
                    throw JcsFormatException("Expected string key at index $pos.")
                }
                val key = parseString()
                skipWhitespace()
                if (pos >= len || src[pos] != ':') {
                    throw JcsFormatException("Expected ':' after key at index $pos.")
                }
                pos++
                skipWhitespace()
                val value = parseValue()
                map[key] = value
                skipWhitespace()
                if (pos >= len) {
                    throw JcsFormatException("Unterminated JSON object.")
                }
                when (src[pos]) {
                    ',' -> pos++
                    '}' -> {
                        pos++
                        return JsonValue.JsonObject(map)
                    }
                    else -> throw JcsFormatException("Expected ',' or '}' at index $pos.")
                }
            }
        }

        private fun parseArray(): JsonValue.JsonArray {
            pos++ // '['
            skipWhitespace()
            val list = ArrayList<JsonValue>()
            if (pos < len && src[pos] == ']') {
                pos++
                return JsonValue.JsonArray(list)
            }
            while (true) {
                skipWhitespace()
                list.add(parseValue())
                skipWhitespace()
                if (pos >= len) {
                    throw JcsFormatException("Unterminated JSON array.")
                }
                when (src[pos]) {
                    ',' -> pos++
                    ']' -> {
                        pos++
                        return JsonValue.JsonArray(list)
                    }
                    else -> throw JcsFormatException("Expected ',' or ']' at index $pos.")
                }
            }
        }

        private fun parseString(): String {
            pos++ // opening '"'
            val sb = StringBuilder()
            while (pos < len) {
                val ch = src[pos++]
                when {
                    ch == '"' -> return sb.toString()
                    ch == '\\' -> {
                        if (pos >= len) {
                            throw JcsFormatException("Unterminated escape sequence.")
                        }
                        when (val esc = src[pos++]) {
                            '"' -> sb.append('"')
                            '\\' -> sb.append('\\')
                            '/' -> sb.append('/')
                            'b' -> sb.append('\b')
                            'f' -> sb.append('\u000C')
                            'n' -> sb.append('\n')
                            'r' -> sb.append('\r')
                            't' -> sb.append('\t')
                            'u' -> {
                                if (pos + 4 > len) {
                                    throw JcsFormatException("Incomplete \\u escape at index $pos.")
                                }
                                val hex = src.substring(pos, pos + 4)
                                val code = hex.toIntOrNull(16)
                                    ?: throw JcsFormatException("Invalid hex escape '\\u$hex'.")
                                sb.append(code.toChar())
                                pos += 4
                            }
                            else -> throw JcsFormatException("Invalid escape '\\$esc' at index ${pos - 1}.")
                        }
                    }
                    ch.code < 0x20 -> {
                        throw JcsFormatException("Unescaped control character U+${ch.code.toString(16)} at index ${pos - 1}.")
                    }
                    else -> sb.append(ch)
                }
            }
            throw JcsFormatException("Unterminated JSON string.")
        }

        private fun parseNumber(): JsonValue.JsonNumber {
            val start = pos
            if (src[pos] == '-') pos++
            if (pos >= len) throw JcsFormatException("Invalid number at index $start.")
            if (src[pos] == '0') {
                pos++
            } else if (src[pos] in '1'..'9') {
                while (pos < len && src[pos] in '0'..'9') pos++
            } else {
                throw JcsFormatException("Invalid number at index $start.")
            }

            var isFloat = false
            if (pos < len && src[pos] == '.') {
                isFloat = true
                pos++
                if (pos >= len || src[pos] !in '0'..'9') {
                    throw JcsFormatException("Expected digit after decimal point at index $pos.")
                }
                while (pos < len && src[pos] in '0'..'9') pos++
            }
            if (pos < len && (src[pos] == 'e' || src[pos] == 'E')) {
                isFloat = true
                pos++
                if (pos < len && (src[pos] == '+' || src[pos] == '-')) pos++
                if (pos >= len || src[pos] !in '0'..'9') {
                    throw JcsFormatException("Expected exponent digit at index $pos.")
                }
                while (pos < len && src[pos] in '0'..'9') pos++
            }

            val raw = src.substring(start, pos)
            val doubleVal = raw.toDoubleOrNull()
                ?: throw JcsFormatException("Invalid number '$raw'.")
            if (doubleVal.isNaN() || doubleVal.isInfinite()) {
                throw JcsFormatException("Non-finite number not allowed in RFC 8785 JCS: '$raw'.")
            }
            val longVal = if (!isFloat && raw != "-0") raw.toLongOrNull() else null
            return JsonValue.JsonNumber(doubleVal, longVal)
        }
    }
}

/**
 * Strict RFC 8785 JSON Canonicalization Scheme (JCS) serializer.
 *
 * Implements RFC 8785 §3.2:
 * - Object keys sorted by unsigned 16-bit UTF-16 code units (§3.2.3).
 * - Numbers formatted per ECMAScript `Number::toString` / IEEE 754 shortest round-trip (§3.2.2.3).
 * - Strings leave `/` unescaped and escape control chars U+0000..U+001F (§3.2.2.2).
 * - Rejects `NaN`, `Infinity`, and `-Infinity`.
 */
object JcsSerializer {
    private const val MAX_SAFE_INT = 9007199254740991L

    fun canonicalize(value: JsonValue): String {
        val sb = StringBuilder()
        writeValue(value, sb)
        return sb.toString()
    }

    fun canonicalizeJsonString(rawJson: String): String {
        val parsed = JsonParser.parse(rawJson)
        return canonicalize(parsed)
    }

    fun canonicalizeToBytes(value: JsonValue): ByteArray =
        canonicalize(value).toByteArray(Charsets.UTF_8)

    /**
     * Compares two strings by unsigned 16-bit UTF-16 code units (RFC 8785 §3.2.3).
     * Kotlin's [Char.code] returns the unsigned 16-bit UTF-16 code unit (`0..65535`).
     */
    fun compareUtf16CodeUnits(a: String, b: String): Int {
        val minLen = minOf(a.length, b.length)
        for (i in 0 until minLen) {
            val diff = a[i].code - b[i].code
            if (diff != 0) return diff
        }
        return a.length - b.length
    }

    private fun writeValue(value: JsonValue, sb: StringBuilder) {
        when (value) {
            is JsonValue.JsonNull -> sb.append("null")
            is JsonValue.JsonBool -> sb.append(if (value.value) "true" else "false")
            is JsonValue.JsonNumber -> {
                val lv = value.longValue
                if (lv != null && lv in -MAX_SAFE_INT..MAX_SAFE_INT) {
                    sb.append(lv.toString())
                } else {
                    sb.append(formatDouble(value.doubleValue))
                }
            }
            is JsonValue.JsonString -> writeString(value.value, sb)
            is JsonValue.JsonArray -> {
                sb.append('[')
                for (i in value.items.indices) {
                    if (i > 0) sb.append(',')
                    writeValue(value.items[i], sb)
                }
                sb.append(']')
            }
            is JsonValue.JsonObject -> {
                val sortedKeys = value.entries.keys.sortedWith(::compareUtf16CodeUnits)
                sb.append('{')
                for (i in sortedKeys.indices) {
                    if (i > 0) sb.append(',')
                    val key = sortedKeys[i]
                    writeString(key, sb)
                    sb.append(':')
                    writeValue(value.entries.getValue(key), sb)
                }
                sb.append('}')
            }
        }
    }

    /**
     * Formats an IEEE 754 binary64 [value] per ECMAScript `Number::toString` /
     * RFC 8785 §3.2.2.3.
     */
    internal fun formatDouble(value: Double): String {
        if (value.isNaN() || value.isInfinite()) {
            throw JcsFormatException("Non-finite numbers are not allowed in RFC 8785 JCS: $value")
        }
        if (value == 0.0) {
            // Handles both +0.0 and -0.0.
            return "0"
        }

        val negative = value < 0.0
        val absVal = if (negative) -value else value
        val prefix = if (negative) "-" else ""

        // Java Double.toString(Double.MIN_VALUE) returns "4.9E-324", whereas
        // ECMAScript Number::toString / RFC 8785 §3.2.2.3 requires "5e-324".
        if (absVal == Double.MIN_VALUE) {
            return "${prefix}5e-324"
        }

        // Java 17 Double.toString produces the exact shortest round-trip decimal representation.
        val raw = java.lang.Double.toString(absVal)
        val eIdx = raw.indexOf('E')

        val s: String
        val n: Int
        if (eIdx != -1) {
            val mantissa = raw.substring(0, eIdx)
            val exp = raw.substring(eIdx + 1).toInt()
            val dotIdx = mantissa.indexOf('.')
            val digits = if (dotIdx == -1) mantissa else mantissa.removeRange(dotIdx, dotIdx + 1)
            s = digits.trimEnd('0')
            n = exp + 1
        } else {
            val dotIdx = raw.indexOf('.')
            val allDigits = raw.removeRange(dotIdx, dotIdx + 1)
            var firstNonZero = 0
            while (firstNonZero < allDigits.length && allDigits[firstNonZero] == '0') {
                firstNonZero++
            }
            n = dotIdx - firstNonZero
            s = allDigits.substring(firstNonZero).trimEnd('0')
        }

        val k = s.length
        return when {
            k <= n && n <= 21 -> prefix + s + "0".repeat(n - k)
            n in 1..21 -> prefix + s.substring(0, n) + "." + s.substring(n)
            n in -5..0 -> prefix + "0." + "0".repeat(-n) + s
            else -> {
                val exp = n - 1
                val expSign = if (exp >= 0) "+" else "-"
                val expDigits = abs(exp).toString()
                if (k == 1) {
                    "${prefix}${s}e$expSign$expDigits"
                } else {
                    "${prefix}${s[0]}.${s.substring(1)}e$expSign$expDigits"
                }
            }
        }
    }

    private fun writeString(value: String, sb: StringBuilder) {
        sb.append('"')
        for (i in value.indices) {
            val unit = value[i].code
            when (unit) {
                0x08 -> sb.append("\\b")
                0x09 -> sb.append("\\t")
                0x0A -> sb.append("\\n")
                0x0C -> sb.append("\\f")
                0x0D -> sb.append("\\r")
                0x22 -> sb.append("\\\"")
                0x5C -> sb.append("\\\\")
                else -> {
                    if (unit < 0x20) {
                        sb.append("\\u00")
                        sb.append(unit.toString(16).padStart(2, '0'))
                    } else {
                        sb.append(value[i])
                    }
                }
            }
        }
        sb.append('"')
    }
}
