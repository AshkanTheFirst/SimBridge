package com.simbridge.app.crypto

import android.content.Context
import android.os.Build
import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyProperties
import android.util.Base64
import java.math.BigInteger
import java.net.URLEncoder
import java.nio.ByteBuffer
import java.security.KeyFactory
import java.security.KeyPair
import java.security.KeyPairGenerator
import java.security.KeyStore
import java.security.SecureRandom
import java.security.interfaces.ECPublicKey
import java.security.spec.ECGenParameterSpec
import java.security.spec.ECPoint
import java.security.spec.ECPublicKeySpec
import javax.crypto.Cipher
import javax.crypto.KeyAgreement
import javax.crypto.KeyGenerator
import javax.crypto.Mac
import javax.crypto.SecretKey
import javax.crypto.spec.GCMParameterSpec
import javax.crypto.spec.SecretKeySpec

/**
 * Manages pairing PSK persistence (AndroidKeyStore-wrapped) and per-connection
 * authenticated ephemeral ECDH (P-256) + HKDF-SHA256 + AES-256-GCM sessions.
 */
class PairingStore(context: Context) {
    private val prefs = context.getSharedPreferences("simbridge_pairing", Context.MODE_PRIVATE)

    companion object {
        private const val KEYSTORE_ALIAS = "simbridge_psk_wrapper_v1"
        private const val PREF_DEVICE_ID = "device_id"
        private const val PREF_PSK_ENC = "psk_enc"
        private const val PREF_PSK_IV = "psk_iv"
    }

    fun getOrCreateIdentity(): Pair<String, ByteArray> {
        val existingId = prefs.getString(PREF_DEVICE_ID, null)
        val existingEnc = prefs.getString(PREF_PSK_ENC, null)
        val existingIv = prefs.getString(PREF_PSK_IV, null)
        if (existingId != null && existingEnc != null && existingIv != null) {
            runCatching {
                val psk = unwrapPsk(
                    Base64.decode(existingEnc, Base64.NO_WRAP),
                    Base64.decode(existingIv, Base64.NO_WRAP)
                )
                if (psk.size == 32) return existingId to psk
            }
        }
        return regenerateIdentity()
    }

    fun regenerateIdentity(): Pair<String, ByteArray> {
        val rnd = SecureRandom()
        val idBytes = ByteArray(4).also { rnd.nextBytes(it) }
        val deviceId = idBytes.joinToString("") { "%02x".format(it) }
        val psk = ByteArray(32).also { rnd.nextBytes(it) }
        val (enc, iv) = wrapPsk(psk)
        prefs.edit()
            .putString(PREF_DEVICE_ID, deviceId)
            .putString(PREF_PSK_ENC, Base64.encodeToString(enc, Base64.NO_WRAP))
            .putString(PREF_PSK_IV, Base64.encodeToString(iv, Base64.NO_WRAP))
            .apply()
        return deviceId to psk
    }

    fun buildPairingUri(deviceName: String = Build.MODEL): String {
        val (deviceId, psk) = getOrCreateIdentity()
        val pskB64Url = Base64.encodeToString(psk, Base64.URL_SAFE or Base64.NO_WRAP or Base64.NO_PADDING)
        val encodedName = URLEncoder.encode(deviceName, "UTF-8").replace("+", "%20")
        return "simbridge://pair?v=1&id=$deviceId&name=$encodedName&psk=$pskB64Url"
    }

    private fun getOrCreateKeystoreKey(): SecretKey {
        val ks = KeyStore.getInstance("AndroidKeyStore").apply { load(null) }
        (ks.getKey(KEYSTORE_ALIAS, null) as? SecretKey)?.let { return it }

        val kg = KeyGenerator.getInstance(KeyProperties.KEY_ALGORITHM_AES, "AndroidKeyStore")
        kg.init(
            KeyGenParameterSpec.Builder(
                KEYSTORE_ALIAS,
                KeyProperties.PURPOSE_ENCRYPT or KeyProperties.PURPOSE_DECRYPT
            )
                .setBlockModes(KeyProperties.BLOCK_MODE_GCM)
                .setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_NONE)
                .setKeySize(256)
                .build()
        )
        return kg.generateKey()
    }

    private fun wrapPsk(psk: ByteArray): Pair<ByteArray, ByteArray> {
        val cipher = Cipher.getInstance("AES/GCM/NoPadding")
        cipher.init(Cipher.ENCRYPT_MODE, getOrCreateKeystoreKey())
        return cipher.doFinal(psk) to cipher.iv
    }

    private fun unwrapPsk(enc: ByteArray, iv: ByteArray): ByteArray {
        val cipher = Cipher.getInstance("AES/GCM/NoPadding")
        cipher.init(Cipher.DECRYPT_MODE, getOrCreateKeystoreKey(), GCMParameterSpec(128, iv))
        return cipher.doFinal(enc)
    }
}

class CryptoSession(private val psk: ByteArray) {

    companion object {
        const val TYPE_CLIENT_HELLO: Byte = 0x01
        const val TYPE_SERVER_HELLO: Byte = 0x02
        const val TYPE_ENCRYPTED_DATA: Byte = 0x10

        private const val DIR_C2S: Byte = 0x01
        private const val DIR_S2C: Byte = 0x02
    }

    private var c2sKey: SecretKeySpec? = null
    private var s2cKey: SecretKeySpec? = null
    private var txCounter: Long = 0L
    private var lastRxCounter: Long = 0L

    val isReady: Boolean
        get() = c2sKey != null && s2cKey != null

    /**
     * Handles CLIENT_HELLO from iOS and returns SERVER_HELLO packet bytes.
     * Returns null if HMAC verification or public key validation fails.
     */
    @Synchronized
    fun processClientHello(packet: ByteArray): ByteArray? {
        // [0x01][clientPub:65][clientNonce:16][hmac:32] => 114 bytes
        if (packet.size != 114 || packet[0] != TYPE_CLIENT_HELLO) return null

        val clientPubBytes = packet.copyOfRange(1, 66)
        val clientNonce = packet.copyOfRange(66, 82)
        val clientHmac = packet.copyOfRange(82, 114)

        val expectedMac = hmacSha256(
            psk,
            "SB-HELLO-C".toByteArray(Charsets.UTF_8),
            clientPubBytes,
            clientNonce
        )
        if (!constantTimeEquals(expectedMac, clientHmac)) return null

        val serverKeyPair = generateP256KeyPair()
        val serverPubBytes = encodeUncompressedP256(serverKeyPair.public as ECPublicKey)
        val clientPubKey = decodeUncompressedP256(clientPubBytes, serverKeyPair) ?: return null

        val agreement = KeyAgreement.getInstance("ECDH")
        agreement.init(serverKeyPair.private)
        agreement.doPhase(clientPubKey, true)
        val ecdhShared = agreement.generateSecret()

        val serverNonce = ByteArray(16).also { SecureRandom().nextBytes(it) }
        val serverHmac = hmacSha256(
            psk,
            "SB-HELLO-S".toByteArray(Charsets.UTF_8),
            serverPubBytes,
            serverNonce,
            clientNonce
        )

        val ikm = ecdhShared + psk
        val salt = clientNonce + serverNonce
        val c2sBytes = hkdfSha256(ikm, salt, "SB-C2S-V1".toByteArray(Charsets.UTF_8), 32)
        val s2cBytes = hkdfSha256(ikm, salt, "SB-S2C-V1".toByteArray(Charsets.UTF_8), 32)

        c2sKey = SecretKeySpec(c2sBytes, "AES")
        s2cKey = SecretKeySpec(s2cBytes, "AES")
        txCounter = 0L
        lastRxCounter = 0L

        return ByteBuffer.allocate(1 + 65 + 16 + 32)
            .put(TYPE_SERVER_HELLO)
            .put(serverPubBytes)
            .put(serverNonce)
            .put(serverHmac)
            .array()
    }

    @Synchronized
    fun encrypt(plaintext: ByteArray): ByteArray? {
        val key = s2cKey ?: return null
        txCounter += 1L
        val counter = txCounter

        val nonce = buildNonce(DIR_S2C, counter)
        val aad = buildAad(counter)
        val cipher = Cipher.getInstance("AES/GCM/NoPadding")
        cipher.init(Cipher.ENCRYPT_MODE, key, GCMParameterSpec(128, nonce))
        cipher.updateAAD(aad)
        val ciphertext = cipher.doFinal(plaintext)

        return ByteBuffer.allocate(9 + ciphertext.size)
            .put(TYPE_ENCRYPTED_DATA)
            .putLong(counter)
            .put(ciphertext)
            .array()
    }

    @Synchronized
    fun decrypt(packet: ByteArray): ByteArray? {
        val key = c2sKey ?: return null
        if (packet.size < 9 + 16 || packet[0] != TYPE_ENCRYPTED_DATA) return null

        val counter = ByteBuffer.wrap(packet, 1, 8).long
        if (counter <= lastRxCounter) return null

        val ciphertext = packet.copyOfRange(9, packet.size)
        val nonce = buildNonce(DIR_C2S, counter)
        val aad = buildAad(counter)

        return runCatching {
            val cipher = Cipher.getInstance("AES/GCM/NoPadding")
            cipher.init(Cipher.DECRYPT_MODE, key, GCMParameterSpec(128, nonce))
            cipher.updateAAD(aad)
            val plain = cipher.doFinal(ciphertext)
            lastRxCounter = counter
            plain
        }.getOrNull()
    }

    private fun buildNonce(dir: Byte, counter: Long): ByteArray =
        ByteBuffer.allocate(12)
            .put(dir)
            .put(0)
            .put(0)
            .put(0)
            .putLong(counter)
            .array()

    private fun buildAad(counter: Long): ByteArray =
        ByteBuffer.allocate(9)
            .put(TYPE_ENCRYPTED_DATA)
            .putLong(counter)
            .array()

    private fun generateP256KeyPair(): KeyPair {
        val kpg = KeyPairGenerator.getInstance("EC")
        kpg.initialize(ECGenParameterSpec("secp256r1"))
        return kpg.generateKeyPair()
    }

    private fun encodeUncompressedP256(pub: ECPublicKey): ByteArray {
        val x = bigIntToFixed32(pub.w.affineX)
        val y = bigIntToFixed32(pub.w.affineY)
        return byteArrayOf(0x04) + x + y
    }

    private fun decodeUncompressedP256(bytes: ByteArray, refPair: KeyPair): ECPublicKey? {
        if (bytes.size != 65 || bytes[0] != 0x04.toByte()) return null
        val x = BigInteger(1, bytes.copyOfRange(1, 33))
        val y = BigInteger(1, bytes.copyOfRange(33, 65))
        val params = (refPair.public as ECPublicKey).params
        return runCatching {
            val spec = ECPublicKeySpec(ECPoint(x, y), params)
            KeyFactory.getInstance("EC").generatePublic(spec) as ECPublicKey
        }.getOrNull()
    }

    private fun bigIntToFixed32(value: BigInteger): ByteArray {
        val raw = value.toByteArray()
        return when {
            raw.size == 32 -> raw
            raw.size > 32 -> raw.copyOfRange(raw.size - 32, raw.size)
            else -> ByteArray(32 - raw.size) + raw
        }
    }

    private fun hmacSha256(key: ByteArray, vararg parts: ByteArray): ByteArray {
        val mac = Mac.getInstance("HmacSHA256")
        mac.init(SecretKeySpec(key, "HmacSHA256"))
        parts.forEach { mac.update(it) }
        return mac.doFinal()
    }

    private fun hkdfSha256(ikm: ByteArray, salt: ByteArray, info: ByteArray, length: Int): ByteArray {
        val prk = hmacSha256(salt, ikm)
        val result = ByteArray(length)
        var t = ByteArray(0)
        var offset = 0
        var counter = 1
        while (offset < length) {
            t = hmacSha256(prk, t, info, byteArrayOf(counter.toByte()))
            val toCopy = minOf(t.size, length - offset)
            System.arraycopy(t, 0, result, offset, toCopy)
            offset += toCopy
            counter++
        }
        return result
    }

    private fun constantTimeEquals(a: ByteArray, b: ByteArray): Boolean {
        if (a.size != b.size) return false
        var diff = 0
        for (i in a.indices) diff = diff or (a[i].toInt() xor b[i].toInt())
        return diff == 0
    }
}
