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
    // The process-wide cache belongs to the default (Mac) store; other stores (v6 peer pairing) keep their own.
    private var cached: String?
        get() = if (prefsName == PREFS) installed else others[prefsName]
        set(v) { if (prefsName == PREFS) installed = v else if (v == null) others.remove(prefsName) else others[prefsName] = v }

    fun load(context: Context): String? {
        cached?.let { return it }
        val prefs = context.getSharedPreferences(prefsName, Context.MODE_PRIVATE)
        val wrapped = prefs.getString(KEY, null) ?: return null
        val plain = try { decrypt(wrapped) } catch (_: Exception) { null }
        // v8.3: one token, or several ("t1,t2"; see DeviceTrust) so pairing a second viewer doesn't log out the first.
        return plain?.takeIf { DeviceTrust.decode(it).isNotEmpty() }
    }

    fun save(context: Context, token: String) {
        if (DeviceTrust.decode(token).isEmpty()) return
        cached = token
        val wrapped = try { encrypt(token) } catch (_: Exception) { return }
        context.getSharedPreferences(prefsName, Context.MODE_PRIVATE)
            .edit().putString(KEY, wrapped).apply()
    }

    /**
     * The one list of paired viewers in use for this store. The screen and camera shares accept viewers
     * against the same list, so pairing or forgetting through one always counts for the other.
     */
    fun live(context: Context): DeviceTrust = synchronized(live) {
        val t = live.getOrPut(prefsName) { DeviceTrust() }
        if (t.stored == null) t.restore(load(context))
        t
    }

    /** Persists [live] as it is now; an empty list clears the store. */
    fun saveLive(context: Context) = synchronized(live) {
        val now = live[prefsName]?.stored
        if (now != null) save(context, now) else forget(context)
    }

    fun forget(context: Context): Unit = synchronized(live) {
        live[prefsName]?.forget()
        cached = null
        context.getSharedPreferences(prefsName, Context.MODE_PRIVATE)
            .edit().remove(KEY).apply()
    }

    companion object {
        const val PREFS = "dexcast_trust"
        const val KEY = "device_token"
        private const val ANDROID_KEY = "dexcast_trust_aes"
        @Volatile var installed: String? = null   // process-wide cache / test seam
        /** v6: the share server's pairing for Android receivers (Phone and tablet). */
        const val PEER_PREFS = "dexcast_trust_peer"
        private val live = HashMap<String, DeviceTrust>()
        private val others = java.util.concurrent.ConcurrentHashMap<String, String>()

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
