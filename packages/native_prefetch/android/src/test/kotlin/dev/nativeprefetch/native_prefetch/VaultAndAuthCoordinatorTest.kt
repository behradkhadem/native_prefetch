package dev.nativeprefetch.native_prefetch

import com.google.crypto.tink.Aead
import com.google.crypto.tink.KeyTemplates
import com.google.crypto.tink.KeysetHandle
import com.google.crypto.tink.aead.AeadConfig
import kotlinx.coroutines.async
import kotlinx.coroutines.awaitAll
import kotlinx.coroutines.delay
import kotlinx.coroutines.runBlocking
import java.io.File
import java.nio.file.Files
import java.util.concurrent.atomic.AtomicInteger
import javax.crypto.AEADBadTagException
import kotlin.test.Test
import kotlin.test.assertContentEquals
import kotlin.test.assertEquals
import kotlin.test.assertNotNull
import kotlin.test.assertTrue

internal class VaultAndAuthCoordinatorTest {
    private class InMemoryTinkAeadProvider : VaultAeadProvider {
        var resetCount = 0
        var failNextDecryptWithBadTag = false

        init {
            AeadConfig.register()
        }

        private var delegate: Aead = KeysetHandle.generateNew(KeyTemplates.get("AES256_GCM"))
            .getPrimitive(Aead::class.java)

        override fun getAead(): Aead = object : Aead {
            override fun encrypt(plaintext: ByteArray, associatedData: ByteArray?): ByteArray =
                delegate.encrypt(plaintext, associatedData)

            override fun decrypt(ciphertext: ByteArray, associatedData: ByteArray?): ByteArray {
                if (failNextDecryptWithBadTag) {
                    failNextDecryptWithBadTag = false
                    throw AEADBadTagException("Simulated OEM Keystore corruption")
                }
                return delegate.decrypt(ciphertext, associatedData)
            }
        }

        override fun resetKeyset() {
            resetCount++
            delegate = KeysetHandle.generateNew(KeyTemplates.get("AES256_GCM"))
                .getPrimitive(Aead::class.java)
        }
    }

    @Test
    fun vaultPersistsDekAndRecoversFromOemKeystoreCorruption() {
        val tmpDir = Files.createTempDirectory("vault_test").toFile()
        try {
            val store = NpfDiskStore(File(tmpDir, "config"), File(tmpDir, "cache"))
            val aeadProvider = InMemoryTinkAeadProvider()
            val vault = NativePrefetchVault(store, aeadProvider)

            val dek1 = vault.getOrCreateDek()
            assertEquals(32, dek1.size)
            assertContentEquals(dek1, vault.getOrCreateDek())

            // Simulate OEM Android Keystore corruption (AEADBadTagException).
            aeadProvider.failNextDecryptWithBadTag = true
            val snapAfterCorruption = vault.getAuthSnapshot()
            assertEquals(0L, snapAfterCorruption.tokenGeneration)
            assertEquals(1, aeadProvider.resetCount)

            val logs = store.readRecentLogs(10)
            assertTrue(logs.any { it.errorCode == "err_keystore_reset" }, "Expected err_keystore_reset log")

            // Vault must remain usable after reset without crashing.
            val dek2 = vault.getOrCreateDek()
            assertEquals(32, dek2.size)
            assertNotNull(vault.getDekOrNull())
        } finally {
            tmpDir.deleteRecursively()
        }
    }

    @Test
    fun authRefreshCoordinatorIsSingleFlightWithDoubleCheckedLocking() = runBlocking {
        val tmpDir = Files.createTempDirectory("auth_coord_test").toFile()
        try {
            val store = NpfDiskStore(File(tmpDir, "config"), File(tmpDir, "cache"))
            val vault = NativePrefetchVault(store, InMemoryTinkAeadProvider())

            val initial = vault.setManagedAuth(
                ManagedAuthState(
                    accessToken = "old_access",
                    refreshUrl = "https://auth.example.com/token",
                    refreshMethod = "POST",
                    refreshBodyTemplateJson = """{"refresh_token":"{{refresh_token}}"}""",
                    refreshToken = "old_refresh",
                    accessTokenJsonPath = "data.access_token",
                    refreshTokenJsonPath = "data.refresh_token",
                ),
            )
            assertEquals(1L, initial.tokenGeneration)

            val networkCalls = AtomicInteger(0)
            val coordinator = AuthRefreshCoordinator(
                vault = vault,
                diskStore = store,
                transport = { _, _, _, bodyBytes ->
                    networkCalls.incrementAndGet()
                    assertTrue(
                        String(bodyBytes!!, Charsets.UTF_8).contains("old_refresh"),
                        "Refresh request should contain substituted refresh_token",
                    )
                    delay(50)
                    200 to """{"data":{"access_token":"new_access_2","refresh_token":"new_refresh_2"}}"""
                        .toByteArray(Charsets.UTF_8)
                },
            )

            // 12 concurrent callers all saw generation 1 fail with 401.
            val results = (1..12).map {
                async { coordinator.refreshAccessToken(expectedGeneration = 1L) }
            }.awaitAll()

            assertEquals(1, networkCalls.get(), "Exactly ONE refresh HTTP call must execute")
            for (snap in results) {
                assertEquals("new_access_2", snap.accessToken)
                assertEquals(2L, snap.tokenGeneration)
            }
            assertEquals("new_refresh_2", vault.getManagedAuth()?.refreshToken)
        } finally {
            tmpDir.deleteRecursively()
        }
    }
}
