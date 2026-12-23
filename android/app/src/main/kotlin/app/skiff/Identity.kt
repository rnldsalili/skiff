package app.skiff

import android.content.Context
import android.os.Build
import android.provider.Settings
import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyProperties
import org.json.JSONArray
import org.json.JSONObject
import java.math.BigInteger
import java.security.KeyFactory
import java.security.KeyPairGenerator
import java.security.KeyStore
import java.security.MessageDigest
import java.security.PrivateKey
import java.security.PublicKey
import java.security.SecureRandom
import java.security.Signature
import java.security.interfaces.ECPublicKey
import java.security.spec.ECGenParameterSpec
import java.security.spec.PKCS8EncodedKeySpec
import java.security.spec.X509EncodedKeySpec
import java.util.Base64
import javax.crypto.Cipher
import javax.crypto.KeyGenerator
import javax.crypto.Mac
import javax.crypto.SecretKey
import javax.crypto.spec.GCMParameterSpec
import javax.crypto.spec.SecretKeySpec

/** Every device signs with its own P-256 key. Its id is the start of that key's hash, so nobody can swap the key behind an id. */
object Crypto {
    private const val SIGNATURE = "SHA256withECDSA"
    // What X.509 puts before the 65 bytes of a P-256 key.
    private val HEADER = "3059301306072a8648ce3d020106082a8648ce3d030107034200".chunked(2).map { it.toInt(16).toByte() }.toByteArray()

    fun newKeys() = KeyPairGenerator.getInstance("EC").run { initialize(ECGenParameterSpec("secp256r1")); generateKeyPair()!! }

    fun privateKey(pkcs8: ByteArray): PrivateKey = KeyFactory.getInstance("EC").generatePrivate(PKCS8EncodedKeySpec(pkcs8))

    fun key(public: PublicKey): String {
        val point = (public as ECPublicKey).w
        fun part(value: BigInteger) = value.toByteArray().let { bytes -> ByteArray(32) { bytes.getOrElse(bytes.size - 32 + it) { 0 } } }
        return Base64.getEncoder().encodeToString(byteArrayOf(4) + part(point.affineX) + part(point.affineY))
    }

    /** Null if [key] isn't one. */
    fun id(key: String): String? = runCatching { Base64.getDecoder().decode(key) }.getOrNull()?.takeIf { it.size == 65 }?.let { hash(it).take(32) }

    fun sign(key: PrivateKey, text: String): String =
        Base64.getEncoder().encodeToString(Signature.getInstance(SIGNATURE).run { initSign(key); update(text.toByteArray()); sign() })

    fun isSigned(key: String, text: String, sig: String) = runCatching {
        val public = KeyFactory.getInstance("EC").generatePublic(X509EncodedKeySpec(HEADER + Base64.getDecoder().decode(key)))
        Signature.getInstance(SIGNATURE).run { initVerify(public); update(text.toByteArray()); verify(Base64.getDecoder().decode(sig)) }
    }.getOrDefault(false)

    fun hash(bytes: ByteArray) = hex(MessageDigest.getInstance("SHA-256").digest(bytes))
    fun hash(text: String) = hash(text.toByteArray())
    fun mac(secret: String, text: String) = hex(Mac.getInstance("HmacSHA256").run { init(SecretKeySpec(secret.toByteArray(), "HmacSHA256")); doFinal(text.toByteArray()) })

    fun random(size: Int) = ByteArray(size).also(SecureRandom()::nextBytes)
    fun hex(bytes: ByteArray) = bytes.joinToString("") { "%02x".format(it) }

    /** What people compare before two devices trust each other. Shorter ones can be faked by trying many keys. */
    fun check(id: String) = id.take(20).uppercase().chunked(4).joinToString(" ")
}

/** What a pairing code says: where to meet, which group, who invites, and the secret that proves the invitation. */
class Code(val url: String, val group: String, val inviter: String, private val secret: String) {
    val invite get() = Crypto.hash("skiff2|invite|$secret")
    fun proof(id: String) = Crypto.mac(secret, "skiff2|join|$group|$id")
    override fun toString() = "skiff2|$url|$group|$inviter|$secret"

    companion object {
        private val ID = Regex("[0-9a-f]{32}")

        fun new(url: String, group: String, inviter: String) = Code(url, group, inviter, Crypto.hex(Crypto.random(16)))

        fun isId(text: String) = ID.matches(text)

        /** Reads what another device shows, or returns null if it is some other code. */
        fun parse(text: String): Code? {
            val parts = text.trim().split("|")
            if (parts.size != 5 || parts[0] != "skiff2" || !Regex("wss?://[^\\s/]+").matches(parts[1]) || !parts.drop(2).all(::isId)) return null
            return Code(parts[1], parts[2], parts[3], parts[4])
        }

        fun isOld(text: String) = text.trim().startsWith("skiff1|")
    }
}

/** A device of the group, as the Worker lists it. */
data class Device(
    val id: String, val key: String, val name: String, val kind: String,
    val online: Boolean = false, val host: Boolean = false, val busy: String = "", val seen: Long = 0,
) {
    val isMac get() = kind == "mac"
    val isReady get() = online && host

    constructor(json: JSONObject) : this(
        json.getString("id"), json.getString("key"), json.getString("name"), json.getString("kind"),
        json.optBoolean("online"), json.optBoolean("host"), json.optString("busy"), json.optLong("seen"),
    )
}

/** One device vouching for another. */
data class Add(val id: String, val by: String, val sig: String)

/** Whom this device trusts. It decides that itself, so even a Worker that lies can't add a device. */
class Trust(trusted: Map<String, String> = emptyMap(), dropped: Set<String> = emptySet(), isUnchecked: Boolean = false, approver: String = "") {
    /** Id to key. A key is empty until the Worker first lists that device. */
    var trusted = trusted; private set
    var dropped = dropped; private set
    /** Signing in names nobody to trust, so this device trusts nobody until the user has compared the [approver]'s code. */
    var isUnchecked = isUnchecked; private set
    /** Who let this device in, as the Worker first told it. */
    var approver = approver; private set

    fun update(group: String, self: String, selfKey: String, devices: List<Device>, adds: List<Add>, by: String = "") {
        val listed = devices.filter { it.id != self && Crypto.id(it.key) == it.id }.associate { it.id to it.key }
        if (isUnchecked) {
            if (approver.isEmpty() && by in listed) approver = by
            return
        }
        trusted = trusted.mapValues { (id, key) -> key.ifEmpty { listed[id].orEmpty() } }
        do {
            val new = adds.filter { add ->
                val key = if (add.by == self) selfKey else trusted[add.by].orEmpty()
                add.id in listed && add.id !in trusted && add.id !in dropped && Crypto.isSigned(key, "skiff2|add|$group|${add.id}", add.sig)
            }
            trusted = trusted + new.associate { it.id to listed.getValue(it.id) }
        } while (new.isNotEmpty())
        dropped = dropped + (trusted.keys - listed.keys)
        trusted = trusted.filterKeys { it in listed }
    }

    /** Whether there is nobody left to compare codes with. */
    fun lacksApprover(devices: List<Device>) = isUnchecked && devices.none { it.id == approver }

    /** The user saw the same code on the approver. */
    fun confirm() {
        if (!isUnchecked || approver.isEmpty()) return
        isUnchecked = false
        trusted = mapOf(approver to "")
    }

    fun drop(id: String) {
        trusted = trusted - id
        dropped = dropped + id
    }
}

/** This device's place in the group. Without the private key, which only the [Vault] has, it can look but not control. */
class Membership(context: Context) {
    private val saved = context.getSharedPreferences("device", Context.MODE_PRIVATE)
    private val ownName = clean(Settings.Global.getString(context.contentResolver, Settings.Global.DEVICE_NAME) ?: Build.MODEL).ifEmpty { "Android" }
    private fun text(name: String) = saved.getString(name, "")!!

    val url get() = text("url")
    val group get() = text("group")
    val id get() = text("id")
    val key get() = text("key")
    val token get() = text("token")
    val web get() = web(url)
    val isMember get() = group.isNotEmpty()

    /** When signing in on the web page began, or 0. */
    val signInAt get() = saved.getLong("signInAt", 0)

    /** False until the first list of devices arrived. */
    val wasLetIn get() = trust.run { if (isUnchecked) approver.isNotEmpty() else trusted.values.none(String::isEmpty) }

    var name: String
        get() = text("name").ifEmpty { ownName }
        set(value) = saved.edit().putString("name", value).apply()

    var trust: Trust
        get() {
            val trusted = JSONObject(text("trusted").ifEmpty { "{}" })
            val dropped = JSONArray(text("dropped").ifEmpty { "[]" })
            return Trust(trusted.keys().asSequence().associateWith(trusted::getString), dropped.strings().toSet(), saved.getBoolean("unchecked", false), text("approver"))
        }
        set(value) = saved.edit().putString("trusted", JSONObject(value.trusted).toString()).putString("dropped", JSONArray(value.dropped).toString())
            .putBoolean("unchecked", value.isUnchecked).putString("approver", value.approver).apply()

    fun join(code: Code, id: String, key: String, token: String) =
        saved.edit().identity(code.url, id, key, token).putString("group", code.group).putString("trusted", JSONObject().put(code.inviter, "").toString()).apply()

    fun startSignIn(url: String, id: String, key: String, token: String) =
        saved.edit().identity(url, id, key, token).putLong("signInAt", System.currentTimeMillis()).putBoolean("unchecked", true).apply()

    private fun android.content.SharedPreferences.Editor.identity(url: String, id: String, key: String, token: String) =
        clear().putString("name", name).putString("url", url).putString("id", id).putString("key", key).putString("token", token)

    fun finishSignIn(group: String) = saved.edit().putString("group", group).remove("signInAt").apply()
    fun forget() = saved.edit().clear().putString("name", name).apply()

    companion object {
        fun web(url: String) = url.replaceFirst("ws", "http")
        fun clean(name: String) = name.trim().take(40).trim()

        /** How a device introduces itself. The Worker only ever gets the token's hash. */
        fun card(id: String, key: String, name: String, token: String): JSONObject =
            JSONObject().put("id", id).put("key", key).put("name", name).put("kind", "android").put("token", Crypto.hash(token))
    }
}

/** Keeps the private key encrypted with a hardware key that only works for five minutes after your fingerprint or PIN. */
class Vault(context: Context) {
    private val saved = context.getSharedPreferences("vault", Context.MODE_PRIVATE)
    private val store = KeyStore.getInstance("AndroidKeyStore").apply { load(null) }

    /** Throws if the phone has no screen lock, or has not been unlocked with it in the last five minutes. */
    fun save(key: PrivateKey) {
        val cipher = Cipher.getInstance(AES).apply { init(Cipher.ENCRYPT_MODE, key() ?: newKey()) }
        saved.edit().putString("sealed", Base64.getEncoder().encodeToString(cipher.iv + cipher.doFinal(key.encoded))).apply()
    }

    fun load(): PrivateKey? {
        val sealed = Base64.getDecoder().decode(saved.getString("sealed", null) ?: return null)
        val cipher = Cipher.getInstance(AES).apply { init(Cipher.DECRYPT_MODE, key() ?: return null, GCMParameterSpec(128, sealed, 0, 12)) }
        return Crypto.privateKey(cipher.doFinal(sealed, 12, sealed.size - 12))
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

    private companion object { const val NAME = "device"; const val AES = "AES/GCM/NoPadding" }
}
