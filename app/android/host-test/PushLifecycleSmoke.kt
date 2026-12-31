package net.tinyrack.unum.push

import java.nio.ByteBuffer
import java.nio.file.Files
import java.security.KeyPair
import java.security.KeyPairGenerator
import java.security.interfaces.RSAPublicKey
import java.util.UUID
import javax.crypto.Cipher
import javax.crypto.KeyGenerator
import javax.crypto.SecretKey

private class MockKeys : BrokerKeys {
    var pair: KeyPair? = null
    private var aes: SecretKey? = null
    override fun storage(create: Boolean): SecretKey = aes ?: run {
        check(create)
        KeyGenerator.getInstance("AES").apply { init(256) }.generateKey().also { aes = it }
    }
    override fun forget() { aes = null }
    override fun begin(): RSAPublicKey {
        pair = KeyPairGenerator.getInstance("RSA").apply { initialize(2048) }.generateKeyPair()
        return pair!!.public as RSAPublicKey
    }
    override fun discard() { pair = null }
    override fun unwrap(bytes: ByteArray) = Cipher.getInstance("RSA/ECB/OAEPPadding").run {
        init(Cipher.DECRYPT_MODE, pair!!.private, brokerOaep)
        doFinal(bytes)
    }
}

internal class Fixture : AutoCloseable, PushTokens {
    val root = Files.createTempDirectory("broker-host")
    val path = root.resolve("state")
    val scope = BrokerScope(UUID.randomUUID(), UUID(0, 1), UUID.randomUUID())
    val device = UUID.randomUUID()
    val ref = mapOf("serverId" to scope.server.toString(), "accountId" to scope.account.toString(),
        "sessionId" to scope.session.toString())
    val settings = ref + mapOf("deviceId" to device.toString(), "expiresAt" to 500L, "completed" to true,
        "failed" to false, "waiting" to true, "minimumSeconds" to 10)
    val consent = ref + ("consent" to "push-v2")
    var allowed = true
    var time = 100L
    var calls = 0
    val secret = ByteArray(32) { it.toByte() }
    private val keys = MockKeys()
    val registry get() = PushRegistry(path, keys)
    val broker = PushLifecycle(this, keys, registry, { time }, { allowed })
    fun delivery() = PushDelivery(registry, FcmReplay(root.resolve("replay")), { time }, { allowed })
    override fun current(active: () -> Boolean): String {
        check(active()); calls++
        return "test_only:token"
    }
    override fun deleteIfInitialized() = error("unexpected")
    override fun close() { root.toFile().deleteRecursively() }
    fun prepare(ids: List<UUID> = listOf(scope.server, scope.account, scope.session, device)): Map<String, Any> {
        val response = checkNotNull(broker.prepare(consent))
        check(response.keys == setOf("attempt", "provider", "publicKey", "token"))
        uuid(response["attempt"])
        check(response["provider"] == "fcm" && (response["token"] as ByteArray).decodeToString() == "test_only:token")
        val der = response["publicKey"] as ByteArray
        val prefix = java.util.HexFormat.of().parseHex("30820122300d06092a864886f70d01010105000382010f00")
        check((prefix + der).contentEquals(keys.pair!!.public.encoded))
        val plain = ByteBuffer.allocate(96)
        ids.forEach { plain.putLong(it.mostSignificantBits).putLong(it.leastSignificantBits) }
        val wrapped = Cipher.getInstance("RSA/ECB/OAEPPadding").run {
            init(Cipher.ENCRYPT_MODE, keys.pair!!.public, javax.crypto.spec.OAEPParameterSpec("SHA-256", "MGF1",
                java.security.spec.MGF1ParameterSpec.SHA256, javax.crypto.spec.PSource.PSpecified.DEFAULT))
            doFinal(plain.put(secret).array())
        }
        return settings + mapOf("attempt" to response.getValue("attempt"), "wrappedKey" to wrapped)
    }
}

fun main() = Fixture().use {
    with(it) {
        allowed = false
        check(broker.prepare(consent) == null)
        allowed = true
        check(broker.prepare(ref + ("consent" to true)) == null)
        check(runCatching { broker.prepare(consent + ("serverId" to scope.account.toString())) }.isFailure)
        check(runCatching { broker.prepare(consent + ("extra" to 1)) }.isFailure && calls == 0)
        val stale = prepare()
        check(broker.clear(scope) && !broker.commit(stale))
        for (i in 0..3) {
            val ids = mutableListOf(scope.server, scope.account, scope.session, device)
            ids[i] = UUID.randomUUID()
            check(!broker.commit(prepare(ids)) && broker.state(scope) == null)
        }
        val denied = prepare()
        allowed = false
        check(!broker.commit(denied))
        allowed = true
        check(!broker.commit(denied))
        val malformed = prepare()
        check(!broker.commit(malformed + ("wrappedKey" to ByteArray(255))) && !broker.commit(malformed))
        val corrupt = prepare()
        (corrupt.getValue("wrappedKey") as ByteArray)[0] = (corrupt.getValue("wrappedKey") as ByteArray)[0].inc()
        check(runCatching { broker.commit(corrupt) }.isFailure && !broker.commit(corrupt))
        val expired = prepare()
        time += 301
        check(!broker.commit(expired))
        time = 100
        val first = prepare()
        val current = prepare()
        check(!broker.commit(first) && broker.commit(current) && !broker.commit(current))
        check(broker.state(scope) == device.toString())
        check(!broker.changed(false) && broker.changed(true) && broker.changed(false))
        val count = calls
        check(broker.update(settings + ("minimumSeconds" to 5)) && count == calls)
        check(!broker.update(settings + ("deviceId" to UUID.randomUUID().toString())))
        for (bad in listOf("expiresAt" to 100, "expiresAt" to 86501L, "minimumSeconds" to -1))
            check(!runCatching { broker.update(settings + bad) }.getOrDefault(false))
        allowed = false
        check(broker.state(scope) == device.toString() && !broker.changed(false) && !broker.update(settings))
        check(!broker.clear(scope.copy(session = UUID.randomUUID())) && broker.state(scope) != null)
        check(broker.clear(scope) && broker.clear(scope) && broker.state(scope) == null)
        println("PASS broker: consent, DER/OAEP, bound scope, attempt replacement, clear, expiry, policy, rotation")
    }
}
