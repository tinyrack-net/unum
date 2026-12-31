package net.tinyrack.unum

import android.app.Activity
import android.app.Instrumentation
import android.os.Bundle
import android.os.Process
import java.nio.ByteBuffer
import java.security.KeyStore
import java.security.MessageDigest
import java.security.cert.X509Certificate
import java.util.Base64
import java.util.UUID

private fun encode(bytes: ByteArray) = Base64.getUrlEncoder().withoutPadding().encodeToString(bytes)
private fun identityAlias(scope: ConnectSessionServer) = "unum.connect.v1.${scope.id}.${scope.serverCertSha256}"
private fun prop(key: String): String {
    val proc = ProcessBuilder("/system/bin/getprop", key).start()
    val value = proc.inputStream.bufferedReader().use { it.readText().trim() }
    check(proc.waitFor() == 0)
    return value
}

class ConnectProbe : Instrumentation() {
    private var phase = "isolation"
    private var mode = "single"
    override fun onCreate(arguments: Bundle?) {
        mode = arguments?.getString("phase") ?: "single"
        start()
    }

    override fun onStart() {
        val result = Bundle()
        val success = try {
            check(context.packageName == targetContext.packageName)
            check(Regex("net[.]tinyrack[.]unum[.]probe[.]p[0-9a-f]{20}").matches(context.packageName))
            check(Process.myUserHandle() == android.os.UserHandle.getUserHandleForUid(0))
            check(prop("ro.kernel.qemu") == "1" && prop("ro.boot.qemu.avd_name") == "unum_test")
            val root = targetContext.noBackupFilesDir
            when (mode) {
                "single", "register" -> {
                    check(root.resolve("single-run").createNewFile())
                    exercise()
                }
                "resume" -> {
                    check(root.resolve("single-run").exists() && root.resolve("resume-once").createNewFile())
                    resumeRegistration()
                }
                else -> error("Unknown phase")
            }
            result.putString("probePid", Process.myPid().toString())
            result.putString("status", "PASS")
            true
        } catch (failure: Throwable) {
            val locations = failure.stackTrace.filter { it.className.startsWith("net.tinyrack.unum.") }
                .take(5).joinToString(" ") { "${it.fileName}:${it.lineNumber}" }
            result.putString("status", "FAIL $phase ${failure.javaClass.simpleName} $locations")
            false
        }
        finish(if (success) Activity.RESULT_OK else Activity.RESULT_CANCELED, result)
    }

    private val handoff get() = targetContext.noBackupFilesDir.resolve("peer.bin")

    private fun resumeRegistration() {
        phase = "cold-restore"
        val bytes = ByteBuffer.wrap(handoff.readBytes())
        check(bytes.remaining() == 4 + 16 * 4 + 32 * 3)
        check(bytes.int != Process.myPid())
        fun uuid() = UUID(bytes.long, bytes.long)
        fun digest() = ByteArray(32).also { bytes.get(it) }
        val fixture = ConnectSessionServer(uuid(), encode(ByteArray(32)))
        val server = ConnectSessionServer(uuid(), encode(digest()))
        val binding = ConnectSessionBinding(server, uuid(), uuid())
        val fingerprint = encode(digest())
        val authDigest = digest()
        val ks = KeyStore.getInstance("AndroidKeyStore").apply { load(null) }
        val store = openConnectSessionStore(targetContext)
        val aes = listOf(ConnectPart.SESSION, ConnectPart.DIRECT).map { it.alias(binding.name) }
        try {
            // No create=true, pairing or in-memory approvals in this process.
            val restored = checkNotNull(store.restore(ConnectIdentity::verify))
            check(restored == mapOf("serverId" to server.id.toString(), "serverCertSha256" to server.serverCertSha256,
                "accountId" to binding.accountId.toString(), "sessionId" to binding.sessionId.toString(),
                "deviceFingerprint" to fingerprint, "directOrigin" to "https://probe.invalid", "remote" to false))
            check(runCatching { store.remember(restored, ConnectIdentity::verify) }.isFailure)
            val target = restored.filterKeys { it in setOf("serverId", "serverCertSha256", "accountId", "sessionId") }.sessionBinding()
            val peer = ConnectIdentity.load(fixture, false)
            val device = ConnectIdentity.load(target.server, false)
            check(device.privateKey.encoded == null && device.privateKey.format == null)
            for (alias in aes) check(checkNotNull(ks.getKey(alias, null)).encoded == null)
            phase = "cold-mtls"
            val leaf = device.certificate as X509Certificate
            val client = ConnectSessionTls(target, device.privateKey, leaf, store)
            try {
                val tls = Peer(peer, leaf, client)
                tls.handshake(authDigest = authDigest)
                tls.reply("UC", ready = false)
                tls.reply("O1")
                fun mux(kind: Byte, text: String) = ByteBuffer.allocate(9 + text.length)
                    .put(kind).putInt(1).putInt(text.length).put(text.toByteArray()).array().decodeToString()
                tls.request(mux(1, "probe"))
                val answer = mux(2, "ok")
                tls.reply(answer, answer)
            } finally { client.close() }
            check(store.remember(restored, ConnectIdentity::verify))
            phase = "cold-cleanup"
            store.clear(target)
            check(store.restore(ConnectIdentity::verify) == null && aes.none(ks::containsAlias))
            check(targetContext.noBackupFilesDir.resolve("unum-connect-sessions-v1").list()?.isEmpty() == true)
        } finally {
            val failures = (aes + identityAlias(server) + identityAlias(fixture)).filter { alias -> runCatching {
                if (ks.containsAlias(alias)) ks.deleteEntry(alias)
                check(!ks.containsAlias(alias))
            }.isFailure }
            check(handoff.delete() && failures.isEmpty())
        }
    }

    private fun exercise() {
        phase = "identity"
        val ks = KeyStore.getInstance("AndroidKeyStore").apply { load(null) }
        val fixture = ConnectSessionServer(UUID.randomUUID(), encode(ByteArray(32)))
        val aliases = mutableListOf(identityAlias(fixture))
        check(!ks.containsAlias(aliases.single()))
        try {
            val peer = ConnectIdentity.load(fixture, true)
            val pin = encode(MessageDigest.getInstance("SHA-256").digest(peer.certificate.encoded))
            val server = ConnectSessionServer(UUID.randomUUID(), pin)
            check(!ks.containsAlias(identityAlias(server)))
            aliases.add(identityAlias(server))
            val entry = ConnectIdentity.load(server, true)
            val leaf = entry.certificate as X509Certificate
            check(entry.privateKey.encoded == null && entry.privateKey.format == null)
            val fingerprint = encode(ConnectIdentity.verify(server))
            check(fingerprint != pin && ConnectIdentity.load(server, true).certificate == leaf)
            check(!NativePush.supported(targetContext))
            val store = openConnectSessionStore(targetContext)
            val account = UUID.randomUUID()
            val session = UUID.randomUUID()
            val binding = ConnectSessionBinding(server, account, session)
            val dir = targetContext.noBackupFilesDir.resolve("unum-connect-sessions-v1")
            val bundle = dir.resolve(binding.name)
            val current = dir.resolve("current")
            val aes = listOf(ConnectPart.SESSION, ConnectPart.DIRECT).map { it.alias(binding.name) }
            check(aes.none(ks::containsAlias))
            aliases.addAll(aes)
            val token = (UUID.randomUUID().toString() + UUID.randomUUID()).replace("-", "")
            val direct = "https://probe.invalid"
            val fields = mapOf("serverId" to server.id.toString(), "serverCertSha256" to pin,
                "accountId" to account.toString(), "sessionId" to session.toString(),
                "deviceFingerprint" to fingerprint, "directOrigin" to direct, "remote" to false)
            fun empty() {
                check(!bundle.exists() && !current.exists() && aes.none(ks::containsAlias))
                check(store.restore(ConnectIdentity::verify) == null)
            }
            fun pair(accept: Boolean) {
                val pair = ConnectPairTls(server, entry.privateKey, leaf) { store }
                try {
                    val tls = Peer(peer, leaf, pair)
                    tls.handshake()
                    tls.request("""{"type":"claim","server_id":"${server.id}","invite_id":"${UUID.randomUUID()}","secret":"${"A".repeat(43)}","name":"Probe"}""" + "\n")
                    val claimed = "{\"type\":\"claimed\"}\n"
                    tls.reply(claimed, claimed)
                    tls.request("{\"type\":\"poll\"}\n")
                    val head = """{"type":"paired","session_id":"$session","account_id":"$account","""
                    tls.reply(head + """"token":"$token","direct_origin":"$direct"}""" + "\n",
                        head + "\"stored\":true}\n")
                    check(store.isIntact(binding) && store.restore(ConnectIdentity::verify) == null)
                    for (alias in aes) check(checkNotNull(ks.getKey(alias, null)).encoded == null)
                    if (accept) {
                        var ack = false
                        pair.acceptStored(mapOf("id" to pair.id, "accountId" to account.toString(),
                            "sessionId" to session.toString())) { ack = it }
                        check(ack)
                    }
                } finally { pair.close() }
            }
            phase = "cancel"
            pair(false)
            empty()
            phase = "pair"
            pair(true)
            check(runCatching { store.remember(fields, ConnectIdentity::verify) }.isFailure)
            val expected = ByteBuffer.allocate(116).put("UCA1".toByteArray()).apply {
                for (id in listOf(server.id, account, session)) putLong(id.mostSignificantBits).putLong(id.leastSignificantBits)
            }.put(token.toByteArray()).array()
            fun reconnect(reply: String) {
                val key = ConnectIdentity.load(server, false)
                check(key.certificate == leaf)
                val sessionTls = ConnectSessionTls(binding, key.privateKey, leaf, openConnectSessionStore(targetContext))
                try {
                    val tls = Peer(peer, leaf, sessionTls)
                    tls.handshake(expected)
                    tls.reply(reply.take(2), ready = false)
                    tls.reply(reply.drop(2))
                } finally { sessionTls.close() }
            }
            phase = "reject"
            check(runCatching { reconnect("UCR1") }.exceptionOrNull() is SessionRejected)
            check(!current.exists())
            phase = "approve"
            reconnect("UCO1")
            check(!current.exists() && store.remember(fields, ConnectIdentity::verify))
            phase = "restore"
            val reopened = openConnectSessionStore(targetContext)
            check(reopened.restore(ConnectIdentity::verify) == fields)
            for (file in listOf(bundle, current)) {
                val bytes = file.readBytes().decodeToString()
                check(token !in bytes && direct !in bytes)
            }
            reconnect("UCO1")
            phase = "tamper"
            val bytes = bundle.readBytes()
            bytes[0] = bytes[0].inc()
            bundle.writeBytes(bytes)
            check(!reopened.isIntact(binding) && reopened.restore(ConnectIdentity::verify) == null)
            phase = "forget"
            reopened.forgetDevice(server, session)
            empty()
            pair(true)
            store.forgetUser(server, account)
            empty()
            pair(true)
            store.clear(binding)
            empty()
            check(dir.list()?.isEmpty() == true && ConnectIdentity.load(server, false).certificate == leaf)
            phase = "cleanup"
            if (mode == "register") {
                phase = "persist"
                pair(true)
                reconnect("UCO1")
                check(store.remember(fields, ConnectIdentity::verify))
                // Public identifiers, certificate hashes and synthetic peer verifier only.
                val output = ByteBuffer.allocate(4 + 16 * 4 + 32 * 3).putInt(Process.myPid())
                fun put(id: UUID) { output.putLong(id.mostSignificantBits).putLong(id.leastSignificantBits) }
                put(fixture.id)
                put(server.id)
                output.put(Base64.getUrlDecoder().decode(pin))
                put(account)
                put(session)
                output.put(Base64.getUrlDecoder().decode(fingerprint))
                output.put(MessageDigest.getInstance("SHA-256").digest(expected))
                check(!output.hasRemaining() && handoff.createNewFile())
                handoff.outputStream().use { it.write(output.array()); it.fd.sync() }
                aliases.clear() // Transfer cleanup to the second process only after persistence.
            }
        } finally {
            // Only aliases created by this single-use package. No alias enumeration.
            val failures = aliases.filter { alias -> runCatching {
                if (ks.containsAlias(alias)) ks.deleteEntry(alias)
                check(!ks.containsAlias(alias))
            }.isFailure }
            check(failures.isEmpty())
        }
    }
}
