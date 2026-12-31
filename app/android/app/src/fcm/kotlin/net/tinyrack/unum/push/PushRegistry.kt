package net.tinyrack.unum.push

import android.os.Build
import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyProperties
import java.math.BigInteger
import java.nio.file.Files
import java.nio.file.Path
import java.nio.file.StandardCopyOption.*
import java.security.KeyPairGenerator
import java.security.KeyStore
import java.security.PrivateKey
import java.security.interfaces.RSAPublicKey
import java.security.spec.MGF1ParameterSpec
import javax.crypto.Cipher
import javax.crypto.KeyGenerator
import javax.crypto.SecretKey
import javax.crypto.spec.GCMParameterSpec
import javax.crypto.spec.OAEPParameterSpec
import javax.crypto.spec.PSource

// Local only. No Connect credentials, URL, HTTP client or registration token store.
internal interface BrokerKeys {
    fun begin(): RSAPublicKey
    fun unwrap(bytes: ByteArray): ByteArray
    fun discard()
    fun storage(create: Boolean): SecretKey
    fun forget()
}

internal val brokerOaep = OAEPParameterSpec("SHA-256", "MGF1", MGF1ParameterSpec.SHA256, PSource.PSpecified.DEFAULT)

// PKCS#1 RSAPublicKey, not X.509 SubjectPublicKeyInfo. Fixed 2048 bits and F4.
internal fun publicDer(key: RSAPublicKey): ByteArray {
    require(key.modulus.bitLength() == 2048 && key.publicExponent == BigInteger.valueOf(65537))
    return byteArrayOf(0x30, -126, 1, 10, 2, -126, 1, 1) + key.modulus.toByteArray() + byteArrayOf(2, 3, 1, 0, 1)
}

internal class AndroidBrokerKeys : BrokerKeys {
    private val store = KeyStore.getInstance("AndroidKeyStore").apply { load(null) }
    private val rsa = "unum.broker.v2.attempt"
    private val aes = "unum.broker.v2.storage"

    override fun begin(): RSAPublicKey {
        check(Build.VERSION.SDK_INT >= 35)
        discard()
        val spec = KeyGenParameterSpec.Builder(rsa, KeyProperties.PURPOSE_DECRYPT)
            .setKeySize(2048).setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_RSA_OAEP)
            .setDigests(KeyProperties.DIGEST_SHA256).setMgf1Digests(KeyProperties.DIGEST_SHA256).build()
        val pair = KeyPairGenerator.getInstance("RSA", "AndroidKeyStore").run {
            initialize(spec)
            generateKeyPair()
        }
        check(pair.private.encoded == null)
        return pair.public as RSAPublicKey
    }

    override fun unwrap(bytes: ByteArray): ByteArray = Cipher.getInstance("RSA/ECB/OAEPWithSHA-256AndMGF1Padding").run {
        init(Cipher.DECRYPT_MODE, store.getKey(rsa, null) as PrivateKey, brokerOaep)
        doFinal(bytes)
    }

    override fun discard() = remove(rsa)
    override fun forget() = remove(aes)
    private fun remove(alias: String) {
        if (store.containsAlias(alias)) store.deleteEntry(alias)
        check(!store.containsAlias(alias))
    }

    override fun storage(create: Boolean): SecretKey {
        (store.getKey(aes, null) as? SecretKey)?.let { return it }
        check(create)
        return KeyGenerator.getInstance("AES", "AndroidKeyStore").run {
            init(KeyGenParameterSpec.Builder(aes, KeyProperties.PURPOSE_ENCRYPT or KeyProperties.PURPOSE_DECRYPT)
                .setKeySize(256).setBlockModes(KeyProperties.BLOCK_MODE_GCM)
                .setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_NONE).build())
            generateKey()
        }
    }
}

// One bound registration and at most one tap. All access serialized by NativePush.
internal class PushRegistry(private val path: Path, private val keys: BrokerKeys) {
    private val temp = path.resolveSibling("${path.fileName}.tmp")
    private val aad = "unum.broker.v2".toByteArray()

    fun read(): BrokerRecord? {
        if (Files.notExists(path)) return null
        check(Files.size(path) in 29..1024)
        val sealed = Files.readAllBytes(path)
        val cipher = Cipher.getInstance("AES/GCM/NoPadding")
        cipher.init(Cipher.DECRYPT_MODE, keys.storage(false), GCMParameterSpec(128, sealed, 0, 12))
        cipher.updateAAD(aad)
        val bytes = cipher.doFinal(sealed, 12, sealed.size - 12)
        return try { BrokerRecord.decode(bytes) } finally { bytes.fill(0) }
    }

    fun write(record: BrokerRecord) {
        val cipher = Cipher.getInstance("AES/GCM/NoPadding")
        cipher.init(Cipher.ENCRYPT_MODE, keys.storage(true))
        cipher.updateAAD(aad)
        check(cipher.iv.size == 12)
        val bytes = record.encode()
        val sealed = try { cipher.doFinal(bytes) } finally { bytes.fill(0) }
        temp.toFile().outputStream().use { it.write(cipher.iv); it.write(sealed); it.fd.sync() }
        Files.move(temp, path, ATOMIC_MOVE, REPLACE_EXISTING)
    }

    fun clear() {
        try { keys.forget() } finally {
            Files.deleteIfExists(path)
            Files.deleteIfExists(temp)
        }
    }
}
