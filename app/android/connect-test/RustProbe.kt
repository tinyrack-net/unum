package net.tinyrack.unum

import android.app.Activity
import android.app.Instrumentation
import android.os.Bundle
import android.os.Process
import java.io.ByteArrayOutputStream
import java.io.DataInputStream
import java.io.DataOutputStream
import java.net.InetAddress
import java.net.InetSocketAddress
import java.net.Proxy
import java.net.Socket
import java.nio.ByteBuffer
import java.security.KeyStore
import java.security.cert.X509Certificate
import java.util.Base64
import java.util.UUID
import org.json.JSONObject

// Test carrier only. Preserve TLS records so a final pairing reply is delivered
// before the server's close_notify even when TCP coalesces them.
private class Wire(private val port: Int, private val read: (ByteArray) -> Map<String, Any>,
                   private val write: (ByteArray) -> Map<String, Any>) : java.io.Closeable {
    private val socket = Socket(Proxy.NO_PROXY)
    private val input by lazy { DataInputStream(socket.getInputStream()) }
    private val output by lazy { DataOutputStream(socket.getOutputStream()) }
    private var pending = byteArrayOf()
    private var ready = false
    override fun close() = socket.close()

    fun open(first: Map<String, Any>) {
        socket.soTimeout = 12000
        socket.connect(InetSocketAddress(InetAddress.getByAddress(byteArrayOf(10, 0, 2, 2)), port), 5000)
        val leaf = first["certificate"] as ByteArray
        output.writeShort(leaf.size)
        output.write(leaf)
        step(first)
        while (!ready) receive()
        check(pending.isEmpty())
    }

    private fun step(result: Map<String, Any>) {
        output.write(result["outbound"] as ByteArray)
        output.flush()
        pending += result["plaintext"] as ByteArray
        check(pending.size <= 98304)
        ready = result["ready"] == true
    }

    private fun receive() {
        val header = ByteArray(5).also { input.readFully(it) }
        val size = ByteBuffer.wrap(header).getShort(3).toInt() and 65535
        check(size in 1..18432)
        step(read(header + ByteArray(size).also { input.readFully(it) }))
    }

    fun take(count: Int): ByteArray {
        require(count in 0..65536)
        while (pending.size < count) receive()
        val result = pending.copyOf(count)
        pending = pending.copyOfRange(count, pending.size)
        return result
    }

    fun send(bytes: ByteArray) = step(write(bytes))

    fun line(request: String): JSONObject {
        send((request + "\n").toByteArray())
        while (pending.indexOf(10) == -1) {
            check(pending.size < 4096)
            receive()
        }
        return JSONObject(take(pending.indexOf(10) + 1).decodeToString())
    }

    fun me(): UUID {
        val request = """{"path":"/api/me"}""".toByteArray()
        send(ByteBuffer.allocate(9 + request.size).put(1).putInt(1).putInt(request.size).put(request).array())
        val body = ByteArrayOutputStream()
        var ok = false
        repeat(64) {
            val header = ByteBuffer.wrap(take(9))
            val kind = header.get().toInt()
            check(header.int == 1)
            val payload = take(header.int)
            when (kind) {
                5 -> { check(!ok && JSONObject(payload.decodeToString()).getInt("status") == 200); ok = true }
                2 -> { check(ok && body.size() + payload.size <= 16384); body.write(payload) }
                3 -> {
                    check(ok && payload.isEmpty())
                    val account = JSONObject(body.toByteArray().decodeToString())
                    check(!account.has("token") && account.getString("email") == "activation@example.invalid")
                    return UUID.fromString(account.getString("id"))
                }
                else -> error("unexpected packet")
            }
        }
        error("response limit")
    }
}

class RustProbe : Instrumentation() {
    private lateinit var args: Bundle
    private var phase = "guard"
    override fun onCreate(arguments: Bundle?) {
        args = checkNotNull(arguments)
        start()
    }

    override fun onStart() {
        val result = Bundle()
        val success = try {
            check(context.packageName == targetContext.packageName)
            check(Regex("net[.]tinyrack[.]unum[.]rustprobe[.]p[0-9a-f]{20}").matches(context.packageName))
            check(Process.myUserHandle() == android.os.UserHandle.getUserHandleForUid(0))
            for ((name, value) in mapOf("ro.kernel.qemu" to "1", "ro.boot.qemu.avd_name" to "unum_test")) {
                val proc = ProcessBuilder("/system/bin/getprop", name).start()
                check(proc.inputStream.bufferedReader().use { it.readText().trim() } == value && proc.waitFor() == 0)
            }
            val server = ConnectSessionServer(identifier(args.getString("server")), checkNotNull(args.getString("pin")))
            val port = checkNotNull(args.getString("port")).toInt()
            check(port in 1024..65535)
            val ks = KeyStore.getInstance("AndroidKeyStore").apply { load(null) }
            val alias = "unum.connect.v1.${server.id}.${server.serverCertSha256}"
            val root = targetContext.noBackupFilesDir
            if (args.getString("phase") == "leaf") {
                phase = "identity"
                check(root.resolve("new").createNewFile() && !ks.containsAlias(alias))
                check(ConnectIdentity.load(server, true).privateKey.encoded == null)
                result.putString("leaf", Base64.getUrlEncoder().withoutPadding().encodeToString(ConnectIdentity.verify(server)))
            } else {
                check(args.getString("phase") == "exchange" && root.resolve("new").exists())
                check(root.resolve("once").createNewFile() && ks.containsAlias(alias))
                try { exchange(server, port) } finally {
                    ks.deleteEntry(alias)
                    check(!ks.containsAlias(alias))
                }
            }
            result.putString("status", "PASS")
            true
        } catch (failure: Throwable) {
            val at = failure.stackTrace.filter { it.className.startsWith("net.tinyrack.unum.") }
                .take(4).joinToString(" ") { "${it.fileName}:${it.lineNumber}" }
            result.putString("status", "FAIL $phase ${failure.javaClass.simpleName} $at")
            false
        }
        finish(if (success) Activity.RESULT_OK else Activity.RESULT_CANCELED, result)
    }

    private fun exchange(server: ConnectSessionServer, port: Int) {
        phase = "control"
        val store = openConnectSessionStore(targetContext)
        val entry = ConnectIdentity.load(server, false)
        val leaf = entry.certificate as X509Certificate
        val tls = ConnectTls(entry.privateKey, leaf, Base64.getUrlDecoder().decode(server.serverCertSha256))
        Wire(port, tls::receive, tls::write).use { control ->
            control.open(tls.open())
            val device = Base64.getUrlEncoder().withoutPadding().encodeToString(tls.authenticatedDevice(server))
            val id = ByteBuffer.wrap(control.take(16)).let { UUID(it.long, it.long) }
            val secret = control.take(43).decodeToString()
            check(Regex("[A-Za-z0-9_-]{43}").matches(secret))
            val pair = ConnectPairTls(server, entry.privateKey, leaf) { store }
            val binding = try {
                phase = "pair-mtls"
                Wire(port, pair::receive, pair::write).use { channel ->
                    channel.open(pair.open())
                    phase = "claim"
                    val claim = """{"type":"claim","server_id":"${server.id}","invite_id":"$id","secret":"$secret","name":"AndroidProbe"}"""
                    check(channel.line(claim).getString("type") == "claimed")
                    phase = "approval"
                    val poll = """{"type":"poll"}"""
                    var reply = channel.line(poll)
                    var budget = 24
                    while (reply.getString("type") == "pending" && --budget > 0) reply = channel.line(poll)
                    check(reply.getString("type") == "paired" && reply.getBoolean("stored") && reply.length() == 4)
                    val account = identifier(reply.getString("account_id"))
                    val session = identifier(reply.getString("session_id"))
                    var accepted = false
                    pair.acceptStored(mapOf("id" to pair.id, "accountId" to account.toString(),
                        "sessionId" to session.toString())) { accepted = it }
                    check(accepted)
                    ConnectSessionBinding(server, account, session)
                }
            } finally { pair.close() }
            try {
                phase = "activation"
                val client = ConnectSessionTls(binding, entry.privateKey, leaf, store)
                try {
                    Wire(port, client::receive, client::write).use { active ->
                        active.open(client.open())
                        phase = "me"
                        val owner = active.me()
                        check(owner == binding.accountId)
                        phase = "remember"
                        val fields = mapOf("serverId" to server.id.toString(), "serverCertSha256" to server.serverCertSha256,
                            "accountId" to owner.toString(), "sessionId" to binding.sessionId.toString(),
                            "deviceFingerprint" to device, "directOrigin" to "https://probe.invalid", "remote" to false)
                        check(store.remember(fields, ConnectIdentity::verify))
                        check(openConnectSessionStore(targetContext).restore(ConnectIdentity::verify) == fields)
                        phase = "revoke"
                        val ids = ByteBuffer.allocate(32)
                        for (value in listOf(owner, binding.sessionId)) ids.putLong(value.mostSignificantBits).putLong(value.leastSignificantBits)
                        control.send(ids.array())
                        check(control.take(2).decodeToString() == "OK")
                    }
                } finally { client.close() }
            } finally {
                store.clear(binding)
                check(store.restore(ConnectIdentity::verify) == null && !store.isIntact(binding))
            }
        }
    }
}
