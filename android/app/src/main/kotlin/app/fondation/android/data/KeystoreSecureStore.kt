package app.fondation.android.data

import android.content.Context
import android.content.SharedPreferences
import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyProperties
import android.util.Base64
import java.security.InvalidKeyException
import java.security.KeyStore
import javax.crypto.AEADBadTagException
import javax.crypto.Cipher
import javax.crypto.KeyGenerator
import javax.crypto.SecretKey
import javax.crypto.spec.GCMParameterSpec
import uniffi.fondation_client_core.AccountBlock
import uniffi.fondation_client_core.SecureStore

/** The part of the secure store that holds the account: its trouble, and how to leave it behind. */
interface AccountVault {
    /** Why the saved sign-in cannot be read now. Reads the store again: call it off the main thread. */
    fun accountBlock(): AccountBlock?
    /** Drops the sign-in and the identity of this phone. */
    fun startOver()
}

/**
 * [SecureStore] backed by an Android Keystore AES-256-GCM key (alias [KEY_ALIAS]).
 * Each value is stored in the `fondation_secure` SharedPreferences as Base64(IV) + ":" + Base64(ciphertext).
 * The preference key is the caller's key, which is not secret. [get] returns null when the value is
 * absent or cannot be decrypted (for example after the Keystore key was lost). A value of the account
 * that cannot be read is never written over: [accountBlock] says why until [startOver].
 */
class KeystoreSecureStore(context: Context) : SecureStore, AccountVault {
    private val prefs: SharedPreferences =
        context.applicationContext.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)

    @Synchronized
    override fun get(key: String): String? {
        val stored = prefs.getString(key, null) ?: return null
        return try {
            val (iv, data) = stored.split(SEPARATOR).let { Base64.decode(it[0], Base64.NO_WRAP) to Base64.decode(it[1], Base64.NO_WRAP) }
            val cipher = Cipher.getInstance(TRANSFORMATION)
            cipher.init(Cipher.DECRYPT_MODE, secretKey(), GCMParameterSpec(TAG_BITS, iv))
            cipher.updateAAD(key.toByteArray(Charsets.UTF_8))
            String(cipher.doFinal(data), Charsets.UTF_8).also { unread.remove(key) }
        } catch (e: Exception) {
            if (key in ACCOUNT_KEYS) {
                // A value that does not open with the key it was closed with never will.
                val lost = e is AEADBadTagException || e is InvalidKeyException || e is IllegalArgumentException || e is IndexOutOfBoundsException
                unread[key] = if (lost) AccountBlock.UnreadableIdentity else AccountBlock.Other(e.javaClass.simpleName)
            }
            null
        }
    }

    private val unread = mutableMapOf<String, AccountBlock>()

    @Synchronized
    override fun accountBlock(): AccountBlock? {
        ACCOUNT_KEYS.forEach { get(it) }
        return unread.values.firstOrNull()
    }

    @Synchronized
    override fun startOver() {
        ACCOUNT_KEYS.forEach(::remove)
        unread.clear()
    }

    @Synchronized
    override fun set(key: String, value: String) {
        // The core takes an unreadable identity for a missing one and makes another: the old one stays.
        if (key in unread) return
        val cipher = Cipher.getInstance(TRANSFORMATION)
        cipher.init(Cipher.ENCRYPT_MODE, secretKey())
        cipher.updateAAD(key.toByteArray(Charsets.UTF_8))
        val data = cipher.doFinal(value.toByteArray(Charsets.UTF_8))
        val encoded = Base64.encodeToString(cipher.iv, Base64.NO_WRAP) + SEPARATOR +
            Base64.encodeToString(data, Base64.NO_WRAP)
        prefs.edit().putString(key, encoded).commit()
    }

    @Synchronized
    override fun remove(key: String) {
        prefs.edit().remove(key).commit()
    }

    private fun secretKey(): SecretKey {
        val ks = KeyStore.getInstance(ANDROID_KEYSTORE).apply { load(null) }
        (ks.getKey(KEY_ALIAS, null) as? SecretKey)?.let { return it }
        val generator = KeyGenerator.getInstance(KeyProperties.KEY_ALGORITHM_AES, ANDROID_KEYSTORE)
        generator.init(
            KeyGenParameterSpec.Builder(
                KEY_ALIAS,
                KeyProperties.PURPOSE_ENCRYPT or KeyProperties.PURPOSE_DECRYPT,
            )
                .setBlockModes(KeyProperties.BLOCK_MODE_GCM)
                .setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_NONE)
                .setKeySize(256)
                .build(),
        )
        return generator.generateKey()
    }

    private companion object {
        const val ANDROID_KEYSTORE = "AndroidKeyStore"
        const val KEY_ALIAS = "fondation.secure_store"
        const val PREFS_NAME = "fondation_secure"
        const val TRANSFORMATION = "AES/GCM/NoPadding"
        const val TAG_BITS = 128
        const val SEPARATOR = ":"
        /** Names of the core: session, identity and certificate of this phone. */
        val ACCOUNT_KEYS = setOf("account_session", "device_key", "device_cert")
    }
}
