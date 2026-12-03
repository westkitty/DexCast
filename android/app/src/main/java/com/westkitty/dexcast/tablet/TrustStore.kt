package com.westkitty.dexcast.tablet

import android.content.Context
import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyProperties
import android.util.Base64
import java.security.KeyStore
import javax.crypto.Cipher
import javax.crypto.KeyGenerator
import javax.crypto.SecretKey
import javax.crypto.spec.GCMParameterSpec

/**
 * Persists the protocol 1.2 device token across app launches.
 * The token is encrypted with an AES-GCM key in the Android Keystore (when available)
 * and stored in private SharedPreferences. JVM unit tests use an in-memory override.
 */
class TrustStore(private val prefsName: String = PREFS) {
    fun load(context: Context): String? {
        installed?.let { return it }
        val prefs = context.getSharedPreferences(prefsName, Context.MODE_PRIVATE)
        val wrapped = prefs.getString(KEY, null) ?: return null
        val plain = try { decrypt(wrapped) } catch (_: Exception) { null }
        return plain?.takeIf { DeviceToken.isWellFormed(it) }
    }

    fun save(context: Context, token: String) {
        if (!DeviceToken.isWellFormed(token)) return
        installed = token
        val wrapped = try { encrypt(token) } catch (_: Exception) { return }
        context.getSharedPreferences(prefsName, Context.MODE_PRIVATE)
            .edit().putString(KEY, wrapped).apply()
    }

    fun forget(context: Context) {
        installed = null
        context.getSharedPreferences(prefsName, Context.MODE_PRIVATE)
            .edit().remove(KEY).apply()
    }

    companion object {
        const val PREFS = "dexcast_trust"
        const val KEY = "device_token"
        private const val ANDROID_KEY = "dexcast_trust_aes"
        @Volatile var installed: String? = null   // process-wide cache / test seam

        private fun secretKey(): SecretKey {
            val ks = KeyStore.getInstance("AndroidKeyStore").apply { load(null) }
            (ks.getKey(ANDROID_KEY, null) as? SecretKey)?.let { return it }
            val gen = KeyGenerator.getInstance(KeyProperties.KEY_ALGORITHM_AES, "AndroidKeyStore")
            gen.init(
                KeyGenParameterSpec.Builder(ANDROID_KEY, KeyProperties.PURPOSE_ENCRYPT or KeyProperties.PURPOSE_DECRYPT)
                    .setBlockModes(KeyProperties.BLOCK_MODE_GCM)
                    .setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_NONE)
                    .setKeySize(256)
                    .build()
            )
            return gen.generateKey()
        }

        private fun encrypt(plain: String): String {
            val c = Cipher.getInstance("AES/GCM/NoPadding")
            c.init(Cipher.ENCRYPT_MODE, secretKey())
            val iv = c.iv
            val out = c.doFinal(plain.toByteArray(Charsets.UTF_8))
            val packed = ByteArray(1 + iv.size + out.size)
            packed[0] = iv.size.toByte()
            System.arraycopy(iv, 0, packed, 1, iv.size)
            System.arraycopy(out, 0, packed, 1 + iv.size, out.size)
            return Base64.encodeToString(packed, Base64.NO_WRAP)
        }

        private fun decrypt(b64: String): String {
            val packed = Base64.decode(b64, Base64.NO_WRAP)
            val ivLen = packed[0].toInt() and 0xFF
            val c = Cipher.getInstance("AES/GCM/NoPadding")
            c.init(Cipher.DECRYPT_MODE, secretKey(), GCMParameterSpec(128, packed, 1, ivLen))
            return String(c.doFinal(packed, 1 + ivLen, packed.size - 1 - ivLen), Charsets.UTF_8)
        }
    }
}
