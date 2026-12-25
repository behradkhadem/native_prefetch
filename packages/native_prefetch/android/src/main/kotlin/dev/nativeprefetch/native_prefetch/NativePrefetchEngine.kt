package dev.nativeprefetch.native_prefetch

import android.content.Context
import androidx.work.Data
import androidx.work.OneTimeWorkRequestBuilder
import androidx.work.OutOfQuotaPolicy
import androidx.work.WorkManager
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.async
import kotlinx.coroutines.awaitAll
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.delay
import kotlinx.coroutines.sync.Semaphore
import kotlinx.coroutines.sync.withPermit
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeoutOrNull
import java.io.ByteArrayOutputStream
import java.io.InputStream
import java.net.HttpURLConnection
import java.net.URL
import java.text.SimpleDateFormat
import java.util.Locale
import java.util.TimeZone
import java.util.zip.GZIPInputStream
import kotlin.random.Random

/**
 * Pure-native authentication hook (Mode 1 extensibility, `docs/SPEC.md` §8.3).
 * Invoked in background workers without starting a Flutter engine.
 */
fun interface NativeAuthProvider {
    suspend fun getAuthHeaders(endpointId: String): Map<String, String>
}

/**
 * Pure-native request signer hook (e.g. HMAC / AWS SigV4, `docs/SPEC.md` §8.3).
 * Returned headers are merged into the outgoing request before execution.
 */
fun interface NativeRequestSigner {
    suspend fun signRequest(
        method: String,
        url: String,
        headers: Map<String, String>,
        bodyBytes: ByteArray?,
    ): Map<String, String>
}

/**
 * Outcome of executing a single endpoint prefetch.
 */
data class PrefetchExecutionResult(
    val endpointId: String,
    val outcome: String,
    val statusCode: Int? = null,
    val errorCode: String? = null,
    val latencyMs: Long = 0L,
    val bodyBytes: Long = 0L,
)

/**
 * Raw HTTP response returned by [PrefetchHttpTransport].
 */
data class RawHttpResponse(
    val statusCode: Int,
    val headers: Map<String, List<String>>,
    val bodyBytes: ByteArray,
    val wasGzipDecoded: Boolean,
)

/**
 * Thrown when streaming response body exceeds the configured byte limit (`5 MB`).
 */
class BodyTooLargeException(val maxBytes: Int) :
    RuntimeException("Response body exceeded limit of $maxBytes bytes.")

/**
 * Injectable HTTP transport for [NativePrefetchEngine] (default: [HttpUrlConnectionTransport]).
 */
fun interface PrefetchHttpTransport {
    suspend fun execute(
        method: String,
        url: String,
        headers: Map<String, String>,
        bodyBytes: ByteArray?,
        timeoutMs: Long,
        maxBodyBytes: Int,
    ): RawHttpResponse
}

/**
 * Production `HttpURLConnection` transport (`docs/SPEC.md` §8.1):
 * - Zero OkHttp transitive dependency overhead.
 * - Explicit gzip inspection (`Content-Encoding: gzip` -> `GZIPInputStream`).
 * - Streaming read aborted immediately if bytes exceed [maxBodyBytes].
 * - Forced socket cleanup in `finally { conn.disconnect() }`.
 */
object HttpUrlConnectionTransport : PrefetchHttpTransport {
    override suspend fun execute(
        method: String,
        url: String,
        headers: Map<String, String>,
        bodyBytes: ByteArray?,
        timeoutMs: Long,
        maxBodyBytes: Int,
    ): RawHttpResponse = withContext(Dispatchers.IO) {
        val timeoutInt = timeoutMs.coerceIn(1_000L, 60_000L).toInt()
        val conn = (URL(url).openConnection() as HttpURLConnection).apply {
            requestMethod = method
            connectTimeout = timeoutInt
            readTimeout = timeoutInt
            useCaches = false
            instanceFollowRedirects = true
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
            val statusCode = conn.responseCode
            val rawHeaders = LinkedHashMap<String, List<String>>()
            conn.headerFields?.forEach { (k, values) ->
                if (k != null && values != null) {
                    rawHeaders[k.lowercase()] = values.toList()
                }
            }

            val isGzip = "gzip".equals(conn.contentEncoding, ignoreCase = true)
            val body: ByteArray = if (statusCode == 304 || statusCode == 204 || method == "HEAD") {
                ByteArray(0)
            } else {
                val stream: InputStream? = if (statusCode in 200..399) {
                    conn.inputStream
                } else {
                    conn.errorStream
                }
                if (stream == null) {
                    ByteArray(0)
                } else {
                    val effectiveStream = if (isGzip) GZIPInputStream(stream) else stream
                    effectiveStream.use { input ->
                        readStreamWithLimit(input, maxBodyBytes)
                    }
                }
            }

            RawHttpResponse(
                statusCode = statusCode,
                headers = rawHeaders,
                bodyBytes = body,
                wasGzipDecoded = isGzip,
            )
        } finally {
            conn.disconnect()
        }
    }

    internal fun readStreamWithLimit(input: InputStream, maxBodyBytes: Int): ByteArray {
        val out = ByteArrayOutputStream()
        val buf = ByteArray(8192)
        var total = 0
        while (true) {
            val read = input.read(buf)
            if (read == -1) break
            total += read
            if (total > maxBodyBytes) {
                throw BodyTooLargeException(maxBodyBytes)
            }
            out.write(buf, 0, read)
        }
        return out.toByteArray()
    }
}

/**
 * Pure-Kotlin background HTTP prefetch engine (`docs/SPEC.md` §7–§9).
 *
 * Executes completely without a FlutterEngine or Dart isolate.
 */
class NativePrefetchEngine(
    private val diskStore: NpfDiskStore,
    private val vault: NativePrefetchVault,
    private val authCoordinator: AuthRefreshCoordinator,
    private val transport: PrefetchHttpTransport = HttpUrlConnectionTransport,
    private val clockMs: () -> Long = { System.currentTimeMillis() },
    private val delayFn: suspend (Long) -> Unit = { delay(it) },
    private val maxBodyBytes: Int = DEFAULT_MAX_BODY_BYTES,
    private val maxConcurrency: Int = DEFAULT_MAX_CONCURRENCY,
) {
    private val concurrencySemaphore = Semaphore(maxConcurrency)

    /**
     * Executes a single allowlisted endpoint prefetch with full SSRF validation,
     * cooldown, host backoff, conditional `304`, header sanitization, and Mode 2 `401` retry.
     */
    suspend fun prefetchEndpoint(
        endpointId: String,
        params: Map<String, String> = emptyMap(),
        source: String = "android_push",
        deadlineMs: Long? = null,
        extraJitterMs: Long = 0L,
    ): PrefetchExecutionResult {
        val startMs = clockMs()
        val manifest = diskStore.readManifest()
        val endpoint = manifest?.findEndpoint(endpointId)
        if (endpoint == null) {
            return recordAndReturn(
                endpointId = endpointId,
                urlTemplate = "",
                source = source,
                outcome = "err_unknown_endpoint",
                errorCode = "err_unknown_endpoint",
                latencyMs = clockMs() - startMs,
            )
        }

        // 1. Validate & substitute URL template parameters (SSRF + injection guard).
        val resolvedUrl = try {
            resolveUrlTemplate(endpoint, params)
        } catch (_: InvalidParamException) {
            return recordAndReturn(
                endpointId = endpoint.id,
                urlTemplate = endpoint.urlTemplate,
                source = source,
                outcome = "err_invalid_param",
                errorCode = "err_invalid_param",
                latencyMs = clockMs() - startMs,
            )
        }

        // 2. Validate & substitute POST JSON body template via AST (never raw string interpolation).
        val requestBodyBytes: ByteArray?
        val requestContentType: String?
        if (endpoint.method.equals("POST", ignoreCase = true) && endpoint.bodyTemplate != null) {
            val substitutedAst = try {
                substituteBodyTemplate(endpoint.bodyTemplate, endpoint.paramValidators, params)
            } catch (_: InvalidParamException) {
                return recordAndReturn(
                    endpointId = endpoint.id,
                    urlTemplate = endpoint.urlTemplate,
                    source = source,
                    outcome = "err_invalid_param",
                    errorCode = "err_invalid_param",
                    latencyMs = clockMs() - startMs,
                )
            }
            requestBodyBytes = JcsSerializer.canonicalizeToBytes(substitutedAst)
            requestContentType = "application/json"
        } else {
            requestBodyBytes = null
            requestContentType = null
        }

        // 3. Host circuit breaker check (`backoff.json`).
        val host = try {
            URL(resolvedUrl).host.lowercase()
        } catch (_: Exception) {
            ""
        }
        if (host.isNotEmpty() && diskStore.isHostInBackoff(host)) {
            return recordAndReturn(
                endpointId = endpoint.id,
                urlTemplate = endpoint.urlTemplate,
                source = source,
                outcome = "skip_host_backoff",
                latencyMs = clockMs() - startMs,
            )
        }

        // 4. Build merged request headers (runtime_headers.json + auth + content-type).
        val runtimeHeaders = diskStore.readRuntimeHeaders()
        val requestHeaders = LinkedHashMap<String, String>(runtimeHeaders)
        if (requestContentType != null) {
            requestHeaders["Content-Type"] = requestContentType
        }

        // 5. Compute deterministic cache key.
        val canonical = RequestCanonicalizer.canonicalize(
            method = endpoint.method,
            url = resolvedUrl,
            body = requestBodyBytes,
            contentType = requestContentType,
            varyHeaders = endpoint.varyHeaders,
            requestHeaders = requestHeaders,
            prehashedUserScope = manifest.userScope,
        )

        if (canonical.missingVaryHeaders.isNotEmpty() && manifest.config.enableDebugLogs) {
            diskStore.appendLog(
                DiagnosticLogRecord(
                    timestampMs = clockMs(),
                    endpointId = endpoint.id,
                    urlTemplateRedacted = endpoint.urlTemplate,
                    statusCode = null,
                    latencyMs = 0L,
                    bodyBytes = 0L,
                    source = source,
                    outcome = "warn_missing_vary_header",
                    errorCode = "warn_missing_vary_header",
                ),
            )
        }

        // 6. Freshness cooldown check (`minRefreshGapSeconds`).
        val existingMeta = diskStore.readEntryMetadata(canonical.cacheKey)
        if (existingMeta != null && endpoint.minRefreshGapSeconds > 0L) {
            val ageMs = clockMs() - existingMeta.fetchedAtMs
            if (ageMs < endpoint.minRefreshGapSeconds * 1000L) {
                return recordAndReturn(
                    endpointId = endpoint.id,
                    urlTemplate = endpoint.urlTemplate,
                    source = source,
                    outcome = "skip_cooldown",
                    latencyMs = clockMs() - startMs,
                )
            }
        }

        // 7. Apply optional randomized jitter (capped at remaining deadline).
        val jitterBound = maxOf(endpoint.jitterMs, extraJitterMs)
        if (jitterBound > 0L) {
            val remaining = deadlineMs?.let { (it - clockMs()).coerceAtLeast(0L) } ?: jitterBound
            val cappedMax = minOf(jitterBound, remaining)
            if (cappedMax > 0L) {
                delayFn(Random.nextLong(0L, cappedMax + 1L))
            }
        }

        // 8. Attach auth headers (Mode 1 provider/static or Mode 2 managed vault) + signer.
        var usedGeneration = 0L
        var usingManagedAuth = false
        if (endpoint.requiresAuth) {
            val authProvider = registeredAuthProvider
            if (authProvider != null) {
                requestHeaders.putAll(authProvider.getAuthHeaders(endpoint.id))
            } else {
                val managed = vault.getManagedAuth()
                if (managed != null && managed.accessToken.isNotEmpty()) {
                    val snapshot = vault.getAuthSnapshot()
                    usedGeneration = snapshot.tokenGeneration
                    usingManagedAuth = true
                    requestHeaders["Authorization"] = "Bearer ${snapshot.accessToken}"
                } else {
                    requestHeaders.putAll(vault.getStaticAuthHeaders())
                }
            }
        }

        // 9. Attach conditional request headers if existing entry has ETag / Last-Modified.
        val conditionalHeaders = LinkedHashMap(requestHeaders)
        existingMeta?.etag?.let { conditionalHeaders["If-None-Match"] = it }
        existingMeta?.lastModified?.let { conditionalHeaders["If-Modified-Since"] = it }

        val dekBytes = if (manifest.config.encryptBodiesAtRest) {
            vault.getOrCreateDek()
        } else {
            null
        }

        return executeHttpWithRetries(
            endpoint = endpoint,
            manifest = manifest,
            canonical = canonical,
            baseHeaders = requestHeaders,
            initialHeaders = conditionalHeaders,
            bodyBytes = requestBodyBytes,
            host = host,
            source = source,
            dekBytes = dekBytes,
            usingManagedAuth = usingManagedAuth,
            usedGeneration = usedGeneration,
            startMs = startMs,
            deadlineMs = deadlineMs,
        )
    }

    /**
     * Executes a standardized `native_prefetch` push JSON payload (`docs/SPEC.md` §7.1):
     * 1. Runs `invalidate` O(k) tag deletions FIRST.
     * 2. Fetches `endpoints` concurrently (bounded by [maxConcurrency]) within `max_wait_ms`.
     */
    suspend fun executePushPayload(
        payloadJson: String,
        source: String = "android_push",
        defaultMaxWaitMs: Long = 5_000L,
    ): List<PrefetchExecutionResult> {
        val root = try {
            JsonParser.parseObject(payloadJson)
        } catch (_: Exception) {
            return emptyList()
        }

        // Step 1: Invalidate BEFORE fetching.
        root.arrayOrNull("invalidate")?.items?.forEach { item ->
            val id = (item as? JsonValue.JsonString)?.value
            if (!id.isNullOrEmpty()) {
                diskStore.invalidateEndpoint(id)
            }
        }

        val maxWaitMs = (root.longOrNull("max_wait_ms") ?: defaultMaxWaitMs)
            .coerceIn(500L, 25_000L)
        val jitterMs = (root.longOrNull("jitter_ms") ?: 0L).coerceAtLeast(0L)
        val deadlineMs = clockMs() + maxWaitMs

        val endpointItems = root.arrayOrNull("endpoints")?.items ?: return emptyList()
        val tasks = ArrayList<Pair<String, Map<String, String>>>()
        for (item in endpointItems) {
            val obj = item as? JsonValue.JsonObject ?: continue
            val id = obj.stringOrNull("id") ?: continue
            val params = LinkedHashMap<String, String>()
            obj.objectOrNull("params")?.entries?.forEach { (k, v) ->
                if (v is JsonValue.JsonString) params[k] = v.value
            }
            tasks.add(id to params)
        }
        if (tasks.isEmpty()) return emptyList()

        return coroutineScope {
            tasks.map { (id, params) ->
                async {
                    concurrencySemaphore.withPermit {
                        prefetchEndpoint(
                            endpointId = id,
                            params = params,
                            source = source,
                            deadlineMs = deadlineMs,
                            extraJitterMs = jitterMs,
                        )
                    }
                }
            }.awaitAll()
        }
    }

    /**
     * Executes all `trigger == "scheduled"` endpoints in `manifest.json` with bounded concurrency.
     */
    suspend fun executeScheduledEndpoints(
        source: String = "android_wm",
    ): List<PrefetchExecutionResult> {
        val manifest = diskStore.readManifest() ?: return emptyList()
        val scheduled = manifest.endpoints.filter { it.trigger == "scheduled" }
        if (scheduled.isEmpty()) return emptyList()

        return coroutineScope {
            scheduled.map { endpoint ->
                async {
                    concurrencySemaphore.withPermit {
                        prefetchEndpoint(
                            endpointId = endpoint.id,
                            params = emptyMap(),
                            source = source,
                        )
                    }
                }
            }.awaitAll()
        }
    }

    private suspend fun executeHttpWithRetries(
        endpoint: PrefetchEndpointConfig,
        manifest: PrefetchManifest,
        canonical: CanonicalizedRequest,
        baseHeaders: Map<String, String>,
        initialHeaders: Map<String, String>,
        bodyBytes: ByteArray?,
        host: String,
        source: String,
        dekBytes: ByteArray?,
        usingManagedAuth: Boolean,
        usedGeneration: Long,
        startMs: Long,
        deadlineMs: Long?,
    ): PrefetchExecutionResult {
        var currentHeaders = LinkedHashMap(initialHeaders)
        var hasRetriedAuth = false
        var hasRetried304 = false

        while (true) {
            val remainingTimeout = deadlineMs?.let { (it - clockMs()).coerceAtLeast(1L) } ?: DEFAULT_TIMEOUT_MS
            if (deadlineMs != null && clockMs() >= deadlineMs) {
                return recordAndReturn(
                    endpointId = endpoint.id,
                    urlTemplate = endpoint.urlTemplate,
                    source = source,
                    outcome = "err_timeout",
                    errorCode = "err_timeout",
                    latencyMs = clockMs() - startMs,
                )
            }

            // Apply optional native request signer right before sending.
            val signer = registeredRequestSigner
            val signedHeaders = if (signer != null) {
                val merged = LinkedHashMap(currentHeaders)
                merged.putAll(signer.signRequest(canonical.method, canonical.normalizedUrl, merged, bodyBytes))
                merged
            } else {
                currentHeaders
            }

            val response: RawHttpResponse? = try {
                withTimeoutOrNull(remainingTimeout) {
                    transport.execute(
                        method = canonical.method,
                        url = canonical.normalizedUrl,
                        headers = signedHeaders,
                        bodyBytes = bodyBytes,
                        timeoutMs = remainingTimeout,
                        maxBodyBytes = maxBodyBytes,
                    )
                }
            } catch (_: BodyTooLargeException) {
                return recordAndReturn(
                    endpointId = endpoint.id,
                    urlTemplate = endpoint.urlTemplate,
                    source = source,
                    outcome = "err_body_too_large",
                    errorCode = "err_body_too_large",
                    latencyMs = clockMs() - startMs,
                )
            } catch (_: Exception) {
                return recordAndReturn(
                    endpointId = endpoint.id,
                    urlTemplate = endpoint.urlTemplate,
                    source = source,
                    outcome = "err_network",
                    errorCode = "err_network",
                    latencyMs = clockMs() - startMs,
                )
            }

            if (response == null) {
                return recordAndReturn(
                    endpointId = endpoint.id,
                    urlTemplate = endpoint.urlTemplate,
                    source = source,
                    outcome = "err_timeout",
                    errorCode = "err_timeout",
                    latencyMs = clockMs() - startMs,
                )
            }

            val code = response.statusCode
            val sanitizedHeaders = sanitizeResponseHeaders(response.headers, response.wasGzipDecoded)

            // Handle 401 with Mode 2 single-flight refresh (at most 1 retry).
            if (code == 401 && usingManagedAuth && !hasRetriedAuth) {
                hasRetriedAuth = true
                val refreshed = try {
                    authCoordinator.refreshAccessToken(usedGeneration)
                } catch (_: Exception) {
                    return recordAndReturn(
                        endpointId = endpoint.id,
                        urlTemplate = endpoint.urlTemplate,
                        source = source,
                        statusCode = 401,
                        outcome = "err_auth_refresh_failed",
                        errorCode = "err_auth_refresh_failed",
                        latencyMs = clockMs() - startMs,
                    )
                }
                if (!refreshed.accessToken.isNullOrEmpty()) {
                    currentHeaders["Authorization"] = "Bearer ${refreshed.accessToken}"
                    continue
                }
            }

            // Handle 429 / 503 Host Circuit Breaker.
            if (code == 429 || code == 503) {
                if (host.isNotEmpty()) {
                    val retryAfterRaw = response.headers["retry-after"]?.firstOrNull()
                    val delaySeconds = parseRetryAfterSeconds(retryAfterRaw, clockMs())
                    diskStore.recordHostBackoff(
                        host = host,
                        backoffUntilMs = clockMs() + delaySeconds * 1000L,
                        reasonStatus = code,
                    )
                }
                val errCode = if (code == 429) "err_http_4xx" else "err_http_5xx"
                return recordAndReturn(
                    endpointId = endpoint.id,
                    urlTemplate = endpoint.urlTemplate,
                    source = source,
                    statusCode = code,
                    outcome = errCode,
                    errorCode = errCode,
                    latencyMs = clockMs() - startMs,
                )
            }

            // Handle 304 Not Modified + ENOENT race recovery.
            if (code == 304) {
                val updated = diskStore.applyNotModifiedUpdate(
                    cacheKey = canonical.cacheKey,
                    endpointId = endpoint.id,
                    responseHeaders = sanitizedHeaders,
                    ttlSeconds = endpoint.ttlSeconds,
                    source = source,
                    dekBytes = dekBytes,
                    encryptBodiesAtRest = manifest.config.encryptBodiesAtRest,
                )
                if (updated) {
                    return recordAndReturn(
                        endpointId = endpoint.id,
                        urlTemplate = endpoint.urlTemplate,
                        source = source,
                        statusCode = 304,
                        outcome = "ok_304",
                        latencyMs = clockMs() - startMs,
                    )
                }
                // Existing entry was unlinked mid-flight: retry unconditionally once if within deadline.
                if (!hasRetried304 && (deadlineMs == null || clockMs() < deadlineMs)) {
                    hasRetried304 = true
                    currentHeaders = LinkedHashMap(baseHeaders)
                    if (usingManagedAuth) {
                        vault.getAuthSnapshot().accessToken?.let {
                            currentHeaders["Authorization"] = "Bearer $it"
                        }
                    }
                    continue
                }
                return recordAndReturn(
                    endpointId = endpoint.id,
                    urlTemplate = endpoint.urlTemplate,
                    source = source,
                    statusCode = 304,
                    outcome = "miss_304_unlinked",
                    errorCode = "miss_304_unlinked",
                    latencyMs = clockMs() - startMs,
                )
            }

            // Handle 2xx success.
            if (code in 200..299) {
                val nowMs = clockMs()
                val metadata = NpfMetadata(
                    v = 1,
                    endpointId = endpoint.id,
                    userScope = canonical.userScope,
                    method = canonical.method,
                    normalizedUrl = canonical.normalizedUrl,
                    statusCode = code,
                    headers = sanitizedHeaders,
                    etag = sanitizedHeaders["etag"]?.firstOrNull(),
                    lastModified = sanitizedHeaders["last-modified"]?.firstOrNull(),
                    fetchedAtMs = nowMs,
                    expiresAtMs = nowMs + endpoint.ttlSeconds * 1000L,
                    source = source,
                )
                diskStore.writeEntry(
                    cacheKey = canonical.cacheKey,
                    endpointId = endpoint.id,
                    metadata = metadata,
                    bodyBytes = response.bodyBytes,
                    dekBytes = dekBytes,
                    maxCacheSizeMb = manifest.config.maxCacheSizeMb,
                    runEviction = true,
                )
                return recordAndReturn(
                    endpointId = endpoint.id,
                    urlTemplate = endpoint.urlTemplate,
                    source = source,
                    statusCode = code,
                    outcome = "ok_200",
                    latencyMs = clockMs() - startMs,
                    bodyBytes = response.bodyBytes.size.toLong(),
                )
            }

            // Other 4xx / 5xx errors.
            val errCode = if (code in 400..499) "err_http_4xx" else "err_http_5xx"
            return recordAndReturn(
                endpointId = endpoint.id,
                urlTemplate = endpoint.urlTemplate,
                source = source,
                statusCode = code,
                outcome = errCode,
                errorCode = errCode,
                latencyMs = clockMs() - startMs,
            )
        }
    }

    private fun recordAndReturn(
        endpointId: String,
        urlTemplate: String,
        source: String,
        outcome: String,
        statusCode: Int? = null,
        errorCode: String? = null,
        latencyMs: Long = 0L,
        bodyBytes: Long = 0L,
    ): PrefetchExecutionResult {
        diskStore.appendLog(
            DiagnosticLogRecord(
                timestampMs = clockMs(),
                endpointId = endpointId,
                urlTemplateRedacted = urlTemplate,
                statusCode = statusCode,
                latencyMs = latencyMs.coerceAtLeast(0L),
                bodyBytes = bodyBytes,
                source = source,
                outcome = outcome,
                errorCode = errorCode,
            ),
        )
        return PrefetchExecutionResult(
            endpointId = endpointId,
            outcome = outcome,
            statusCode = statusCode,
            errorCode = errorCode,
            latencyMs = latencyMs.coerceAtLeast(0L),
            bodyBytes = bodyBytes,
        )
    }

    private class InvalidParamException(message: String) : IllegalArgumentException(message)

    companion object {
        const val DEFAULT_MAX_BODY_BYTES: Int = 5 * 1024 * 1024 // 5 MB
        const val DEFAULT_MAX_CONCURRENCY: Int = 3
        const val DEFAULT_TIMEOUT_MS: Long = 15_000L
        const val DEFAULT_RETRY_AFTER_SECONDS: Long = 60L
        const val MAX_RETRY_AFTER_SECONDS: Long = 3_600L

        private val DEFAULT_PARAM_REGEX = Regex("^[a-zA-Z0-9_-]{1,128}$")
        private val PLACEHOLDER_REGEX = Regex("\\{([a-zA-Z0-9_]+)\\}")

        private val STRIPPED_HEADERS: Set<String> = setOf(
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
        )

        @Volatile
        private var registeredAuthProvider: NativeAuthProvider? = null

        @Volatile
        private var registeredRequestSigner: NativeRequestSigner? = null

        fun registerAuthProvider(provider: NativeAuthProvider?) {
            registeredAuthProvider = provider
        }

        fun registerRequestSigner(signer: NativeRequestSigner?) {
            registeredRequestSigner = signer
        }

        /**
         * Mode C helper (`docs/SPEC.md` §7.3): enqueues an expedited [NativePrefetchPushWorker]
         * from a custom `FirebaseMessagingService` or broadcast receiver in `< 15 ms`.
         */
        fun enqueuePushWork(context: Context, dataMap: Map<String, String>) {
            val payload = dataMap[PAYLOAD_DATA_KEY] ?: return
            enqueuePushPayload(context, payload)
        }

        fun enqueuePushPayload(context: Context, payloadJson: String) {
            val workData = Data.Builder()
                .putString(NativePrefetchPushWorker.KEY_PAYLOAD_JSON, payloadJson)
                .build()
            val request = OneTimeWorkRequestBuilder<NativePrefetchPushWorker>()
                .setInputData(workData)
                .setExpedited(OutOfQuotaPolicy.RUN_AS_NON_EXPEDITED_WORK_REQUEST)
                .build()
            WorkManager.getInstance(context.applicationContext).enqueue(request)
        }

        /**
         * Strips `Set-Cookie`, `Set-Cookie2`, hop-by-hop headers, `Content-Encoding`,
         * and (when gzip-decoded) stale compressed `Content-Length` (`docs/SPEC.md` §8.2).
         */
        fun sanitizeResponseHeaders(
            rawHeaders: Map<String, List<String>>,
            wasGzipDecoded: Boolean,
        ): Map<String, List<String>> {
            val out = LinkedHashMap<String, List<String>>()
            for ((k, values) in rawHeaders) {
                val lower = k.lowercase()
                if (lower in STRIPPED_HEADERS) continue
                if (wasGzipDecoded && lower == "content-length") continue
                out[lower] = values
            }
            return out
        }

        /**
         * Validates and substitutes `{param}` placeholders in `urlTemplate` using RFC 3986
         * percent-encoding (`docs/SPEC.md` §9.1).
         */
        internal fun resolveUrlTemplate(
            endpoint: PrefetchEndpointConfig,
            params: Map<String, String>,
        ): String {
            return PLACEHOLDER_REGEX.replace(endpoint.urlTemplate) { match ->
                val name = match.groupValues[1]
                val value = params[name]
                    ?: throw InvalidParamException("Missing required param '$name'.")
                validateParam(name, value, endpoint.paramValidators)
                RequestCanonicalizer.rfc3986PercentEncode(value)
            }
        }

        /**
         * Traverses the parsed JSON AST of `bodyTemplate` and substitutes `{param}` placeholders
         * in string nodes after regex validation (`docs/SPEC.md` §9.1).
         */
        internal fun substituteBodyTemplate(
            node: JsonValue,
            validators: Map<String, String>,
            params: Map<String, String>,
        ): JsonValue {
            return when (node) {
                is JsonValue.JsonString -> {
                    val replaced = PLACEHOLDER_REGEX.replace(node.value) { match ->
                        val name = match.groupValues[1]
                        val value = params[name]
                            ?: throw InvalidParamException("Missing required body param '$name'.")
                        validateParam(name, value, validators)
                        value
                    }
                    JsonValue.JsonString(replaced)
                }
                is JsonValue.JsonArray -> JsonValue.JsonArray(
                    node.items.map { substituteBodyTemplate(it, validators, params) },
                )
                is JsonValue.JsonObject -> JsonValue.JsonObject(
                    node.entries.mapValues { (_, v) ->
                        substituteBodyTemplate(v, validators, params)
                    },
                )
                else -> node
            }
        }

        private fun validateParam(
            name: String,
            value: String,
            validators: Map<String, String>,
        ) {
            val pattern = validators[name]
            val regex = if (pattern != null) Regex(pattern) else DEFAULT_PARAM_REGEX
            if (!regex.matches(value)) {
                throw InvalidParamException("Param '$name' failed validation.")
            }
        }

        /**
         * Parses HTTP `Retry-After` header (delta-seconds or IMF-fixdate HTTP-date),
         * defaulting to 60s if missing/unparseable and capping at 3600s (`docs/SPEC.md` §8.3).
         */
        fun parseRetryAfterSeconds(headerValue: String?, nowMs: Long): Long {
            if (headerValue.isNullOrBlank()) return DEFAULT_RETRY_AFTER_SECONDS
            val trimmed = headerValue.trim()
            trimmed.toLongOrNull()?.let { delta ->
                return delta.coerceIn(1L, MAX_RETRY_AFTER_SECONDS)
            }
            return try {
                val fmt = SimpleDateFormat("EEE, dd MMM yyyy HH:mm:ss zzz", Locale.US).apply {
                    timeZone = TimeZone.getTimeZone("GMT")
                }
                val parsed = fmt.parse(trimmed) ?: return DEFAULT_RETRY_AFTER_SECONDS
                val deltaSec = (parsed.time - nowMs) / 1000L
                deltaSec.coerceIn(1L, MAX_RETRY_AFTER_SECONDS)
            } catch (_: Exception) {
                DEFAULT_RETRY_AFTER_SECONDS
            }
        }

        const val PAYLOAD_DATA_KEY: String = "native_prefetch"
    }
}
