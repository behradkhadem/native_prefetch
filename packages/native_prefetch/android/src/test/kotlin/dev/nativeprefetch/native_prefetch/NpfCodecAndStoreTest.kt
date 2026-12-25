package dev.nativeprefetch.native_prefetch

import java.io.File
import java.nio.file.Files
import kotlin.test.Test
import kotlin.test.assertContentEquals
import kotlin.test.assertEquals
import kotlin.test.assertFailsWith
import kotlin.test.assertFalse
import kotlin.test.assertNotNull
import kotlin.test.assertNull
import kotlin.test.assertTrue

internal class NpfCodecAndStoreTest {
    private val testDek = ByteArray(32) { (it + 1).toByte() }

    private fun sampleMeta(
        endpointId: String = "chat_thread",
        fetchedAtMs: Long = 1_700_000_000_000L,
        expiresAtMs: Long = 1_700_001_800_000L,
        etag: String? = "\"v1\"",
    ) = NpfMetadata(
        v = 1,
        endpointId = endpointId,
        userScope = "anonymous",
        method = "GET",
        normalizedUrl = "https://api.example.com/v1/threads/42",
        statusCode = 200,
        headers = mapOf("content-type" to listOf("application/json")),
        etag = etag,
        lastModified = "Mon, 21 Dec 2026 07:30:00 GMT",
        fetchedAtMs = fetchedAtMs,
        expiresAtMs = expiresAtMs,
        source = "android_push",
    )

    @Test
    fun unencryptedRoundTripPreservesMetadataAndBody() {
        val body = """{"hello":"world"}""".toByteArray(Charsets.UTF_8)
        val encoded = NpfCodec.encode(sampleMeta(), body, dekBytes = null)
        val decoded = NpfCodec.decode(encoded, dekBytes = null, cacheKey = "k1")

        assertFalse(decoded.isEncrypted)
        assertEquals("chat_thread", decoded.metadata.endpointId)
        assertContentEquals(body, decoded.bodyBytes)
    }

    @Test
    fun encryptedRoundTripAndAeadTamperFailClosed() {
        val body = """{"secret":"payload-123"}""".toByteArray(Charsets.UTF_8)
        val encoded = NpfCodec.encode(sampleMeta(), body, dekBytes = testDek)

        val decoded = NpfCodec.decode(encoded, dekBytes = testDek, cacheKey = "k1")
        assertTrue(decoded.isEncrypted)
        assertContentEquals(body, decoded.bodyBytes)

        // Missing DEK throws NpfMissingDekException.
        assertFailsWith<NpfMissingDekException> {
            NpfCodec.decode(encoded, dekBytes = null)
        }

        // Tamper 1: flip a bit inside metadata JSON (AAD) -> MUST fail AEAD tag check.
        val tamperedHeader = encoded.copyOf()
        tamperedHeader[20] = (tamperedHeader[20].toInt() xor 0x01).toByte()
        assertFailsWith<NpfCorruptOrTamperedException> {
            NpfCodec.decode(tamperedHeader, dekBytes = testDek)
        }

        // Tamper 2: flip a bit inside ciphertext/tag -> MUST fail AEAD tag check.
        val tamperedBody = encoded.copyOf()
        tamperedBody[tamperedBody.lastIndex] = (tamperedBody[tamperedBody.lastIndex].toInt() xor 0xFF).toByte()
        assertFailsWith<NpfCorruptOrTamperedException> {
            NpfCodec.decode(tamperedBody, dekBytes = testDek)
        }

        // Tamper 3: wrong DEK -> MUST fail AEAD tag check.
        val wrongDek = ByteArray(32) { 0x42 }
        assertFailsWith<NpfCorruptOrTamperedException> {
            NpfCodec.decode(encoded, dekBytes = wrongDek)
        }
    }

    @Test
    fun notModifiedReEncryptsWithFreshNonceAndNewAad() {
        val tmpDir = Files.createTempDirectory("npf_store_test").toFile()
        try {
            var now = 1_700_000_000_000L
            val store = NpfDiskStore(
                configRoot = File(tmpDir, "config"),
                cacheRoot = File(tmpDir, "cache"),
                clockMs = { now },
            )
            val body = """{"messages":[1,2,3]}""".toByteArray(Charsets.UTF_8)
            store.writeEntry(
                cacheKey = "abc123",
                endpointId = "chat_thread",
                metadata = sampleMeta(fetchedAtMs = now, expiresAtMs = now + 60_000L, etag = "\"v1\""),
                bodyBytes = body,
                dekBytes = testDek,
            )

            val beforeBytes = store.entryFile("abc123").readBytes()
            val beforeMetaLen = java.nio.ByteBuffer.wrap(beforeBytes, 8, 4).int
            val beforeNonce = beforeBytes.copyOfRange(12 + beforeMetaLen, 12 + beforeMetaLen + 12)

            now += 30_000L
            val updated = store.applyNotModifiedUpdate(
                cacheKey = "abc123",
                endpointId = "chat_thread",
                responseHeaders = mapOf("etag" to listOf("\"v2\"")),
                ttlSeconds = 120L,
                source = "android_wm",
                dekBytes = testDek,
                encryptBodiesAtRest = true,
            )
            assertTrue(updated)

            val afterBytes = store.entryFile("abc123").readBytes()
            val afterMetaLen = java.nio.ByteBuffer.wrap(afterBytes, 8, 4).int
            val afterNonce = afterBytes.copyOfRange(12 + afterMetaLen, 12 + afterMetaLen + 12)
            assertFalse(beforeNonce.contentEquals(afterNonce), "304 re-encryption MUST use a fresh 12-byte nonce")

            val decoded = store.readEntry("abc123", testDek)
            assertNotNull(decoded)
            assertEquals("\"v2\"", decoded.metadata.etag)
            assertEquals(now + 120_000L, decoded.metadata.expiresAtMs)
            assertContentEquals(body, decoded.bodyBytes)
        } finally {
            tmpDir.deleteRecursively()
        }
    }

    @Test
    fun tagInvalidationAndExpiredEvictionWorkCorrectly() {
        val tmpDir = Files.createTempDirectory("npf_evict_test").toFile()
        try {
            var now = 1_700_000_000_000L
            val store = NpfDiskStore(
                configRoot = File(tmpDir, "config"),
                cacheRoot = File(tmpDir, "cache"),
                clockMs = { now },
            )
            store.writeEntry("k_keep", "ep_a", sampleMeta("ep_a", now, now + 60_000L), byteArrayOf(1), null, runEviction = false)
            store.writeEntry("k_inv", "ep_b", sampleMeta("ep_b", now, now + 60_000L), byteArrayOf(2), null, runEviction = false)
            store.writeEntry("k_exp", "ep_a", sampleMeta("ep_a", now, now - 1_000L), byteArrayOf(3), null, runEviction = false)

            // Create orphaned tmp file older than 60s.
            val orphanTmp = File(store.entriesDir, "orphan.npf.tmp.1.2")
            orphanTmp.writeBytes(byteArrayOf(9, 9))
            orphanTmp.setLastModified(now - 120_000L)

            assertEquals(1, store.invalidateEndpoint("ep_b"))
            assertNull(store.readEntry("k_inv", null))
            assertNotNull(store.readEntry("k_keep", null))

            store.evictIfNeeded(maxCacheSizeMb = 50)
            assertFalse(orphanTmp.exists(), "Orphaned tmp file > 60s should be evicted")
            assertNull(store.readEntry("k_exp", null), "Expired entry should be evicted")
            assertNotNull(store.readEntry("k_keep", null), "Fresh entry should remain")
        } finally {
            tmpDir.deleteRecursively()
        }
    }
}
