package dev.nativeprefetch.native_prefetch

import android.content.Context
import android.security.keystore.KeyPermanentlyInvalidatedException
import com.google.crypto.tink.Aead
import com.google.crypto.tink.KeyTemplates
import com.google.crypto.tink.aead.AeadConfig
import com.google.crypto.tink.integration.android.AndroidKeysetManager
import java.security.GeneralSecurityException
import java.security.SecureRandom
import java.util.Base64
import javax.crypto.AEADBadTagException

/**
 * Snapshot of Mode 2 managed OAuth2 credentials and monotonic generation counter.
 */
data class AuthSnapshot(
    val accessToken: String?,
    val tokenGeneration: Long,
)

/**
 * Mode 2 managed OAuth2 configuration stored inside the encrypted Tink vault.
 */
data class ManagedAuthState(
    val accessToken: String,
    val refreshUrl: String? = null,
    val refreshMethod: String = "POST",
    val refreshBodyTemplateJson: String? = null,
    val refreshToken: String? = null,
    val accessTokenJsonPath: String = "access_token",
    val refreshTokenJsonPath: String? = "refresh_token",
)

/**
 * Complete secret payload encrypted inside `<config_root>/vault.bin`.
 */
data class VaultPayload(
    val dekBase64: String? = null,
    val staticAuthHeaders: Map<String, String> = emptyMap(),
    val managedAuth: ManagedAuthState? = null,
    val tokenGeneration: Long = 0L,
) {
    fun toJsonBytes(): ByteArray {
        val map = LinkedHashMap<String, JsonValue>()
        if (dekBase64 != null) {
            map["dekBase64"] = JsonValue.JsonString(dekBase64)
        }
        val headersObj = LinkedHashMap<String, JsonValue>()
        for ((k, v) in staticAuthHeaders) {
            headersObj[k] = JsonValue.JsonString(v)
        }
        map["staticAuthHeaders"] = JsonValue.JsonObject(headersObj)
        if (managedAuth != null) {
            val ma = LinkedHashMap<String, JsonValue>()
            ma["accessToken"] = JsonValue.JsonString(managedAuth.accessToken)
            managedAuth.refreshUrl?.let { ma["refreshUrl"] = JsonValue.JsonString(it) }
            ma["refreshMethod"] = JsonValue.JsonString(managedAuth.refreshMethod)
            managedAuth.refreshBodyTemplateJson?.let { ma["refreshBodyTemplateJson"] = JsonValue.JsonString(it) }
            managedAuth.refreshToken?.let { ma["refreshToken"] = JsonValue.JsonString(it) }
            ma["accessTokenJsonPath"] = JsonValue.JsonString(managedAuth.accessTokenJsonPath)
            managedAuth.refreshTokenJsonPath?.let { ma["refreshTokenJsonPath"] = JsonValue.JsonString(it) }
            map["managedAuth"] = JsonValue.JsonObject(ma)
        }
        map["tokenGeneration"] = JsonValue.JsonNumber(tokenGeneration.toDouble(), tokenGeneration)
        return JcsSerializer.canonicalizeToBytes(JsonValue.JsonObject(map))
    }

    companion object {
        fun fromJsonBytes(bytes: ByteArray): VaultPayload {
            val obj = JsonParser.parseObject(String(bytes, Charsets.UTF_8))
            val dekBase64 = obj.stringOrNull("dekBase64")
            val staticHeaders = LinkedHashMap<String, String>()
            obj.objectOrNull("staticAuthHeaders")?.entries?.forEach { (k, v) ->
                if (v is JsonValue.JsonString) staticHeaders[k] = v.value
            }
            val maObj = obj.objectOrNull("managedAuth")
            val managedAuth = if (maObj != null) {
                val access = maObj.stringOrNull("accessToken")
                if (access != null) {
                    ManagedAuthState(
                        accessToken = access,
                        refreshUrl = maObj.stringOrNull("refreshUrl"),
                        refreshMethod = maObj.stringOrNull("refreshMethod") ?: "POST",
                        refreshBodyTemplateJson = maObj.stringOrNull("refreshBodyTemplateJson"),
                        refreshToken = maObj.stringOrNull("refreshToken"),
                        accessTokenJsonPath = maObj.stringOrNull("accessTokenJsonPath") ?: "access_token",
                        refreshTokenJsonPath = maObj.stringOrNull("refreshTokenJsonPath"),
                    )
                } else {
                    null
                }
            } else {
                null
            }
            val gen = obj.longOrNull("tokenGeneration") ?: 0L
            return VaultPayload(
                dekBase64 = dekBase64,
                staticAuthHeaders = staticHeaders,
                managedAuth = managedAuth,
                tokenGeneration = gen,
            )
        }
    }
}

/**
 * Abstraction over Tink [Aead] creation and keyset reset so production uses
 * `AndroidKeysetManager` + Android Keystore while JVM unit tests can inject
 * deterministic or fault-injecting AEADs.
 */
interface VaultAeadProvider {
    fun getAead(): Aead
    fun resetKeyset()
}

/**
 * Production Android Tink AEAD provider backed by Android Keystore (`docs/SPEC.md` §9.3).
 * Never uses deprecated `EncryptedSharedPreferences`.
 */
class AndroidTinkAeadProvider(private val context: Context) : VaultAeadProvider {
    @Volatile
    private var cachedAead: Aead? = null

    override fun getAead(): Aead {
        cachedAead?.let { return it }
        synchronized(this) {
            cachedAead?.let { return it }
            AeadConfig.register()
            val keysetHandle = AndroidKeysetManager.Builder()
                .withSharedPref(context.applicationContext, KEYSET_NAME, PREF_FILE_NAME)
                .withKeyTemplate(KeyTemplates.get("AES256_GCM"))
                .withMasterKeyUri(MASTER_KEY_URI)
                .build()
                .keysetHandle
            val aead = keysetHandle.getPrimitive(Aead::class.java)
            cachedAead = aead
            return aead
        }
    }

    override fun resetKeyset() {
        synchronized(this) {
            cachedAead = null
            context.applicationContext
                .getSharedPreferences(PREF_FILE_NAME, Context.MODE_PRIVATE)
                .edit()
                .clear()
                .commit()
            try {
                val keyStore = java.security.KeyStore.getInstance("AndroidKeyStore")
                keyStore.load(null)
                if (keyStore.containsAlias(MASTER_KEY_ALIAS)) {
                    keyStore.deleteEntry(MASTER_KEY_ALIAS)
                }
            } catch (_: Exception) {
                // Best-effort cleanup of corrupted Keystore entry.
            }
        }
    }

    companion object {
        private const val KEYSET_NAME = "native_prefetch_tink_keyset"
        private const val PREF_FILE_NAME = "native_prefetch_tink_prefs"
        private const val MASTER_KEY_ALIAS = "native_prefetch_master_key"
        private const val MASTER_KEY_URI = "android-keystore://$MASTER_KEY_ALIAS"
    }
}

/**
 * Encrypted credential & DEK vault stored at `<config_root>/vault.bin`.
 *
 * Implements OEM Keystore corruption recovery (`docs/SPEC.md` §9.3):
 * catches [KeyPermanentlyInvalidatedException], [AEADBadTagException], and
 * [GeneralSecurityException], atomically wipes the corrupted keyset + `vault.bin`,
 * logs `err_keystore_reset`, and re-initializes cleanly without crashing.
 */
class NativePrefetchVault(
    private val diskStore: NpfDiskStore,
    private val aeadProvider: VaultAeadProvider,
    private val clockMs: () -> Long = { System.currentTimeMillis() },
) {
    private val lock = Any()
    private val secureRandom = SecureRandom()

    fun getOrCreateDek(): ByteArray = synchronized(lock) {
        val current = readPayloadLocked()
        val existingB64 = current.dekBase64
        if (existingB64 != null) {
            try {
                val decoded = Base64.getDecoder().decode(existingB64)
                if (decoded.size == NpfFormat.DEK_BYTES) {
                    return decoded
                }
            } catch (_: Exception) {
                // Regenerate below if corrupted.
            }
        }
        val newDek = ByteArray(NpfFormat.DEK_BYTES).also { secureRandom.nextBytes(it) }
        val encoded = Base64.getEncoder().encodeToString(newDek)
        writePayloadLocked(current.copy(dekBase64 = encoded))
        return newDek
    }

    fun getDekOrNull(): ByteArray? = synchronized(lock) {
        val b64 = readPayloadLocked().dekBase64 ?: return null
        return try {
            val bytes = Base64.getDecoder().decode(b64)
            if (bytes.size == NpfFormat.DEK_BYTES) bytes else null
        } catch (_: Exception) {
            null
        }
    }

    fun setStaticAuthHeaders(headers: Map<String, String>) = synchronized(lock) {
        val current = readPayloadLocked()
        writePayloadLocked(current.copy(staticAuthHeaders = LinkedHashMap(headers)))
    }

    fun getStaticAuthHeaders(): Map<String, String> = synchronized(lock) {
        readPayloadLocked().staticAuthHeaders
    }

    fun setManagedAuth(state: ManagedAuthState): AuthSnapshot = synchronized(lock) {
        val current = readPayloadLocked()
        val nextGen = current.tokenGeneration + 1L
        writePayloadLocked(
            current.copy(
                managedAuth = state,
                tokenGeneration = nextGen,
            ),
        )
        AuthSnapshot(accessToken = state.accessToken, tokenGeneration = nextGen)
    }

    fun getManagedAuth(): ManagedAuthState? = synchronized(lock) {
        readPayloadLocked().managedAuth
    }

    fun getAuthSnapshot(): AuthSnapshot = synchronized(lock) {
        val current = readPayloadLocked()
        AuthSnapshot(
            accessToken = current.managedAuth?.accessToken,
            tokenGeneration = current.tokenGeneration,
        )
    }

    fun updateRotatedTokens(newAccessToken: String, newRefreshToken: String?): AuthSnapshot =
        synchronized(lock) {
            val current = readPayloadLocked()
            val prev = current.managedAuth
            val updated = if (prev != null) {
                prev.copy(
                    accessToken = newAccessToken,
                    refreshToken = newRefreshToken ?: prev.refreshToken,
                )
            } else {
                ManagedAuthState(
                    accessToken = newAccessToken,
                    refreshToken = newRefreshToken,
                )
            }
            val nextGen = current.tokenGeneration + 1L
            writePayloadLocked(
                current.copy(
                    managedAuth = updated,
                    tokenGeneration = nextGen,
                ),
            )
            AuthSnapshot(accessToken = newAccessToken, tokenGeneration = nextGen)
        }

    fun clearAll() = synchronized(lock) {
        diskStore.vaultFile.delete()
        try {
            aeadProvider.resetKeyset()
        } catch (_: Exception) {
            // Best-effort reset.
        }
    }

    private fun readPayloadLocked(): VaultPayload {
        val file = diskStore.vaultFile
        if (!file.exists()) return VaultPayload()
        return try {
            val cipherBytes = file.readBytes()
            val plainBytes = aeadProvider.getAead().decrypt(cipherBytes, VAULT_AAD)
            VaultPayload.fromJsonBytes(plainBytes)
        } catch (e: Exception) {
            if (isKeystoreCorruption(e)) {
                recoverFromKeystoreCorruption()
                VaultPayload()
            } else {
                // Corrupt vault payload JSON: wipe and reset safely.
                recoverFromKeystoreCorruption()
                VaultPayload()
            }
        }
    }

    private fun writePayloadLocked(payload: VaultPayload) {
        diskStore.ensureDirectories()
        val plainBytes = payload.toJsonBytes()
        try {
            val cipherBytes = aeadProvider.getAead().encrypt(plainBytes, VAULT_AAD)
            diskStore.atomicWriteBytes(diskStore.vaultFile, cipherBytes)
        } catch (e: Exception) {
            if (isKeystoreCorruption(e)) {
                recoverFromKeystoreCorruption()
                val retryCipher = aeadProvider.getAead().encrypt(plainBytes, VAULT_AAD)
                diskStore.atomicWriteBytes(diskStore.vaultFile, retryCipher)
            } else {
                throw e
            }
        }
    }

    private fun isKeystoreCorruption(t: Throwable): Boolean {
        var cur: Throwable? = t
        while (cur != null) {
            if (cur is AEADBadTagException ||
                cur is GeneralSecurityException ||
                cur is KeyPermanentlyInvalidatedException
            ) {
                return true
            }
            cur = cur.cause
        }
        return false
    }

    private fun recoverFromKeystoreCorruption() {
        diskStore.vaultFile.delete()
        try {
            aeadProvider.resetKeyset()
        } catch (_: Exception) {
            // Ignore secondary failure during cleanup.
        }
        diskStore.appendLog(
            DiagnosticLogRecord(
                timestampMs = clockMs(),
                endpointId = "_vault",
                urlTemplateRedacted = "",
                statusCode = null,
                latencyMs = 0L,
                bodyBytes = 0L,
                source = "android_vault",
                outcome = "err_keystore_reset",
                errorCode = "err_keystore_reset",
            ),
        )
    }

    companion object {
        private val VAULT_AAD: ByteArray = "native_prefetch_vault_v1".toByteArray(Charsets.UTF_8)
    }
}
