package dev.nativeprefetch.native_prefetch

import java.io.ByteArrayOutputStream
import java.security.MessageDigest

/**
 * Complete breakdown of a canonicalized HTTP request and its `.npf` cache key.
 */
data class CanonicalizedRequest(
    val method: String,
    val normalizedUrl: String,
    val bodySha256: String,
    val varyString: String,
    val userScope: String,
    val canonicalString: String,
    val cacheKey: String,
    val jcsCanonicalBody: String? = null,
    val missingVaryHeaders: List<String> = emptyList(),
)

/**
 * Deterministic URL, RFC 8785 JCS body, `Vary`, and user-scope canonicalizer.
 *
 * Implements `docs/SPEC.md` §5.1 identically to Dart and Swift.
 */
object RequestCanonicalizer {
    private val whitespaceRuns = Regex("[ \\t\\r\\n]+")
    private const val HEX_UPPER = "0123456789ABCDEF"
    private const val HEX_LOWER = "0123456789abcdef"

    fun sha256Hex(bytes: ByteArray): String {
        val digest = MessageDigest.getInstance("SHA-256").digest(bytes)
        val out = CharArray(digest.size * 2)
        for (i in digest.indices) {
            val v = digest[i].toInt() and 0xFF
            out[i * 2] = HEX_LOWER[v ushr 4]
            out[i * 2 + 1] = HEX_LOWER[v and 0x0F]
        }
        return String(out)
    }

    fun sha256Hex(text: String): String = sha256Hex(text.toByteArray(Charsets.UTF_8))

    /**
     * Computes the persisted `userScope` value (`"anonymous"` or SHA-256 hex).
     */
    fun hashUserScope(userId: String?): String {
        if (userId.isNullOrEmpty()) return "anonymous"
        return sha256Hex(userId)
    }

    /**
     * Returns `true` if [contentType] denotes a JSON media type
     * (`application/json` or any `+json` subtype, ignoring `; charset=...`).
     */
    fun isJsonContentType(contentType: String?): Boolean {
        if (contentType.isNullOrEmpty()) return false
        val semicolon = contentType.indexOf(';')
        val essence = (if (semicolon == -1) contentType else contentType.substring(0, semicolon))
            .trim()
            .lowercase()
        return essence == "application/json" || essence.endsWith("+json")
    }

    /**
     * Canonicalizes an HTTP request per `docs/SPEC.md` §5.1.
     */
    fun canonicalize(
        method: String,
        url: String,
        body: Any? = null,
        contentType: String? = null,
        varyHeaders: List<String> = emptyList(),
        requestHeaders: Map<String, String> = emptyMap(),
        userId: String? = null,
        prehashedUserScope: String? = null,
    ): CanonicalizedRequest {
        val normMethod = method.trim().uppercase()
        val normalizedUrl = normalizeUrl(url)

        var bodySha256 = ""
        var jcsCanonicalBody: String? = null
        if (normMethod != "GET" && normMethod != "HEAD" && body != null) {
            if (isJsonContentType(contentType)) {
                val jcs = canonicalizeJsonBody(body)
                if (jcs.isNotEmpty()) {
                    jcsCanonicalBody = jcs
                    bodySha256 = sha256Hex(jcs)
                }
            } else {
                val rawBytes = extractRawBytes(body)
                if (rawBytes.isNotEmpty()) {
                    bodySha256 = sha256Hex(rawBytes)
                }
            }
        }

        val (varyString, missing) = canonicalizeVaryHeaders(varyHeaders, requestHeaders)
        val userScope = prehashedUserScope ?: hashUserScope(userId)
        val canonicalString = "$normMethod|$normalizedUrl|$bodySha256|$varyString|$userScope"
        val cacheKey = sha256Hex(canonicalString)

        return CanonicalizedRequest(
            method = normMethod,
            normalizedUrl = normalizedUrl,
            bodySha256 = bodySha256,
            varyString = varyString,
            userScope = userScope,
            canonicalString = canonicalString,
            cacheKey = cacheKey,
            jcsCanonicalBody = jcsCanonicalBody,
            missingVaryHeaders = missing,
        )
    }

    /**
     * Normalizes a URL per `docs/SPEC.md` §5.1 steps 2–6.
     */
    fun normalizeUrl(rawUrl: String): String {
        val hashIndex = rawUrl.indexOf('#')
        val withoutFragment = if (hashIndex == -1) rawUrl else rawUrl.substring(0, hashIndex)

        val queryIndex = withoutFragment.indexOf('?')
        val beforeQuery = if (queryIndex == -1) withoutFragment else withoutFragment.substring(0, queryIndex)
        val rawQuery = if (queryIndex == -1) null else withoutFragment.substring(queryIndex + 1)

        val schemeSep = beforeQuery.indexOf("://")
        if (schemeSep <= 0) {
            throw IllegalArgumentException("URL must include a scheme (e.g., https://): $rawUrl")
        }
        val scheme = beforeQuery.substring(0, schemeSep).lowercase()
        val afterScheme = beforeQuery.substring(schemeSep + 3)

        val pathStart = afterScheme.indexOf('/')
        val rawAuthority = if (pathStart == -1) afterScheme else afterScheme.substring(0, pathStart)
        val rawPath = if (pathStart == -1) "" else afterScheme.substring(pathStart)

        val normalizedAuthority = normalizeAuthority(scheme, rawAuthority)
        val normalizedPath = normalizePath(rawPath)
        val normalizedQuery = normalizeQuery(rawQuery)

        return if (normalizedQuery.isEmpty()) {
            "$scheme://$normalizedAuthority$normalizedPath"
        } else {
            "$scheme://$normalizedAuthority$normalizedPath?$normalizedQuery"
        }
    }

    /**
     * Percent-encodes UTF-8 string strictly per RFC 3986 unreserved characters
     * (`A-Z a-z 0-9 - . _ ~`) using uppercase hex escapes (`%XX`).
     */
    fun rfc3986PercentEncode(input: String): String =
        rfc3986PercentEncodeBytes(input.toByteArray(Charsets.UTF_8))

    private fun normalizeAuthority(scheme: String, authority: String): String {
        val host: String
        var port: String? = null

        if (authority.startsWith("[")) {
            val closeBracket = authority.indexOf(']')
            if (closeBracket == -1) {
                throw IllegalArgumentException("Invalid IPv6 host in authority: $authority")
            }
            host = authority.substring(0, closeBracket + 1).lowercase()
            if (closeBracket + 1 < authority.length && authority[closeBracket + 1] == ':') {
                port = authority.substring(closeBracket + 2)
            }
        } else {
            val colonIndex = authority.lastIndexOf(':')
            if (colonIndex != -1) {
                host = authority.substring(0, colonIndex).lowercase()
                port = authority.substring(colonIndex + 1)
            } else {
                host = authority.lowercase()
            }
        }

        return if (port.isNullOrEmpty() ||
            (scheme == "https" && port == "443") ||
            (scheme == "http" && port == "80")
        ) {
            host
        } else {
            "$host:$port"
        }
    }

    private fun normalizePath(rawPath: String): String {
        if (rawPath.isEmpty() || rawPath == "/") return "/"
        val stack = ArrayList<String>()
        for (segment in rawPath.split('/')) {
            if (segment.isEmpty() || segment == ".") continue
            if (segment == "..") {
                if (stack.isNotEmpty()) stack.removeAt(stack.lastIndex)
                continue
            }
            stack.add(segment)
        }
        return if (stack.isEmpty()) "/" else "/${stack.joinToString("/")}"
    }

    private fun normalizeQuery(rawQuery: String?): String {
        if (rawQuery.isNullOrEmpty()) return ""
        val pairs = ArrayList<QueryPair>()
        for (part in rawQuery.split('&')) {
            if (part.isEmpty()) continue
            val eqIndex = part.indexOf('=')
            val rawKey = if (eqIndex == -1) part else part.substring(0, eqIndex)
            val rawValue = if (eqIndex == -1) "" else part.substring(eqIndex + 1)

            val decodedKeyBytes = percentDecodeToBytes(rawKey)
            val decodedValueBytes = percentDecodeToBytes(rawValue)

            val encodedKey = rfc3986PercentEncodeBytes(decodedKeyBytes)
            val encodedValue = rfc3986PercentEncodeBytes(decodedValueBytes)

            pairs.add(
                QueryPair(
                    encodedKey = encodedKey,
                    encodedValue = encodedValue,
                    keyUtf8 = encodedKey.toByteArray(Charsets.UTF_8),
                    valueUtf8 = encodedValue.toByteArray(Charsets.UTF_8),
                ),
            )
        }

        pairs.sortWith { a, b ->
            val keyCmp = compareUnsignedBytes(a.keyUtf8, b.keyUtf8)
            if (keyCmp != 0) keyCmp else compareUnsignedBytes(a.valueUtf8, b.valueUtf8)
        }

        return pairs.joinToString("&") { "${it.encodedKey}=${it.encodedValue}" }
    }

    private fun percentDecodeToBytes(input: String): ByteArray {
        val out = ByteArrayOutputStream(input.length)
        var i = 0
        while (i < input.length) {
            val ch = input[i]
            if (ch == '%' && i + 2 < input.length) {
                val hi = hexValue(input[i + 1].code)
                val lo = hexValue(input[i + 2].code)
                if (hi != -1 && lo != -1) {
                    out.write((hi shl 4) or lo)
                    i += 3
                    continue
                }
            }
            val code = ch.code
            if (code in 0xD800..0xDBFF && i + 1 < input.length) {
                val low = input[i + 1].code
                if (low in 0xDC00..0xDFFF) {
                    out.write(input.substring(i, i + 2).toByteArray(Charsets.UTF_8))
                    i += 2
                    continue
                }
            }
            if (code < 0x80) {
                out.write(code)
            } else {
                out.write(ch.toString().toByteArray(Charsets.UTF_8))
            }
            i++
        }
        return out.toByteArray()
    }

    private fun rfc3986PercentEncodeBytes(bytes: ByteArray): String {
        val sb = StringBuilder(bytes.size)
        for (rawByte in bytes) {
            val b = rawByte.toInt() and 0xFF
            if (isRfc3986Unreserved(b)) {
                sb.append(b.toChar())
            } else {
                sb.append('%')
                sb.append(HEX_UPPER[(b ushr 4) and 0x0F])
                sb.append(HEX_UPPER[b and 0x0F])
            }
        }
        return sb.toString()
    }

    private fun isRfc3986Unreserved(b: Int): Boolean {
        return (b in 0x41..0x5A) || // A-Z
            (b in 0x61..0x7A) || // a-z
            (b in 0x30..0x39) || // 0-9
            b == 0x2D || // -
            b == 0x2E || // .
            b == 0x5F || // _
            b == 0x7E // ~
    }

    private fun hexValue(codeUnit: Int): Int = when (codeUnit) {
        in 0x30..0x39 -> codeUnit - 0x30
        in 0x41..0x46 -> codeUnit - 0x41 + 10
        in 0x61..0x66 -> codeUnit - 0x61 + 10
        else -> -1
    }

    private fun compareUnsignedBytes(a: ByteArray, b: ByteArray): Int {
        val minLen = minOf(a.size, b.size)
        for (i in 0 until minLen) {
            val diff = (a[i].toInt() and 0xFF) - (b[i].toInt() and 0xFF)
            if (diff != 0) return diff
        }
        return a.size - b.size
    }

    private fun canonicalizeJsonBody(body: Any): String = when (body) {
        is JsonValue -> JcsSerializer.canonicalize(body)
        is String -> if (body.isEmpty()) "" else JcsSerializer.canonicalizeJsonString(body)
        is ByteArray -> if (body.isEmpty()) "" else JcsSerializer.canonicalizeJsonString(String(body, Charsets.UTF_8))
        else -> JcsSerializer.canonicalizeJsonString(body.toString())
    }

    private fun extractRawBytes(body: Any): ByteArray = when (body) {
        is ByteArray -> body
        is String -> body.toByteArray(Charsets.UTF_8)
        else -> body.toString().toByteArray(Charsets.UTF_8)
    }

    private fun canonicalizeVaryHeaders(
        varyHeaders: List<String>,
        requestHeaders: Map<String, String>,
    ): Pair<String, List<String>> {
        if (varyHeaders.isEmpty()) return "" to emptyList()

        val lowerHeaders = HashMap<String, String>(requestHeaders.size)
        for ((k, v) in requestHeaders) {
            lowerHeaders[k.trim().lowercase()] = v
        }

        val sortedNames = varyHeaders.map { it.trim().lowercase() }.toSortedSet()
        val parts = ArrayList<String>(sortedNames.size)
        val missing = ArrayList<String>()

        for (name in sortedNames) {
            val rawValue = lowerHeaders[name]
            if (rawValue == null) {
                missing.add(name)
                parts.add("$name=")
            } else {
                val normalized = rawValue.trim().replace(whitespaceRuns, " ")
                parts.add("$name=$normalized")
            }
        }
        return parts.joinToString(";") to missing
    }

    private data class QueryPair(
        val encodedKey: String,
        val encodedValue: String,
        val keyUtf8: ByteArray,
        val valueUtf8: ByteArray,
    )
}
