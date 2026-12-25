package dev.nativeprefetch.native_prefetch

import android.content.Intent
import com.google.crypto.tink.Aead
import com.google.crypto.tink.KeyTemplates
import com.google.crypto.tink.KeysetHandle
import com.google.crypto.tink.aead.AeadConfig
import kotlinx.coroutines.runBlocking
import java.io.ByteArrayInputStream
import java.io.ByteArrayOutputStream
import java.io.File
import java.nio.file.Files
import java.util.zip.GZIPOutputStream
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFailsWith
import kotlin.test.assertFalse
import kotlin.test.assertNotNull
import kotlin.test.assertNull
import kotlin.test.assertTrue

internal class EngineAndReceiverTest {
    private class TestAeadProvider : VaultAeadProvider {
        init {
            AeadConfig.register()
        }
        private var aead: Aead = KeysetHandle.generateNew(KeyTemplates.get("AES256_GCM"))
            .getPrimitive(Aead::class.java)
        override fun getAead(): Aead = aead
        override fun resetKeyset() {
            aead = KeysetHandle.generateNew(KeyTemplates.get("AES256_GCM"))
                .getPrimitive(Aead::class.java)
        }
    }

    private fun sampleManifestJson(
        encryptBodiesAtRest: Boolean = true,
        minRefreshGapSeconds: Long = 0L,
    ): String = """
        {
          "schemaVersion": 1,
          "manifestSha256": "abc",
          "config": {
            "maxCacheSizeMb": 50,
            "allowTokenRefreshInExtension": false,
            "enableDebugLogs": true,
            "encryptBodiesAtRest": $encryptBodiesAtRest
          },
          "userScope": "anonymous",
          "endpoints": [
            {
              "id": "chat_thread",
              "method": "GET",
              "trigger": "on_push",
              "urlTemplate": "https://api.example.com/v1/threads/{threadId}/messages",
              "ttlSeconds": 1800,
              "requiresAuth": true,
              "varyHeaders": ["Accept-Language"],
              "paramValidators": {
                "threadId": "^[0-9a-fA-F-]{2,64}$"
              },
              "minRefreshGapSeconds": $minRefreshGapSeconds
            },
            {
              "id": "search_post",
              "method": "POST",
              "trigger": "on_push",
              "urlTemplate": "https://api.example.com/v1/search",
              "ttlSeconds": 600,
              "requiresAuth": false,
              "varyHeaders": [],
              "paramValidators": {
                "term": "^[a-zA-Z0-9_ -]{1,32}$"
              },
              "bodyTemplate": {
                "query": "{term}",
                "limit": 20
              }
            }
          ]
        }
    """.trimIndent()

    @Test
    fun headerSanitizationStripsCookiesHopByHopAndCompressedContentLength() {
        val raw = mapOf(
            "content-type" to listOf("application/json"),
            "set-cookie" to listOf("session=secret; HttpOnly"),
            "Set-Cookie2" to listOf("s2=secret"),
            "connection" to listOf("keep-alive"),
            "transfer-encoding" to listOf("chunked"),
            "content-encoding" to listOf("gzip"),
            "content-length" to listOf("123"),
            "etag" to listOf("\"abc\""),
        )
        val sanitized = NativePrefetchEngine.sanitizeResponseHeaders(raw, wasGzipDecoded = true)
        assertEquals(setOf("content-type", "etag"), sanitized.keys)
        assertFalse(sanitized.containsKey("set-cookie"))
        assertFalse(sanitized.containsKey("content-encoding"))
        assertFalse(sanitized.containsKey("content-length"))
    }

    @Test
    fun ssrfAndParamValidationRejectMaliciousInputs() = runBlocking {
        val tmpDir = Files.createTempDirectory("ssrf_test").toFile()
        try {
            val store = NpfDiskStore(File(tmpDir, "config"), File(tmpDir, "cache"))
            store.writeManifestIfChanged(sampleManifestJson(), "abc")
            val vault = NativePrefetchVault(store, TestAeadProvider())
            val engine = NativePrefetchEngine(
                diskStore = store,
                vault = vault,
                authCoordinator = AuthRefreshCoordinator(vault, store),
                transport = { _, _, _, _, _, _ -> error("Network must NOT be called on SSRF/invalid param") },
            )

            // Unknown endpoint_id.
            val unknown = engine.prefetchEndpoint("https://evil.com/steal", emptyMap())
            assertEquals("err_unknown_endpoint", unknown.errorCode)

            // Path traversal attempt.
            val traversal = engine.prefetchEndpoint("chat_thread", mapOf("threadId" to "../../admin"))
            assertEquals("err_invalid_param", traversal.errorCode)

            // Query injection attempt.
            val injection = engine.prefetchEndpoint("chat_thread", mapOf("threadId" to "42?admin=true"))
            assertEquals("err_invalid_param", injection.errorCode)

            // Missing required param.
            val missing = engine.prefetchEndpoint("chat_thread", emptyMap())
            assertEquals("err_invalid_param", missing.errorCode)
        } finally {
            tmpDir.deleteRecursively()
        }
    }

    @Test
    fun retryAfterBackoffAndCooldownSkipNetworkCalls() = runBlocking {
        val tmpDir = Files.createTempDirectory("backoff_test").toFile()
        try {
            var now = 1_700_000_000_000L
            val store = NpfDiskStore(File(tmpDir, "config"), File(tmpDir, "cache"), clockMs = { now })
            store.writeManifestIfChanged(sampleManifestJson(minRefreshGapSeconds = 60L), "abc")
            val vault = NativePrefetchVault(store, TestAeadProvider())

            var callCount = 0
            var nextStatus = 429
            val engine = NativePrefetchEngine(
                diskStore = store,
                vault = vault,
                authCoordinator = AuthRefreshCoordinator(vault, store),
                clockMs = { now },
                transport = { _, _, _, _, _, _ ->
                    callCount++
                    if (nextStatus == 429) {
                        RawHttpResponse(429, mapOf("retry-after" to listOf("120")), ByteArray(0), false)
                    } else {
                        RawHttpResponse(200, mapOf("content-type" to listOf("application/json")), """{"ok":true}""".toByteArray(), false)
                    }
                },
            )

            // 1st call gets 429 Retry-After: 120.
            val r1 = engine.prefetchEndpoint("chat_thread", mapOf("threadId" to "aa11"))
            assertEquals("err_http_4xx", r1.outcome)
            assertEquals(1, callCount)

            // 2nd call within 120s is skipped by host circuit breaker.
            now += 30_000L
            val r2 = engine.prefetchEndpoint("chat_thread", mapOf("threadId" to "aa11"))
            assertEquals("skip_host_backoff", r2.outcome)
            assertEquals(1, callCount)

            // After 120s backoff expires, 3rd call succeeds with 200.
            now += 100_000L
            nextStatus = 200
            val r3 = engine.prefetchEndpoint("chat_thread", mapOf("threadId" to "aa11"))
            assertEquals("ok_200", r3.outcome)
            assertEquals(2, callCount)

            // 4th call within 60s minRefreshGapSeconds is skipped by cooldown.
            now += 10_000L
            val r4 = engine.prefetchEndpoint("chat_thread", mapOf("threadId" to "aa11"))
            assertEquals("skip_cooldown", r4.outcome)
            assertEquals(2, callCount)
        } finally {
            tmpDir.deleteRecursively()
        }
    }

    @Test
    fun pushPayloadInvalidatesBeforeFetchingAndSupportsPostJcs() = runBlocking {
        val tmpDir = Files.createTempDirectory("push_test").toFile()
        try {
            val store = NpfDiskStore(File(tmpDir, "config"), File(tmpDir, "cache"))
            store.writeManifestIfChanged(sampleManifestJson(encryptBodiesAtRest = false), "abc")
            val vault = NativePrefetchVault(store, TestAeadProvider())

            // Seed stale entry for chat_thread.
            store.writeEntry(
                cacheKey = "stale_key",
                endpointId = "chat_thread",
                metadata = NpfMetadata(
                    endpointId = "chat_thread",
                    userScope = "anonymous",
                    method = "GET",
                    normalizedUrl = "https://api.example.com/v1/threads/99/messages",
                    statusCode = 200,
                    headers = emptyMap(),
                    fetchedAtMs = 1L,
                    expiresAtMs = Long.MAX_VALUE,
                    source = "android_push",
                ),
                bodyBytes = byteArrayOf(1),
                dekBytes = null,
                runEviction = false,
            )

            var capturedBody: String? = null
            val engine = NativePrefetchEngine(
                diskStore = store,
                vault = vault,
                authCoordinator = AuthRefreshCoordinator(vault, store),
                transport = { _, _, _, bodyBytes, _, _ ->
                    // Verify stale entry was ALREADY invalidated before HTTP fetch ran!
                    assertNull(store.readEntry("stale_key", null))
                    capturedBody = bodyBytes?.toString(Charsets.UTF_8)
                    RawHttpResponse(200, mapOf("content-type" to listOf("application/json")), """{"hits":[]}""".toByteArray(), false)
                },
            )

            val payload = """
                {
                  "invalidate": ["chat_thread"],
                  "endpoints": [
                    { "id": "search_post", "params": { "term": "hello_world" } }
                  ],
                  "max_wait_ms": 2000
                }
            """.trimIndent()

            val results = engine.executePushPayload(payload)
            assertEquals(1, results.size)
            assertEquals("ok_200", results[0].outcome)
            // RFC 8785 JCS sorts keys: "limit" before "query".
            assertEquals("""{"limit":20,"query":"hello_world"}""", capturedBody)
        } finally {
            tmpDir.deleteRecursively()
        }
    }

    @Test
    fun streamLimitAbortsOversizedResponseAndGzipDecompressesCleanly() {
        // Test streaming byte cap.
        val oversized = ByteArray(2048) { 0x41 }
        assertFailsWith<BodyTooLargeException> {
            HttpUrlConnectionTransport.readStreamWithLimit(ByteArrayInputStream(oversized), maxBodyBytes = 1024)
        }

        // Test GZIP decompression via GZIPInputStream matches original uncompressed bytes.
        val original = """{"compressed":true,"data":"hello gzip"}""".toByteArray(Charsets.UTF_8)
        val gzOut = ByteArrayOutputStream()
        GZIPOutputStream(gzOut).use { it.write(original) }
        val decompressed = java.util.zip.GZIPInputStream(ByteArrayInputStream(gzOut.toByteArray())).use {
            HttpUrlConnectionTransport.readStreamWithLimit(it, maxBodyBytes = 4096)
        }
        assertEquals(String(original, Charsets.UTF_8), String(decompressed, Charsets.UTF_8))
    }

    @Test
    fun fcmReceiverFiltersWrappedIntent() {
        val dismissIntent = object : Intent() {
            override fun hasExtra(name: String?): Boolean = name == "wrapped_intent"
        }
        assertTrue(NativePrefetchFcmReceiver.shouldIgnoreIntent(dismissIntent))

        val normalIntent = object : Intent() {
            override fun hasExtra(name: String?): Boolean = false
        }
        assertFalse(NativePrefetchFcmReceiver.shouldIgnoreIntent(normalIntent))
        assertTrue(NativePrefetchFcmReceiver.shouldIgnoreIntent(null))
    }

    @Test
    fun diagnosticLogsAreCappedAt200Entries() {
        val tmpDir = Files.createTempDirectory("logs_test").toFile()
        try {
            val store = NpfDiskStore(File(tmpDir, "config"), File(tmpDir, "cache"))
            for (i in 1..215) {
                store.appendLog(
                    DiagnosticLogRecord(
                        timestampMs = 1_700_000_000_000L + i,
                        endpointId = "ep_$i",
                        urlTemplateRedacted = "https://api.example.com/v1/{id}",
                        statusCode = 200,
                        latencyMs = 12L,
                        bodyBytes = 100L,
                        source = "android_push",
                        outcome = "ok_200",
                    ),
                )
            }
            val recent = store.readRecentLogs(200)
            assertEquals(200, recent.size)
            assertNotNull(store.getStats().lastPrefetchTimestampMs)
        } finally {
            tmpDir.deleteRecursively()
        }
    }
}
