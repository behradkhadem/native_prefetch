package dev.nativeprefetch.native_prefetch

import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.security.SecureRandom
import javax.crypto.AEADBadTagException
import javax.crypto.Cipher
import javax.crypto.spec.GCMParameterSpec
import javax.crypto.spec.SecretKeySpec

/**
 * Thrown when an `.npf` file fails magic, header, JSON, or AES-256-GCM AEAD verification.
 */
class NpfCorruptOrTamperedException(message: String, cause: Throwable? = null) :
    RuntimeException(message, cause)

/**
 * Thrown when an encrypted `.npf` entry is decoded without a DEK.
 */
class NpfMissingDekException(
    message: String = "Encrypted NPF1 entry cannot be decrypted without a DEK.",
) : RuntimeException(message)

/**
 * Binary wire-format constants for `NPF1` (`docs/SPEC.md` §4.1).
 */
object NpfFormat {
    val MAGIC_BYTES: ByteArray = byteArrayOf(0x4E, 0x50, 0x46, 0x31) // "NPF1"
    const val FIXED_HEADER_BYTES: Int = 12
    const val MAX_METADATA_BYTES: Int = 65536
    const val FLAG_BODY_ENCRYPTED_AES_256_GCM: Int = 0x0001
    const val FLAG_RESERVED_MASK: Int = 0xFFFE
    const val GCM_NONCE_BYTES: Int = 12
    const val GCM_TAG_BYTES: Int = 16
    const val GCM_TAG_BITS: Int = 128
    const val DEK_BYTES: Int = 32
}

/**
 * Metadata header persisted as UTF-8 JSON inside every `NPF1` file (`docs/SPEC.md` §4.2).
 */
data class NpfMetadata(
    val v: Int = 1,
    val endpointId: String,
    val userScope: String,
    val method: String,
    val normalizedUrl: String,
    val statusCode: Int,
    val headers: Map<String, List<String>>,
    val etag: String? = null,
    val lastModified: String? = null,
    val fetchedAtMs: Long,
    val expiresAtMs: Long,
    val source: String,
) {
    fun toJsonValue(): JsonValue.JsonObject {
        val normalizedHeaders = LinkedHashMap<String, JsonValue>()
        for ((k, values) in headers) {
            normalizedHeaders[k.lowercase()] = JsonValue.JsonArray(
                values.map { JsonValue.JsonString(it) },
            )
        }
        val map = LinkedHashMap<String, JsonValue>()
        map["v"] = JsonValue.JsonNumber(v.toDouble(), v.toLong())
        map["endpointId"] = JsonValue.JsonString(endpointId)
        map["userScope"] = JsonValue.JsonString(userScope)
        map["method"] = JsonValue.JsonString(method)
        map["normalizedUrl"] = JsonValue.JsonString(normalizedUrl)
        map["statusCode"] = JsonValue.JsonNumber(statusCode.toDouble(), statusCode.toLong())
        map["headers"] = JsonValue.JsonObject(normalizedHeaders)
        if (etag != null) map["etag"] = JsonValue.JsonString(etag)
        if (lastModified != null) map["lastModified"] = JsonValue.JsonString(lastModified)
        map["fetchedAtMs"] = JsonValue.JsonNumber(fetchedAtMs.toDouble(), fetchedAtMs)
        map["expiresAtMs"] = JsonValue.JsonNumber(expiresAtMs.toDouble(), expiresAtMs)
        map["source"] = JsonValue.JsonString(source)
        return JsonValue.JsonObject(map)
    }

    fun toJsonString(): String = JcsSerializer.canonicalize(toJsonValue())

    companion object {
        fun fromJsonObject(obj: JsonValue.JsonObject): NpfMetadata {
            val v = obj.intOrNull("v")
            if (v != 1) {
                throw NpfCorruptOrTamperedException("Unsupported or missing NPF metadata version: $v")
            }
            val endpointId = obj.stringOrNull("endpointId")
            val userScope = obj.stringOrNull("userScope")
            val method = obj.stringOrNull("method")
            val normalizedUrl = obj.stringOrNull("normalizedUrl")
            val statusCode = obj.intOrNull("statusCode")
            val rawHeaders = obj.objectOrNull("headers")
            val fetchedAtMs = obj.longOrNull("fetchedAtMs")
            val expiresAtMs = obj.longOrNull("expiresAtMs")
            val source = obj.stringOrNull("source")

            if (endpointId == null || userScope == null || method == null ||
                normalizedUrl == null || statusCode == null || rawHeaders == null ||
                fetchedAtMs == null || expiresAtMs == null || source == null
            ) {
                throw NpfCorruptOrTamperedException("NPF metadata JSON is missing required fields.")
            }

            val parsedHeaders = LinkedHashMap<String, List<String>>()
            for ((k, valNode) in rawHeaders.entries) {
                val arr = valNode as? JsonValue.JsonArray
                    ?: throw NpfCorruptOrTamperedException("NPF metadata headers must map strings to string lists.")
                val list = arr.items.map { item ->
                    (item as? JsonValue.JsonString)?.value
                        ?: throw NpfCorruptOrTamperedException("NPF metadata header values must be strings.")
                }
                parsedHeaders[k.lowercase()] = list
            }

            val etagNode = obj["etag"]
            val etag = when (etagNode) {
                null, JsonValue.JsonNull -> null
                is JsonValue.JsonString -> etagNode.value
                else -> throw NpfCorruptOrTamperedException("NPF metadata etag must be a string.")
            }
            val lmNode = obj["lastModified"]
            val lastModified = when (lmNode) {
                null, JsonValue.JsonNull -> null
                is JsonValue.JsonString -> lmNode.value
                else -> throw NpfCorruptOrTamperedException("NPF metadata lastModified must be a string.")
            }

            return NpfMetadata(
                v = v,
                endpointId = endpointId,
                userScope = userScope,
                method = method,
                normalizedUrl = normalizedUrl,
                statusCode = statusCode,
                headers = parsedHeaders,
                etag = etag,
                lastModified = lastModified,
                fetchedAtMs = fetchedAtMs,
                expiresAtMs = expiresAtMs,
                source = source,
            )
        }

        fun fromJsonString(json: String): NpfMetadata {
            val obj = try {
                JsonParser.parseObject(json)
            } catch (e: Exception) {
                throw NpfCorruptOrTamperedException("Failed to parse NPF1 metadata JSON.", e)
            }
            return fromJsonObject(obj)
        }
    }
}

/**
 * Decoded `NPF1` entry.
 */
data class NpfEntry(
    val cacheKey: String,
    val metadata: NpfMetadata,
    val bodyBytes: ByteArray,
    val isEncrypted: Boolean,
    val totalFileBytes: Int,
)

/**
 * Binary `NPF1` encoder/decoder with AES-256-GCM AEAD binding `bytes[0 ..< 12 + metadata_len]` as AAD.
 */
object NpfCodec {
    private val secureRandom = SecureRandom()

    fun encode(
        metadata: NpfMetadata,
        bodyBytes: ByteArray,
        dekBytes: ByteArray? = null,
        nonceOverrideForTesting: ByteArray? = null,
    ): ByteArray {
        val metadataBytes = metadata.toJsonString().toByteArray(Charsets.UTF_8)
        return encodeRawMetadata(
            metadataBytes = metadataBytes,
            bodyBytes = bodyBytes,
            dekBytes = dekBytes,
            nonceOverrideForTesting = nonceOverrideForTesting,
        )
    }

    fun encodeRawMetadata(
        metadataBytes: ByteArray,
        bodyBytes: ByteArray,
        dekBytes: ByteArray? = null,
        nonceOverrideForTesting: ByteArray? = null,
    ): ByteArray {
        if (metadataBytes.isEmpty() || metadataBytes.size > NpfFormat.MAX_METADATA_BYTES) {
            throw IllegalArgumentException(
                "NPF1 metadata length must be in 1..${NpfFormat.MAX_METADATA_BYTES}, got ${metadataBytes.size}.",
            )
        }
        val encrypt = dekBytes != null
        if (dekBytes != null && dekBytes.size != NpfFormat.DEK_BYTES) {
            throw IllegalArgumentException(
                "AES-256-GCM DEK must be exactly ${NpfFormat.DEK_BYTES} bytes, got ${dekBytes.size}.",
            )
        }

        val flags = if (encrypt) NpfFormat.FLAG_BODY_ENCRYPTED_AES_256_GCM else 0
        val headerAndMetaLen = NpfFormat.FIXED_HEADER_BYTES + metadataBytes.size
        val headerAndMeta = ByteArray(headerAndMetaLen)

        System.arraycopy(NpfFormat.MAGIC_BYTES, 0, headerAndMeta, 0, 4)
        val bb = ByteBuffer.wrap(headerAndMeta, 4, 8).order(ByteOrder.BIG_ENDIAN)
        bb.putShort(flags.toShort())
        bb.putShort(0)
        bb.putInt(metadataBytes.size)
        System.arraycopy(metadataBytes, 0, headerAndMeta, NpfFormat.FIXED_HEADER_BYTES, metadataBytes.size)

        if (!encrypt) {
            val out = ByteArray(headerAndMetaLen + bodyBytes.size)
            System.arraycopy(headerAndMeta, 0, out, 0, headerAndMetaLen)
            System.arraycopy(bodyBytes, 0, out, headerAndMetaLen, bodyBytes.size)
            return out
        }

        val nonce = if (nonceOverrideForTesting != null) {
            require(nonceOverrideForTesting.size == NpfFormat.GCM_NONCE_BYTES) {
                "AES-256-GCM nonce must be ${NpfFormat.GCM_NONCE_BYTES} bytes."
            }
            nonceOverrideForTesting
        } else {
            ByteArray(NpfFormat.GCM_NONCE_BYTES).also { secureRandom.nextBytes(it) }
        }

        val cipher = Cipher.getInstance("AES/GCM/NoPadding")
        cipher.init(
            Cipher.ENCRYPT_MODE,
            SecretKeySpec(dekBytes, "AES"),
            GCMParameterSpec(NpfFormat.GCM_TAG_BITS, nonce),
        )
        cipher.updateAAD(headerAndMeta)
        val cipherTextAndTag = cipher.doFinal(bodyBytes)

        val out = ByteArray(headerAndMetaLen + NpfFormat.GCM_NONCE_BYTES + cipherTextAndTag.size)
        var offset = 0
        System.arraycopy(headerAndMeta, 0, out, offset, headerAndMetaLen)
        offset += headerAndMetaLen
        System.arraycopy(nonce, 0, out, offset, NpfFormat.GCM_NONCE_BYTES)
        offset += NpfFormat.GCM_NONCE_BYTES
        System.arraycopy(cipherTextAndTag, 0, out, offset, cipherTextAndTag.size)
        return out
    }

    /**
     * Parses ONLY the 12-byte header and JSON metadata without decrypting the body.
     * Useful for TTL expiry checks, `If-None-Match`, and eviction sweeps.
     */
    fun decodeMetadataOnly(fileBytes: ByteArray): Pair<NpfMetadata, Boolean> {
        val header = parseAndValidateHeader(fileBytes)
        val metaJson = String(
            fileBytes,
            NpfFormat.FIXED_HEADER_BYTES,
            header.metadataLen,
            Charsets.UTF_8,
        )
        val metadata = NpfMetadata.fromJsonString(metaJson)
        return metadata to header.isEncrypted
    }

    fun decode(
        fileBytes: ByteArray,
        dekBytes: ByteArray? = null,
        cacheKey: String = "",
    ): NpfEntry {
        val header = parseAndValidateHeader(fileBytes)
        val payloadOffset = NpfFormat.FIXED_HEADER_BYTES + header.metadataLen
        val metaJson = String(
            fileBytes,
            NpfFormat.FIXED_HEADER_BYTES,
            header.metadataLen,
            Charsets.UTF_8,
        )
        val metadata = NpfMetadata.fromJsonString(metaJson)

        if (!header.isEncrypted) {
            val bodyBytes = fileBytes.copyOfRange(payloadOffset, fileBytes.size)
            return NpfEntry(
                cacheKey = cacheKey,
                metadata = metadata,
                bodyBytes = bodyBytes,
                isEncrypted = false,
                totalFileBytes = fileBytes.size,
            )
        }

        if (dekBytes == null) {
            throw NpfMissingDekException()
        }
        if (dekBytes.size != NpfFormat.DEK_BYTES) {
            throw NpfCorruptOrTamperedException("Invalid AES-256-GCM DEK length: ${dekBytes.size}.")
        }

        val payloadLen = fileBytes.size - payloadOffset
        val minEncryptedPayload = NpfFormat.GCM_NONCE_BYTES + NpfFormat.GCM_TAG_BYTES
        if (payloadLen < minEncryptedPayload) {
            throw NpfCorruptOrTamperedException(
                "Encrypted NPF1 payload too short ($payloadLen < $minEncryptedPayload).",
            )
        }

        val aad = fileBytes.copyOfRange(0, payloadOffset)
        val nonce = fileBytes.copyOfRange(payloadOffset, payloadOffset + NpfFormat.GCM_NONCE_BYTES)
        val cipherTextAndTag = fileBytes.copyOfRange(payloadOffset + NpfFormat.GCM_NONCE_BYTES, fileBytes.size)

        val plainBytes = try {
            val cipher = Cipher.getInstance("AES/GCM/NoPadding")
            cipher.init(
                Cipher.DECRYPT_MODE,
                SecretKeySpec(dekBytes, "AES"),
                GCMParameterSpec(NpfFormat.GCM_TAG_BITS, nonce),
            )
            cipher.updateAAD(aad)
            cipher.doFinal(cipherTextAndTag)
        } catch (e: AEADBadTagException) {
            throw NpfCorruptOrTamperedException(
                "AES-256-GCM authentication tag verification failed (tampered header or body).",
                e,
            )
        } catch (e: Exception) {
            throw NpfCorruptOrTamperedException("AES-256-GCM decryption failed.", e)
        }

        return NpfEntry(
            cacheKey = cacheKey,
            metadata = metadata,
            bodyBytes = plainBytes,
            isEncrypted = true,
            totalFileBytes = fileBytes.size,
        )
    }

    private data class ParsedHeader(
        val isEncrypted: Boolean,
        val metadataLen: Int,
    )

    private fun parseAndValidateHeader(fileBytes: ByteArray): ParsedHeader {
        if (fileBytes.size < NpfFormat.FIXED_HEADER_BYTES) {
            throw NpfCorruptOrTamperedException(
                "File shorter than ${NpfFormat.FIXED_HEADER_BYTES}-byte NPF1 header (${fileBytes.size} bytes).",
            )
        }
        for (i in 0 until 4) {
            if (fileBytes[i] != NpfFormat.MAGIC_BYTES[i]) {
                throw NpfCorruptOrTamperedException("Invalid NPF1 magic bytes.")
            }
        }
        val bb = ByteBuffer.wrap(fileBytes, 4, 8).order(ByteOrder.BIG_ENDIAN)
        val flags = bb.short.toInt() and 0xFFFF
        val reserved = bb.short.toInt() and 0xFFFF
        val metadataLen = bb.int

        if ((flags and NpfFormat.FLAG_RESERVED_MASK) != 0) {
            throw NpfCorruptOrTamperedException("Reserved NPF1 flag bits set: 0x${flags.toString(16)}.")
        }
        if (reserved != 0) {
            throw NpfCorruptOrTamperedException("Non-zero NPF1 reserved field: 0x${reserved.toString(16)}.")
        }
        if (metadataLen <= 0 || metadataLen > NpfFormat.MAX_METADATA_BYTES) {
            throw NpfCorruptOrTamperedException("Invalid NPF1 metadata_len: $metadataLen.")
        }
        if (NpfFormat.FIXED_HEADER_BYTES + metadataLen > fileBytes.size) {
            throw NpfCorruptOrTamperedException(
                "NPF1 metadata_len ($metadataLen) exceeds file size (${fileBytes.size}).",
            )
        }
        return ParsedHeader(
            isEncrypted = (flags and NpfFormat.FLAG_BODY_ENCRYPTED_AES_256_GCM) != 0,
            metadataLen = metadataLen,
        )
    }
}
