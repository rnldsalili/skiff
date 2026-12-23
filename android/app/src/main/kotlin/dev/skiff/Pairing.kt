package dev.skiff

import android.content.Context
import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyProperties
import java.security.KeyStore
import java.util.Base64
import javax.crypto.Cipher
import javax.crypto.KeyGenerator
import javax.crypto.Mac
import javax.crypto.SecretKey
import javax.crypto.spec.GCMParameterSpec
import javax.crypto.spec.SecretKeySpec

/** The one secret that the Mac and phone share, plus where they meet. */
class Pairing(val url: String, private val secret: ByteArray) {
    private fun derive(purpose: String): ByteArray =
        Mac.getInstance("HmacSHA256").run { init(SecretKeySpec(secret, "HmacSHA256")); doFinal(purpose.toByteArray()) }

    /** Lets us into the meeting point. Cloudflare sees this one, and cannot work back to the secret. */
    val room = derive("room").joinToString("") { "%02x".format(it) }
    private val key = SecretKeySpec(derive("signal"), "AES")

    /** Sealed messages carry the encryption fingerprints, so nobody in between can swap in their own. */
    fun seal(message: String, from: String): String {
        val cipher = Cipher.getInstance(AES).apply { init(Cipher.ENCRYPT_MODE, key); updateAAD(from.toByteArray()) }
        return Base64.getEncoder().encodeToString(cipher.iv + cipher.doFinal(message.toByteArray()))
    }

    fun open(text: String, from: String): String? = runCatching {
        val data = Base64.getDecoder().decode(text)
        val cipher = Cipher.getInstance(AES).apply { init(Cipher.DECRYPT_MODE, key, GCMParameterSpec(128, data, 0, 12)); updateAAD(from.toByteArray()) }
        String(cipher.doFinal(data, 12, data.size - 12))
    }.getOrNull()

    fun code() = "skiff1|$url|${Base64.getEncoder().encodeToString(secret)}"

    companion object {
        const val AES = "AES/GCM/NoPadding"

        /** Reads what the Mac's QR code holds, or returns null if it is some other code. */
        fun parse(code: String): Pairing? = runCatching {
            val (version, url, secret) = code.trim().split("|")
            val bytes = Base64.getDecoder().decode(secret)
            Pairing(url, bytes).takeIf { version == "skiff1" && bytes.size == 32 && Regex("wss?://\\S+").matches(url) }
        }.getOrNull()
    }
}

/** Keeps the pairing encrypted with a hardware key that only works for five minutes after your fingerprint or PIN. */
class Vault(context: Context) {
    private val saved = context.getSharedPreferences("pairing", Context.MODE_PRIVATE)
    private val store = KeyStore.getInstance("AndroidKeyStore").apply { load(null) }
    val isPaired get() = saved.contains("sealed")

    /** Throws if the phone has no screen lock, or has not been unlocked with it in the last five minutes. */
    fun save(pairing: Pairing) {
        val cipher = Cipher.getInstance(Pairing.AES).apply { init(Cipher.ENCRYPT_MODE, key() ?: newKey()) }
        val sealed = cipher.iv + cipher.doFinal(pairing.code().toByteArray())
        saved.edit().putString("sealed", Base64.getEncoder().encodeToString(sealed)).apply()
    }

    fun load(): Pairing? {
        val sealed = Base64.getDecoder().decode(saved.getString("sealed", null) ?: return null)
        val cipher = Cipher.getInstance(Pairing.AES).apply { init(Cipher.DECRYPT_MODE, key() ?: return null, GCMParameterSpec(128, sealed, 0, 12)) }
        return Pairing.parse(String(cipher.doFinal(sealed, 12, sealed.size - 12)))
    }

    fun forget() {
        saved.edit().clear().apply()
        store.deleteEntry(NAME)
    }

    private fun key() = store.getKey(NAME, null) as SecretKey?

    private fun newKey(): SecretKey = KeyGenerator.getInstance(KeyProperties.KEY_ALGORITHM_AES, "AndroidKeyStore").run {
        init(
            KeyGenParameterSpec.Builder(NAME, KeyProperties.PURPOSE_ENCRYPT or KeyProperties.PURPOSE_DECRYPT)
                .setBlockModes(KeyProperties.BLOCK_MODE_GCM)
                .setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_NONE)
                .setKeySize(256)
                .setUserAuthenticationRequired(true)
                .setUserAuthenticationParameters(300, KeyProperties.AUTH_BIOMETRIC_STRONG or KeyProperties.AUTH_DEVICE_CREDENTIAL)
                .build(),
        )
        generateKey()
    }

    private companion object { const val NAME = "pairing" }
}
