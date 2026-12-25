package dev.nativeprefetch.native_prefetch

import java.io.File
import java.io.FileOutputStream
import java.nio.file.Files
import java.nio.file.StandardCopyOption
import java.util.UUID

/**
 * Global configuration parsed from `manifest.json`.
 */
data class PrefetchGlobalConfig(
    val maxCacheSizeMb: Int = 50,
    val allowTokenRefreshInExtension: Boolean = false,
    val enableDebugLogs: Boolean = false,
    val encryptBodiesAtRest: Boolean = true,
)

/**
 * Declarative endpoint allowlist entry parsed from `manifest.json`.
 */
data class PrefetchEndpointConfig(
    val id: String,
    val method: String,
    val trigger: String,
    val urlTemplate: String,
    val ttlSeconds: Long,
    val intervalSeconds: Long? = null,
    val requiresAuth: Boolean = false,
    val varyHeaders: List<String> = emptyList(),
    val paramValidators: Map<String, String> = emptyMap(),
    val bodyTemplate: JsonValue.JsonObject? = null,
    val jitterMs: Long = 0,
    val minRefreshGapSeconds: Long = 0,
)

/**
 * Complete `manifest.json` model.
 */
data class PrefetchManifest(
    val schemaVersion: Int = 1,
    val manifestSha256: String = "",
    val config: PrefetchGlobalConfig = PrefetchGlobalConfig(),
    val userScope: String = "anonymous",
    val endpoints: List<PrefetchEndpointConfig> = emptyList(),
) {
    fun findEndpoint(id: String): PrefetchEndpointConfig? = endpoints.firstOrNull { it.id == id }

    companion object {
        fun fromJsonString(json: String): PrefetchManifest {
            val root = JsonParser.parseObject(json)
            val schemaVersion = root.intOrNull("schemaVersion") ?: 1
            val manifestSha256 = root.stringOrNull("manifestSha256") ?: ""
            val userScope = root.stringOrNull("userScope") ?: "anonymous"

            val cfgObj = root.objectOrNull("config")
            val config = if (cfgObj != null) {
                PrefetchGlobalConfig(
                    maxCacheSizeMb = cfgObj.intOrNull("maxCacheSizeMb") ?: 50,
                    allowTokenRefreshInExtension = cfgObj.boolOrNull("allowTokenRefreshInExtension") ?: false,
                    enableDebugLogs = cfgObj.boolOrNull("enableDebugLogs") ?: false,
                    encryptBodiesAtRest = cfgObj.boolOrNull("encryptBodiesAtRest") ?: true,
                )
            } else {
                PrefetchGlobalConfig()
            }

            val endpoints = mutableListOf<PrefetchEndpointConfig>()
            val epArr = root.arrayOrNull("endpoints")
            if (epArr != null) {
                for (item in epArr.items) {
                    val ep = item as? JsonValue.JsonObject ?: continue
                    val id = ep.stringOrNull("id") ?: continue
                    val method = ep.stringOrNull("method") ?: "GET"
                    val trigger = ep.stringOrNull("trigger") ?: "on_push"
                    val urlTemplate = ep.stringOrNull("urlTemplate") ?: continue
                    val ttlSeconds = ep.longOrNull("ttlSeconds") ?: 1800L
                    val intervalSeconds = ep.longOrNull("intervalSeconds")
                    val requiresAuth = ep.boolOrNull("requiresAuth") ?: false
                    val varyHeaders = ep.arrayOrNull("varyHeaders")
                        ?.items
                        ?.mapNotNull { (it as? JsonValue.JsonString)?.value }
                        ?: emptyList()
                    val validators = LinkedHashMap<String, String>()
                    ep.objectOrNull("paramValidators")?.entries?.forEach { (k, v) ->
                        if (v is JsonValue.JsonString) validators[k] = v.value
                    }
                    val bodyTemplate = ep.objectOrNull("bodyTemplate")
                    val jitterMs = ep.longOrNull("jitterMs") ?: 0L
                    val minRefreshGapSeconds = ep.longOrNull("minRefreshGapSeconds") ?: 0L

                    endpoints.add(
                        PrefetchEndpointConfig(
                            id = id,
                            method = method,
                            trigger = trigger,
                            urlTemplate = urlTemplate,
                            ttlSeconds = ttlSeconds,
                            intervalSeconds = intervalSeconds,
                            requiresAuth = requiresAuth,
                            varyHeaders = varyHeaders,
                            paramValidators = validators,
                            bodyTemplate = bodyTemplate,
                            jitterMs = jitterMs,
                            minRefreshGapSeconds = minRefreshGapSeconds,
                        ),
                    )
                }
            }

            return PrefetchManifest(
                schemaVersion = schemaVersion,
                manifestSha256 = manifestSha256,
                config = config,
                userScope = userScope,
                endpoints = endpoints,
            )
        }
    }
}

/**
 * Per-host Retry-After backoff entry persisted in `backoff.json`.
 */
data class HostBackoffEntry(
    val backoffUntilMs: Long,
    val reasonStatus: Int,
)

/**
 * PII-redacted diagnostic log record persisted in `logs/<timestamp_ms>_<uuid>.json`.
 */
data class DiagnosticLogRecord(
    val timestampMs: Long,
    val endpointId: String,
    val urlTemplateRedacted: String,
    val statusCode: Int? = null,
    val latencyMs: Long,
    val bodyBytes: Long,
    val source: String,
    val outcome: String,
    val errorCode: String? = null,
) {
    fun toJsonString(): String {
        val map = LinkedHashMap<String, JsonValue>()
        map["timestampMs"] = JsonValue.JsonNumber(timestampMs.toDouble(), timestampMs)
        map["endpointId"] = JsonValue.JsonString(endpointId)
        map["urlTemplateRedacted"] = JsonValue.JsonString(urlTemplateRedacted)
        if (statusCode != null) {
            map["statusCode"] = JsonValue.JsonNumber(statusCode.toDouble(), statusCode.toLong())
        }
        map["latencyMs"] = JsonValue.JsonNumber(latencyMs.toDouble(), latencyMs)
        map["bodyBytes"] = JsonValue.JsonNumber(bodyBytes.toDouble(), bodyBytes)
        map["source"] = JsonValue.JsonString(source)
        map["outcome"] = JsonValue.JsonString(outcome)
        if (errorCode != null) {
            map["errorCode"] = JsonValue.JsonString(errorCode)
        }
        return JcsSerializer.canonicalize(JsonValue.JsonObject(map))
    }

    companion object {
        fun fromJsonString(json: String): DiagnosticLogRecord? {
            return try {
                val obj = JsonParser.parseObject(json)
                DiagnosticLogRecord(
                    timestampMs = obj.longOrNull("timestampMs") ?: return null,
                    endpointId = obj.stringOrNull("endpointId") ?: return null,
                    urlTemplateRedacted = obj.stringOrNull("urlTemplateRedacted") ?: "",
                    statusCode = obj.intOrNull("statusCode"),
                    latencyMs = obj.longOrNull("latencyMs") ?: 0L,
                    bodyBytes = obj.longOrNull("bodyBytes") ?: 0L,
                    source = obj.stringOrNull("source") ?: "unknown",
                    outcome = obj.stringOrNull("outcome") ?: "unknown",
                    errorCode = obj.stringOrNull("errorCode"),
                )
            } catch (_: Exception) {
                null
            }
        }
    }
}

/**
 * Lock-free atomic disk store managing split `configRoot` and `cacheRoot` directories
 * (`docs/SPEC.md` §3 & §4.4).
 */
class NpfDiskStore(
    val configRoot: File,
    val cacheRoot: File,
    private val clockMs: () -> Long = { System.currentTimeMillis() },
) {
    val entriesDir: File get() = File(cacheRoot, "entries")
    val tagsDir: File get() = File(cacheRoot, "tags")
    val logsDir: File get() = File(cacheRoot, "logs")

    val manifestFile: File get() = File(configRoot, "manifest.json")
    val runtimeHeadersFile: File get() = File(configRoot, "runtime_headers.json")
    val backoffFile: File get() = File(configRoot, "backoff.json")
    val vaultFile: File get() = File(configRoot, "vault.bin")

    fun ensureDirectories() {
        configRoot.mkdirs()
        entriesDir.mkdirs()
        tagsDir.mkdirs()
        logsDir.mkdirs()
    }

    // -------------------------------------------------------------------------
    // Manifest & Runtime Config Persistence
    // -------------------------------------------------------------------------

    fun readManifest(): PrefetchManifest? {
        if (!manifestFile.exists()) return null
        return try {
            PrefetchManifest.fromJsonString(manifestFile.readText(Charsets.UTF_8))
        } catch (_: Exception) {
            null
        }
    }

    /**
     * Atomically persists `manifest.json` if `manifestSha256` differs from disk.
     * Returns `true` if a write occurred, `false` on fast-path skip.
     */
    fun writeManifestIfChanged(manifestJson: String, manifestSha256: String): Boolean {
        ensureDirectories()
        val existing = readManifest()
        if (existing != null && existing.manifestSha256 == manifestSha256) {
            return false
        }
        atomicWriteBytes(manifestFile, manifestJson.toByteArray(Charsets.UTF_8))
        return true
    }

    fun updateUserScope(userScope: String?) {
        ensureDirectories()
        val normalizedScope = if (userScope.isNullOrEmpty()) "anonymous" else userScope
        if (!manifestFile.exists()) {
            val minimal = JsonValue.JsonObject(
                linkedMapOf(
                    "schemaVersion" to JsonValue.JsonNumber(1.0, 1L),
                    "manifestSha256" to JsonValue.JsonString(""),
                    "userScope" to JsonValue.JsonString(normalizedScope),
                    "endpoints" to JsonValue.JsonArray(emptyList()),
                ),
            )
            atomicWriteBytes(manifestFile, JcsSerializer.canonicalizeToBytes(minimal))
            return
        }
        val parsed = try {
            JsonParser.parseObject(manifestFile.readText(Charsets.UTF_8))
        } catch (_: Exception) {
            return
        }
        val updatedEntries = LinkedHashMap(parsed.entries)
        updatedEntries["userScope"] = JsonValue.JsonString(normalizedScope)
        atomicWriteBytes(
            manifestFile,
            JcsSerializer.canonicalizeToBytes(JsonValue.JsonObject(updatedEntries)),
        )
    }

    fun readRuntimeHeaders(): Map<String, String> {
        if (!runtimeHeadersFile.exists()) return emptyMap()
        return try {
            val obj = JsonParser.parseObject(runtimeHeadersFile.readText(Charsets.UTF_8))
            val out = LinkedHashMap<String, String>()
            for ((k, v) in obj.entries) {
                if (v is JsonValue.JsonString) out[k] = v.value
            }
            out
        } catch (_: Exception) {
            emptyMap()
        }
    }

    fun writeRuntimeHeaders(headers: Map<String, String>) {
        ensureDirectories()
        val map = LinkedHashMap<String, JsonValue>()
        for ((k, v) in headers) {
            map[k] = JsonValue.JsonString(v)
        }
        atomicWriteBytes(
            runtimeHeadersFile,
            JcsSerializer.canonicalizeToBytes(JsonValue.JsonObject(map)),
        )
    }

    // -------------------------------------------------------------------------
    // Per-Host Retry-After Circuit Breaker (`backoff.json`)
    // -------------------------------------------------------------------------

    fun readBackoffMap(): Map<String, HostBackoffEntry> {
        if (!backoffFile.exists()) return emptyMap()
        return try {
            val root = JsonParser.parseObject(backoffFile.readText(Charsets.UTF_8))
            val hosts = root.objectOrNull("hosts") ?: return emptyMap()
            val out = LinkedHashMap<String, HostBackoffEntry>()
            for ((host, node) in hosts.entries) {
                val obj = node as? JsonValue.JsonObject ?: continue
                val until = obj.longOrNull("backoffUntilMs") ?: continue
                val status = obj.intOrNull("reasonStatus") ?: 429
                out[host.lowercase()] = HostBackoffEntry(until, status)
            }
            out
        } catch (_: Exception) {
            emptyMap()
        }
    }

    fun isHostInBackoff(host: String): Boolean {
        val entry = readBackoffMap()[host.lowercase()] ?: return false
        return clockMs() < entry.backoffUntilMs
    }

    fun recordHostBackoff(host: String, backoffUntilMs: Long, reasonStatus: Int) {
        ensureDirectories()
        val current = LinkedHashMap(readBackoffMap())
        current[host.lowercase()] = HostBackoffEntry(backoffUntilMs, reasonStatus)
        val hostsJson = LinkedHashMap<String, JsonValue>()
        for ((h, entry) in current) {
            hostsJson[h] = JsonValue.JsonObject(
                linkedMapOf(
                    "backoffUntilMs" to JsonValue.JsonNumber(entry.backoffUntilMs.toDouble(), entry.backoffUntilMs),
                    "reasonStatus" to JsonValue.JsonNumber(entry.reasonStatus.toDouble(), entry.reasonStatus.toLong()),
                ),
            )
        }
        val doc = JsonValue.JsonObject(
            linkedMapOf(
                "schemaVersion" to JsonValue.JsonNumber(1.0, 1L),
                "hosts" to JsonValue.JsonObject(hostsJson),
            ),
        )
        atomicWriteBytes(backoffFile, JcsSerializer.canonicalizeToBytes(doc))
    }

    // -------------------------------------------------------------------------
    // Lock-Free Atomic `.npf` Entry Write, Read, `304`, Tag Invalidation, Eviction
    // -------------------------------------------------------------------------

    fun entryFile(cacheKey: String): File = File(entriesDir, "$cacheKey.npf")

    fun tagFile(endpointId: String, cacheKey: String): File =
        File(File(tagsDir, sanitizeTagSegment(endpointId)), cacheKey)

    /**
     * Atomically writes an `NPF1` entry (`docs/SPEC.md` §4.4):
     * 1. Create zero-byte tag marker `tags/<endpointId>/<key>` FIRST.
     * 2. Write temp file `entries/<key>.npf.tmp.<pid>.<tid>`, fsync, close, atomic rename.
     */
    fun writeEntry(
        cacheKey: String,
        endpointId: String,
        metadata: NpfMetadata,
        bodyBytes: ByteArray,
        dekBytes: ByteArray?,
        maxCacheSizeMb: Int = 50,
        runEviction: Boolean = true,
    ) {
        val npfBytes = NpfCodec.encode(
            metadata = metadata,
            bodyBytes = bodyBytes,
            dekBytes = dekBytes,
        )
        writeEncodedEntry(
            cacheKey = cacheKey,
            endpointId = endpointId,
            npfBytes = npfBytes,
            maxCacheSizeMb = maxCacheSizeMb,
            runEviction = runEviction,
        )
    }

    fun writeEntryRawMetadata(
        cacheKey: String,
        endpointId: String,
        metadataJson: String,
        bodyBytes: ByteArray,
        dekBytes: ByteArray?,
        maxCacheSizeMb: Int = 50,
    ) {
        val npfBytes = NpfCodec.encodeRawMetadata(
            metadataBytes = metadataJson.toByteArray(Charsets.UTF_8),
            bodyBytes = bodyBytes,
            dekBytes = dekBytes,
        )
        writeEncodedEntry(
            cacheKey = cacheKey,
            endpointId = endpointId,
            npfBytes = npfBytes,
            maxCacheSizeMb = maxCacheSizeMb,
            runEviction = true,
        )
    }

    private fun writeEncodedEntry(
        cacheKey: String,
        endpointId: String,
        npfBytes: ByteArray,
        maxCacheSizeMb: Int,
        runEviction: Boolean,
    ) {
        ensureDirectories()
        // Step 1: Tag marker first.
        val tag = tagFile(endpointId, cacheKey)
        tag.parentFile?.mkdirs()
        if (!tag.exists()) {
            tag.createNewFile()
        }

        // Step 2: Write temp file, fsync, close, atomic rename.
        val target = entryFile(cacheKey)
        atomicWriteBytes(target, npfBytes)

        // Step 3: Write-time bounded FIFO eviction.
        if (runEviction) {
            evictIfNeeded(maxCacheSizeMb)
        }
    }

    fun readEntryMetadata(cacheKey: String): NpfMetadata? {
        val file = entryFile(cacheKey)
        if (!file.exists()) return null
        return try {
            NpfCodec.decodeMetadataOnly(file.readBytes()).first
        } catch (_: Exception) {
            null
        }
    }

    fun readEntry(cacheKey: String, dekBytes: ByteArray?): NpfEntry? {
        val file = entryFile(cacheKey)
        if (!file.exists()) return null
        return try {
            NpfCodec.decode(file.readBytes(), dekBytes = dekBytes, cacheKey = cacheKey)
        } catch (_: Exception) {
            null
        }
    }

    /**
     * Applies a `304 Not Modified` update (`docs/SPEC.md` §4.4):
     * - Merges RFC 9110 §15.4.5 headers (`etag`, `cache-control`, `expires`, `date`, `last-modified`).
     * - If encrypted, decrypts with old AAD + old nonce and re-encrypts with a fresh 12-byte nonce + new AAD.
     * - Returns `false` if the existing `.npf` file disappeared mid-flight (`ENOENT`).
     */
    fun applyNotModifiedUpdate(
        cacheKey: String,
        endpointId: String,
        responseHeaders: Map<String, List<String>>,
        ttlSeconds: Long,
        source: String,
        dekBytes: ByteArray?,
        encryptBodiesAtRest: Boolean,
    ): Boolean {
        val file = entryFile(cacheKey)
        if (!file.exists()) return false
        val existingBytes = try {
            file.readBytes()
        } catch (_: Exception) {
            return false
        }
        val existing = try {
            NpfCodec.decode(existingBytes, dekBytes = dekBytes, cacheKey = cacheKey)
        } catch (_: Exception) {
            return false
        }

        val mergedHeaders = LinkedHashMap<String, List<String>>(existing.metadata.headers)
        val mergeable = setOf("etag", "cache-control", "expires", "date", "last-modified")
        for ((k, v) in responseHeaders) {
            val lower = k.lowercase()
            if (lower in mergeable && v.isNotEmpty()) {
                mergedHeaders[lower] = v
            }
        }

        val nowMs = clockMs()
        val newEtag = mergedHeaders["etag"]?.firstOrNull() ?: existing.metadata.etag
        val newLastModified = mergedHeaders["last-modified"]?.firstOrNull() ?: existing.metadata.lastModified
        val updatedMeta = existing.metadata.copy(
            headers = mergedHeaders,
            etag = newEtag,
            lastModified = newLastModified,
            fetchedAtMs = nowMs,
            expiresAtMs = nowMs + ttlSeconds * 1000L,
            source = source,
        )

        val effectiveDek = if (encryptBodiesAtRest) dekBytes else null
        writeEntry(
            cacheKey = cacheKey,
            endpointId = endpointId,
            metadata = updatedMeta,
            bodyBytes = existing.bodyBytes,
            dekBytes = effectiveDek,
            runEviction = false,
        )
        return true
    }

    /**
     * O(k) tag-based invalidation (`docs/SPEC.md` §4.4): deletes all entries tagged under [endpointId]
     * without scanning or opening other `.npf` files.
     */
    fun invalidateEndpoint(endpointId: String): Int {
        val epTagDir = File(tagsDir, sanitizeTagSegment(endpointId))
        if (!epTagDir.exists() || !epTagDir.isDirectory) return 0
        var removed = 0
        val markers = epTagDir.listFiles() ?: return 0
        for (marker in markers) {
            val key = marker.name
            entryFile(key).delete()
            marker.delete()
            removed++
        }
        epTagDir.delete()
        return removed
    }

    /**
     * Write-time bounded FIFO eviction (`docs/SPEC.md` §4.4):
     * 1. Delete orphaned `*.tmp.*` files older than 60s.
     * 2. Delete expired entries (`expiresAtMs < nowMs`) and their tags.
     * 3. If total `entries/` bytes > `maxCacheSizeMb * 1024 * 1024`, delete oldest by ascending `mtime`
     *    until total bytes <= 85% of budget.
     */
    fun evictIfNeeded(maxCacheSizeMb: Int) {
        if (!entriesDir.exists()) return
        val nowMs = clockMs()
        val files = entriesDir.listFiles() ?: return

        val liveEntries = ArrayList<File>()
        var totalBytes = 0L

        for (file in files) {
            if (!file.isFile) continue
            val name = file.name
            if (name.contains(".tmp.")) {
                if (nowMs - file.lastModified() > 60_000L) {
                    file.delete()
                }
                continue
            }
            if (!name.endsWith(".npf")) continue

            val key = name.removeSuffix(".npf")
            val meta = try {
                NpfCodec.decodeMetadataOnly(file.readBytes()).first
            } catch (_: Exception) {
                // Corrupt file: remove it.
                file.delete()
                continue
            }

            if (meta.expiresAtMs < nowMs) {
                file.delete()
                tagFile(meta.endpointId, key).delete()
                continue
            }

            liveEntries.add(file)
            totalBytes += file.length()
        }

        val budgetBytes = maxCacheSizeMb.toLong().coerceAtLeast(1L) * 1024L * 1024L
        if (totalBytes <= budgetBytes) return

        val targetBytes = (budgetBytes * 85L) / 100L
        liveEntries.sortBy { it.lastModified() }

        for (file in liveEntries) {
            if (totalBytes <= targetBytes) break
            val key = file.name.removeSuffix(".npf")
            val meta = try {
                NpfCodec.decodeMetadataOnly(file.readBytes()).first
            } catch (_: Exception) {
                null
            }
            val size = file.length()
            if (file.delete()) {
                totalBytes -= size
                if (meta != null) {
                    tagFile(meta.endpointId, key).delete()
                }
            }
        }
    }

    // -------------------------------------------------------------------------
    // PII-Redacted Diagnostic Logs (`logs/<timestamp_ms>_<uuid>.json`, max 200)
    // -------------------------------------------------------------------------

    fun appendLog(record: DiagnosticLogRecord) {
        ensureDirectories()
        val fileName = "${record.timestampMs}_${UUID.randomUUID()}.json"
        val file = File(logsDir, fileName)
        try {
            atomicWriteBytes(file, record.toJsonString().toByteArray(Charsets.UTF_8))
            pruneLogsIfNeeded()
        } catch (_: Exception) {
            // Diagnostics must never crash prefetching.
        }
    }

    fun readRecentLogs(limit: Int): List<DiagnosticLogRecord> {
        if (!logsDir.exists()) return emptyList()
        val capped = limit.coerceIn(0, MAX_LOG_FILES)
        if (capped == 0) return emptyList()
        val files = logsDir.listFiles { f -> f.isFile && f.name.endsWith(".json") }
            ?.sortedByDescending { it.name }
            ?: return emptyList()

        val out = ArrayList<DiagnosticLogRecord>(minOf(capped, files.size))
        for (file in files) {
            if (out.size >= capped) break
            val rec = try {
                DiagnosticLogRecord.fromJsonString(file.readText(Charsets.UTF_8))
            } catch (_: Exception) {
                null
            }
            if (rec != null) out.add(rec)
        }
        return out
    }

    private fun pruneLogsIfNeeded() {
        val files = logsDir.listFiles { f -> f.isFile && f.name.endsWith(".json") } ?: return
        if (files.size <= MAX_LOG_FILES) return
        files.sortBy { it.name }
        val toDelete = files.size - MAX_LOG_FILES
        for (i in 0 until toDelete) {
            files[i].delete()
        }
    }

    // -------------------------------------------------------------------------
    // Stats & ClearAll
    // -------------------------------------------------------------------------

    fun getStats(): PrefetchStatsMessage {
        var entryCount = 0L
        var totalBytes = 0L
        var lastPrefetchTs: Long? = null

        entriesDir.listFiles()?.forEach { f ->
            if (f.isFile && f.name.endsWith(".npf")) {
                entryCount++
                totalBytes += f.length()
            }
        }

        val nowMs = clockMs()
        val activeBackoffs = readBackoffMap().values.count { nowMs < it.backoffUntilMs }.toLong()

        val newestLog = readRecentLogs(1).firstOrNull()
        if (newestLog != null) {
            lastPrefetchTs = newestLog.timestampMs
        }

        return PrefetchStatsMessage(
            entryCount = entryCount,
            totalCacheBytes = totalBytes,
            backoffHostCount = activeBackoffs,
            lastPrefetchTimestampMs = lastPrefetchTs,
        )
    }

    fun clearCacheAndBackoff() {
        entriesDir.deleteRecursively()
        tagsDir.deleteRecursively()
        logsDir.deleteRecursively()
        backoffFile.delete()
        ensureDirectories()
    }

    // -------------------------------------------------------------------------
    // Low-Level Atomic File Helpers
    // -------------------------------------------------------------------------

    fun atomicWriteBytes(target: File, bytes: ByteArray) {
        target.parentFile?.mkdirs()
        val pid = try {
            android.os.Process.myPid()
        } catch (_: Throwable) {
            0
        }
        val tid = Thread.currentThread().id
        val tmp = File(target.parentFile, "${target.name}.tmp.$pid.$tid.${UUID.randomUUID()}")
        try {
            FileOutputStream(tmp).use { fos ->
                fos.write(bytes)
                fos.flush()
                try {
                    fos.fd.sync()
                } catch (_: Exception) {
                    // Ignore fsync failure on virtual/test filesystems.
                }
            }
            try {
                Files.move(
                    tmp.toPath(),
                    target.toPath(),
                    StandardCopyOption.ATOMIC_MOVE,
                    StandardCopyOption.REPLACE_EXISTING,
                )
            } catch (_: Throwable) {
                if (!tmp.renameTo(target)) {
                    target.delete()
                    if (!tmp.renameTo(target)) {
                        tmp.copyTo(target, overwrite = true)
                        tmp.delete()
                    }
                }
            }
        } catch (t: Throwable) {
            tmp.delete()
            throw t
        }
    }

    private fun sanitizeTagSegment(endpointId: String): String =
        endpointId.replace(Regex("[^a-zA-Z0-9._-]"), "_")

    companion object {
        const val MAX_LOG_FILES: Int = 200
    }
}
