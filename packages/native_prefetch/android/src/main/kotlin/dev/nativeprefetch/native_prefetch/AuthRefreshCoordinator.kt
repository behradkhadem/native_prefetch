package dev.nativeprefetch.native_prefetch

import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withContext
import java.io.ByteArrayOutputStream
import java.net.HttpURLConnection
import java.net.URL
import java.util.zip.GZIPInputStream

/**
 * Minimal HTTP transport abstraction for [AuthRefreshCoordinator] so unit tests can
 * verify single-flight concurrency and double-checked locking without live sockets.
 */
fun interface RefreshHttpTransport {
    suspend fun execute(
        url: String,
        method: String,
        headers: Map<String, String>,
        bodyBytes: ByteArray?,
    ): Pair<Int, ByteArray>
}

/**
 * Default `HttpURLConnection`-backed transport for OAuth2 token refresh calls.
 */
object HttpUrlConnectionRefreshTransport : RefreshHttpTransport {
    override suspend fun execute(
        url: String,
        method: String,
        headers: Map<String, String>,
        bodyBytes: ByteArray?,
    ): Pair<Int, ByteArray> = withContext(Dispatchers.IO) {
        val conn = (URL(url).openConnection() as HttpURLConnection).apply {
            requestMethod = method
            connectTimeout = 10_000
            readTimeout = 10_000
            useCaches = false
            for ((k, v) in headers) {
                setRequestProperty(k, v)
            }
            if (bodyBytes != null && method != "GET" && method != "HEAD") {
                doOutput = true
                setFixedLengthStreamingMode(bodyBytes.size)
            }
        }
        try {
            if (bodyBytes != null && method != "GET" && method != "HEAD") {
                conn.outputStream.use { it.write(bodyBytes) }
            }
            val code = conn.responseCode
            val rawStream = if (code in 200..399) conn.inputStream else conn.errorStream
            val bytes = if (rawStream == null) {
                ByteArray(0)
            } else {
                val stream = if ("gzip".equals(conn.contentEncoding, ignoreCase = true)) {
                    GZIPInputStream(rawStream)
                } else {
                    rawStream
                }
                stream.use { input ->
                    val out = ByteArrayOutputStream()
                    val buf = ByteArray(4096)
                    var read: Int
                    while (input.read(buf).also { read = it } != -1) {
                        out.write(buf, 0, read)
                    }
                    out.toByteArray()
                }
            }
            code to bytes
        } finally {
            conn.disconnect()
        }
    }
}

/**
 * Single-flight native OAuth2 token refresh coordinator (`docs/SPEC.md` §9.2).
 *
 * Uses a Kotlin [Mutex] and monotonic `tokenGeneration` with double-checked locking:
 * if `expectedGeneration < currentGeneration`, immediately returns the already-rotated
 * [AuthSnapshot] without issuing a duplicate refresh network request.
 */
class AuthRefreshCoordinator(
    private val vault: NativePrefetchVault,
    private val diskStore: NpfDiskStore,
    private val transport: RefreshHttpTransport = HttpUrlConnectionRefreshTransport,
    private val clockMs: () -> Long = { System.currentTimeMillis() },
) {
    private val mutex = Mutex()

    suspend fun refreshAccessToken(expectedGeneration: Long): AuthSnapshot {
        // Fast path before acquiring mutex.
        val preCheck = vault.getAuthSnapshot()
        if (expectedGeneration < preCheck.tokenGeneration && preCheck.accessToken != null) {
            return preCheck
        }

        return mutex.withLock {
            // Double-checked locking after acquiring mutex.
            val current = vault.getAuthSnapshot()
            if (expectedGeneration < current.tokenGeneration && current.accessToken != null) {
                return@withLock current
            }

            val managed = vault.getManagedAuth()
            val refreshUrl = managed?.refreshUrl
            if (managed == null || refreshUrl.isNullOrBlank()) {
                logRefreshFailure(0L, null)
                throw IllegalStateException("Managed auth refreshUrl is not configured.")
            }

            val startMs = clockMs()
            val method = managed.refreshMethod.uppercase()
            val headers = LinkedHashMap<String, String>()
            headers["Accept"] = "application/json"

            val bodyBytes: ByteArray? = if (!managed.refreshBodyTemplateJson.isNullOrBlank()) {
                headers["Content-Type"] = "application/json"
                val templateAst = JsonParser.parse(managed.refreshBodyTemplateJson)
                val substituted = substituteRefreshToken(templateAst, managed.refreshToken ?: "")
                JcsSerializer.canonicalizeToBytes(substituted)
            } else {
                null
            }

            val (statusCode, responseBytes) = try {
                transport.execute(refreshUrl, method, headers, bodyBytes)
            } catch (e: Exception) {
                logRefreshFailure(clockMs() - startMs, null)
                throw IllegalStateException("OAuth2 token refresh network error.", e)
            }

            if (statusCode !in 200..299) {
                logRefreshFailure(clockMs() - startMs, statusCode)
                throw IllegalStateException("OAuth2 token refresh failed with HTTP $statusCode.")
            }

            val responseAst = try {
                JsonParser.parse(String(responseBytes, Charsets.UTF_8))
            } catch (e: Exception) {
                logRefreshFailure(clockMs() - startMs, statusCode)
                throw IllegalStateException("OAuth2 token refresh returned invalid JSON.", e)
            }

            val newAccess = JsonParser.extractStringByPath(responseAst, managed.accessTokenJsonPath)
            if (newAccess.isNullOrEmpty()) {
                logRefreshFailure(clockMs() - startMs, statusCode)
                throw IllegalStateException(
                    "OAuth2 refresh response missing access token at path '${managed.accessTokenJsonPath}'.",
                )
            }

            val newRefresh = managed.refreshTokenJsonPath
                ?.takeIf { it.isNotEmpty() }
                ?.let { JsonParser.extractStringByPath(responseAst, it) }

            vault.updateRotatedTokens(newAccessToken = newAccess, newRefreshToken = newRefresh)
        }
    }

    private fun substituteRefreshToken(node: JsonValue, refreshToken: String): JsonValue {
        return when (node) {
            is JsonValue.JsonString -> {
                val replaced = node.value
                    .replace("{{refresh_token}}", refreshToken)
                    .replace("{refresh_token}", refreshToken)
                    .replace("{refreshToken}", refreshToken)
                JsonValue.JsonString(replaced)
            }
            is JsonValue.JsonArray -> JsonValue.JsonArray(
                node.items.map { substituteRefreshToken(it, refreshToken) },
            )
            is JsonValue.JsonObject -> JsonValue.JsonObject(
                node.entries.mapValues { (_, v) -> substituteRefreshToken(v, refreshToken) },
            )
            else -> node
        }
    }

    private fun logRefreshFailure(latencyMs: Long, statusCode: Int?) {
        diskStore.appendLog(
            DiagnosticLogRecord(
                timestampMs = clockMs(),
                endpointId = "_auth_refresh",
                urlTemplateRedacted = "",
                statusCode = statusCode,
                latencyMs = latencyMs.coerceAtLeast(0L),
                bodyBytes = 0L,
                source = "android_auth",
                outcome = "err_auth_refresh_failed",
                errorCode = "err_auth_refresh_failed",
            ),
        )
    }
}
