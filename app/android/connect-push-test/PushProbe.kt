package net.tinyrack.unum.push

import android.app.Activity
import android.app.Instrumentation
import android.content.pm.ApplicationInfo
import android.content.pm.PackageManager
import android.os.Bundle
import android.os.Process
import com.nimbusds.jose.*
import com.nimbusds.jose.crypto.DirectEncrypter
import javax.crypto.Cipher
import java.nio.ByteBuffer
import java.security.KeyFactory
import java.security.spec.X509EncodedKeySpec
import java.security.SecureRandom
import java.util.Base64
import java.util.UUID

private fun now() = System.currentTimeMillis() / 1000
private fun id() = UUID.randomUUID()
private fun prop(key: String): String {
    val process = ProcessBuilder("/system/bin/getprop", key).start()
    val value = process.inputStream.bufferedReader().use { it.readText().trim() }
    check(process.waitFor() == 0)
    return value
}

class PushProbe : Instrumentation() {
    private var phase = ""
    private var step = "isolation"
    private val root get() = targetContext.noBackupFilesDir
    private val handoff get() = root.resolve("synthetic.bin")
    private val keys by lazy { AndroidBrokerKeys() }
    private val store by lazy { PushRegistry(root.toPath().resolve("probe-v2"), keys) }
    private var allowed = true
    private val delivery by lazy { PushDelivery.android(targetContext, store, ::now) { allowed } }
    private val lifecycle by lazy {
        PushLifecycle(object : PushTokens {
            override fun current(active: () -> Boolean): String { check(active()); return "synthetic" }
            override fun deleteIfInitialized() = error("unexpected")
        }, keys, store, ::now) { allowed }
    }
    private val displays = mutableListOf<Pair<UUID, Long>>()

    override fun onCreate(arguments: Bundle?) {
        phase = arguments?.getString("phase") ?: ""
        start()
    }

    override fun onStart() {
        val result = Bundle()
        val success = try {
            check(context.packageName == targetContext.packageName)
            check(context.packageName.matches(Regex("net[.]tinyrack[.]unum[.]pushprobe[.]p[0-9a-f]{20}")))
            check(context.applicationInfo.flags and ApplicationInfo.FLAG_TEST_ONLY != 0)
            check(context.packageManager.getPackageInfo(context.packageName, PackageManager.GET_PERMISSIONS)
                .requestedPermissions.isNullOrEmpty())
            check(Process.myUserHandle() == android.os.UserHandle.getUserHandleForUid(0))
            check(prop("ro.kernel.qemu") == "1" && prop("ro.boot.qemu.avd_name") == "unum_test")
            check(phase in listOf("deliver", "resume", "spent") && root.resolve(phase).createNewFile())
            if (phase == "deliver") deliver() else resume()
            result.putString("probePid", Process.myPid().toString())
            result.putString("status", "PASS")
            true
        } catch (failure: Throwable) {
            val line = failure.stackTrace.firstOrNull { it.fileName == "PushProbe.kt" }?.lineNumber ?: 0
            result.putString("status", "FAIL $step ${failure.javaClass.simpleName} $line")
            false
        }
        finish(if (success) Activity.RESULT_OK else Activity.RESULT_CANCELED, result)
    }

    private fun receive(jwe: String, foreground: Boolean = false, extra: Boolean = false) {
        val data = mutableMapOf("jwe" to jwe)
        if (extra) data["unknown"] = "field"
        delivery.receive(data, { foreground }) { ticket, ttl -> displays.add(ticket to ttl) }
    }

    private fun deliver() {
        step = "keystore"
        val scope = BrokerScope(id(), UUID(0, 1), id())
        val device = id()
        val reference = mapOf("serverId" to scope.server.toString(), "accountId" to scope.account.toString(),
            "sessionId" to scope.session.toString(), "consent" to "push-v2")
        allowed = false
        check(lifecycle.prepare(reference) == null)
        allowed = true
        check(lifecycle.prepare(reference + ("consent" to "other")) == null)
        val prepared = checkNotNull(lifecycle.prepare(reference))
        val prefix = Base64.getDecoder().decode("MIIBIjANBgkqhkiG9w0BAQEFAAOCAQ8A")
        val publicKey = KeyFactory.getInstance("RSA").generatePublic(
            X509EncodedKeySpec(prefix + (prepared["publicKey"] as ByteArray)))
        val key = ByteArray(32).also(SecureRandom()::nextBytes)
        val sender = DirectEncrypter(key)
        val plain = ByteBuffer.allocate(96)
        for (value in listOf(scope.server, scope.account, scope.session, device)) {
            plain.putLong(value.mostSignificantBits).putLong(value.leastSignificantBits)
        }
        val wrapped = Cipher.getInstance("RSA/ECB/OAEPPadding").run {
            init(Cipher.ENCRYPT_MODE, publicKey, brokerOaep)
            doFinal(plain.put(key).array())
        }
        step = "consent"
        val until = now() + 300
        val settings = reference - "consent" + mapOf("deviceId" to device.toString(), "expiresAt" to until,
            "completed" to true, "failed" to false, "waiting" to true, "minimumSeconds" to 10,
            "attempt" to prepared.getValue("attempt"), "wrappedKey" to wrapped)
        val conversation = id()
        val expected = id()
        fun envelope(revision: Int, event: UUID = id(), session: UUID = scope.session,
                     issued: Long = now(), expiry: Long = until + 300, elapsed: Int = 10000): String {
            val body = """{"v":1,"event_id":"$event","server_id":"${scope.server}","account_id":"${scope.account}",
                "session_id":"$session","conversation_id":"$conversation","revision":$revision,"event":"completed",
                "elapsed_ms":$elapsed,"issued_at":$issued,"expires_at":$expiry}"""
            val jwe = JWEObject(JWEHeader(JWEAlgorithm.DIR, EncryptionMethod.A256GCM), Payload(body))
            jwe.encrypt(sender)
            return jwe.serialize()
        }
        receive(envelope(1))
        check(displays.isEmpty() && lifecycle.state(scope) == null)
        check(lifecycle.commit(settings) && keys.storage(false).encoded == null)
        step = "verification"
        val valid = envelope(5, expected)
        val tag = valid.lastIndexOf('.') + 1
        receive(valid.replaceRange(tag, tag + 1, if (valid[tag] == 'A') "B" else "A"))
        receive(valid, extra = true)
        receive(envelope(20, session = id()))
        receive(envelope(20, issued = now() - 10, expiry = now()))
        receive(envelope(20, issued = until - 10))
        val foreground = envelope(2)
        receive(foreground, foreground = true)
        receive(foreground)
        receive(envelope(3, elapsed = 9999))
        receive(envelope(1))
        allowed = false
        receive(valid)
        allowed = true
        check(displays.isEmpty())
        step = "display"
        val before = now()
        receive(valid)
        receive(valid)
        receive(envelope(5))
        receive(envelope(6, expected))
        val (ticket, ttl) = displays.single()
        check(ttl in (until - now())..(until - before) && ttl > 0)
        check(delivery.consume(scope, id()) == null)
        check(delivery.consume(scope.copy(session = id()), ticket) == null)
        // Only synthetic ciphertext, identifiers and callback ticket cross processes.
        java.io.DataOutputStream(handoff.outputStream()).use {
            it.writeInt(Process.myPid())
            for (value in listOf(ticket, expected, conversation, scope.server, scope.account, scope.session, device)) it.writeUTF(value.toString())
            it.writeUTF(valid)
            it.writeUTF(envelope(6))
        }
    }

    private fun resume() {
        step = "restore"
        check(keys.storage(false).encoded == null)
        java.io.DataInputStream(handoff.inputStream()).use { input ->
            check(input.readInt() != Process.myPid())
            val ticket = UUID.fromString(input.readUTF())
            val expected = input.readUTF()
            val conversation = input.readUTF()
            fun readId() = UUID.fromString(input.readUTF())
            val scope = BrokerScope(readId(), readId(), readId())
            check(lifecycle.state(scope) == input.readUTF())
            val original = input.readUTF()
            val fresh = input.readUTF()
            step = "durable-replay"
            receive(original)
            check(displays.isEmpty())
            step = "one-shot"
            if (phase == "resume") {
                val event = checkNotNull(delivery.consume(scope, ticket))
                check(event["event_id"] == expected && event["conversation_id"] == conversation &&
                    event["revision"] == 5L && event["event"] == "completed" && event["elapsed_ms"] == 10000L)
                check(delivery.consume(scope, ticket) == null)
            } else {
                check(root.resolve("resume").exists() && delivery.consume(scope, ticket) == null)
                step = "revocation"
                receive(fresh)
                val next = displays.single().first
                check(next != ticket)
                check(lifecycle.clear(scope))
                check(lifecycle.state(scope) == null && delivery.consume(scope, next) == null)
            }
        }
    }
}
