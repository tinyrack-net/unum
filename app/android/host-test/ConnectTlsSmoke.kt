@file:Suppress("DEPRECATION")
package net.tinyrack.unum

import java.io.ByteArrayOutputStream
import java.math.BigInteger
import java.nio.ByteBuffer
import java.security.KeyPairGenerator
import java.security.KeyStore
import java.security.MessageDigest
import java.util.Date
import java.util.UUID
import java.util.Base64
import java.nio.file.Files
import javax.net.ssl.*
import javax.net.ssl.SSLEngineResult.HandshakeStatus.*
import javax.security.auth.x500.X500Principal
import org.bouncycastle.x509.X509V3CertificateGenerator

// Standalone JVM smoke test. Compile both smoke tests with ConnectTls.kt,
// ConnectPairTls.kt, ConnectRelay.kt, ConnectSessionTls.kt, ConnectSessionStore.kt and Gradle's bcprov
// jar (only for disposable in-memory fixtures). No Android or network access.
private class Fixture(name: String) {
    val pair = KeyPairGenerator.getInstance("EC").apply { initialize(256) }.generateKeyPair()
    val cert = X509V3CertificateGenerator().apply {
        setSerialNumber(BigInteger.ONE)
        setIssuerDN(X500Principal("CN=$name"))
        setSubjectDN(X500Principal("CN=$name"))
        setNotBefore(Date(System.currentTimeMillis() - 60000))
        setNotAfter(Date(System.currentTimeMillis() + 60000))
        setPublicKey(pair.public)
        setSignatureAlgorithm("SHA256withECDSA")
    }.generate(pair.private)
    val pin = MessageDigest.getInstance("SHA-256").digest(cert.encoded)
}

private fun SSLEngine.encrypt(data: ByteArray): ByteArray {
    val wire = ByteBuffer.allocate(32768)
    check(wrap(ByteBuffer.wrap(data), wire).bytesConsumed() == data.size)
    return wire.array().copyOf(wire.position())
}

private fun exchange(device: Fixture, server: Fixture, pin: ByteArray, requestCert: Boolean, pairing: ConnectPairTls? = null,
                     session: ConnectSessionTls? = null, expected: ByteArray? = null,
                     replies: List<String> = listOf("UCO1"),
                     flushAfter: Int = 0,
                     traffic: ((ConnectSessionTls, SSLEngine, ByteArray) -> Unit)? = null,
                     test: ((ConnectPairTls, (String) -> String) -> Unit)? = null) {
    val store = KeyStore.getInstance("PKCS12").apply {
        load(null)
        setKeyEntry("server", server.pair.private, charArrayOf(), arrayOf(server.cert))
        setCertificateEntry("device", device.cert)
    }
    val keys = KeyManagerFactory.getInstance("SunX509").apply { init(store, charArrayOf()) }
    val trust = TrustManagerFactory.getInstance("PKIX").apply { init(store) }
    val peer = SSLContext.getInstance("TLSv1.3").apply {
        init(keys.keyManagers, trust.trustManagers, null)
    }.createSSLEngine().apply {
        useClientMode = false
        needClientAuth = requestCert
        beginHandshake()
    }
    val client = ConnectTls(device.pair.private, device.cert, pin)
    val transport = pairing ?: session
    var state = transport?.open() ?: client.open()
    check(state["ready"] == false && device.cert.encoded.contentEquals(state["certificate"] as ByteArray))
    if (session != null) check(runCatching { session.write(byteArrayOf(1)) }.isFailure)
    check(runCatching { client.write(byteArrayOf(1)) }.isFailure)
    val input = ByteBuffer.allocate(131072).put(state["outbound"] as ByteArray)
    val output = ByteBuffer.allocate(131072)
    val clear = ByteBuffer.allocate(131072)
    var steps = 0
    while (peer.handshakeStatus != NOT_HANDSHAKING) {
        check(++steps < 100)
        when (peer.handshakeStatus) {
            NEED_TASK -> peer.delegatedTask.run()
            NEED_WRAP -> peer.wrap(ByteBuffer.allocate(0), output)
            NEED_UNWRAP -> {
                if (output.position() != 0) {
                    for (chunk in output.array().take(output.position()).chunked(37)) {
                        state = transport?.receive(chunk.toByteArray()) ?: client.receive(chunk.toByteArray())
                        if (session != null) {
                            check(state["ready"] == false && (state["plaintext"] as ByteArray).isEmpty())
                            check(!(state["outbound"] as ByteArray).decodeToString().contains("a".repeat(64)))
                        }
                        input.put(state["outbound"] as ByteArray)
                    }
                    output.clear()
                }
                input.flip()
                check(peer.unwrap(input, clear).status == SSLEngineResult.Status.OK)
                input.compact()
            }
            else -> error("unexpected state")
        }
    }
    check(peer.session.peerCertificates.single() == device.cert)
    if (session != null) {
        check(clear.position() == 0 && input.position() > 0)
        input.flip()
        while (input.hasRemaining()) check(peer.unwrap(input, clear).bytesConsumed() > 0)
        check(clear.position() == 116 && clear.array().copyOf(116).contentEquals(expected))
        check(runCatching { session.write(byteArrayOf(1)) }.isFailure)
        check(runCatching { session.changeSessionPush(true) }.isFailure)
        var delivered = ByteArray(0)
        fun receive(wire: ByteArray): Boolean {
            val result = session.receive(wire)
            check(result.keys == setOf("ready", "plaintext", "outbound"))
            delivered = result["plaintext"] as ByteArray
            check((result["outbound"] as ByteArray).isEmpty())
            if (result["ready"] != true || traffic == null) check(delivered.isEmpty())
            return result["ready"] as Boolean
        }
        check(!receive(output.array().copyOf(output.position()))) // post-handshake tickets
        output.clear()
        for ((index, reply) in replies.withIndex()) {
            val bytes = reply.toByteArray()
            check(peer.wrap(ByteBuffer.wrap(bytes), output).bytesConsumed() == bytes.size)
            if (flushAfter and (1 shl index) != 0) {
                check(!receive(output.array().copyOf(output.position())))
                output.clear()
            }
        }
        val wire = output.array().copyOf(output.position())
        check(!receive(wire.copyOfRange(0, 3))) // fragmented TLS transport
        val result = runCatching { receive(wire.copyOfRange(3, wire.size)) }
        val frame = replies.joinToString("")
        if (traffic != null) {
            check(result.getOrThrow())
            traffic(session, peer, delivered)
        } else if (frame.length < 4) {
            check(!result.getOrThrow())
            session.close() // timeout/transport shutdown discards the partial reply
        } else when (frame) {
            "UCO1" -> {
                check(result.getOrThrow())
                output.clear()
                peer.wrap(ByteBuffer.wrap("UCO1".toByteArray()), output)
                check(runCatching { receive(output.array().copyOf(output.position())) }.isFailure)
            }
            "UCR1" -> check(result.exceptionOrNull() is SessionRejected)
            "UCE1" -> check(result.exceptionOrNull() is SessionUnavailable)
            else -> check(result.exceptionOrNull() is IllegalStateException)
        }
        check(runCatching { session.receive(byteArrayOf(1)) }.isFailure)
        check(runCatching { session.write(byteArrayOf(1)) }.isFailure)
        check(runCatching { session.changeSessionPush(true) }.isFailure)
        return
    }
    check(state["ready"] == true)
    if (pairing != null) {
        checkNotNull(test)(pairing) { line ->
            val bytes = ByteBuffer.wrap(line.toByteArray())
            check(peer.wrap(bytes, output).bytesConsumed() > 0 && !bytes.hasRemaining())
            val result = pairing.receive(output.array().copyOf(output.position()))
            output.clear()
            (result["plaintext"] as ByteArray).decodeToString()
        }
        return
    }
    val payload = ByteArray(60000) { it.toByte() }
    input.put(client.write(payload)["outbound"] as ByteArray).flip()
    while (input.hasRemaining()) check(peer.unwrap(input, clear).bytesConsumed() > 0)
    check(clear.array().copyOf(clear.position()).contentEquals(payload))
    clear.flip()
    while (clear.hasRemaining()) check(peer.wrap(clear, output).bytesConsumed() > 0)
    val wire = output.array().copyOf(output.position())
    val received = ByteArrayOutputStream()
    for (chunk in listOf(wire.copyOfRange(0, 3), wire.copyOfRange(3, wire.size))) {
        received.write(client.receive(chunk)["plaintext"] as ByteArray)
    }
    check(received.toByteArray().contentEquals(payload))
}

fun main() {
    val device = Fixture("device")
    val server = Fixture("server")
    registration(device, server)
    exchange(device, server, server.pin, true)
    check(runCatching { exchange(device, server, device.pin, true) }.exceptionOrNull() is SSLHandshakeException)
    check(runCatching { exchange(device, server, server.pin, false) }.exceptionOrNull()?.message == "Missing device authentication")
    println("PASS TLS 1.3 mTLS, split/coalesced records, bidirectional 60KB, wrong pin, missing client auth")
}

private fun registration(device: Fixture, peer: Fixture) {
    val root = Files.createTempDirectory("pair-test").toFile()
    try {
        val keys = FakeKeys()
        val store = ConnectSessionStore(root, keys)
        val pin = Base64.getUrlEncoder().withoutPadding().encodeToString(peer.pin)
        val server = ConnectSessionServer(UUID.randomUUID(), pin)
        val scope = mapOf("serverId" to server.id.toString(), "serverCertSha256" to pin)
        val account = UUID.randomUUID()
        val session = UUID.randomUUID()
        val binding = ConnectSessionBinding(server, account, session)
        val token = "a".repeat(64)
        val reply = """{"type":"paired","session_id":"$session","account_id":"$account","token":"$token"}""" + "\n"
        val poll = "{\"type\":\"poll\"}\n".toByteArray()
        fun claim(id: UUID) = ("""{"type":"claim","server_id":"$id","invite_id":"${UUID.randomUUID()}","secret":"${"A".repeat(43)}","name":"Phone"}""" + "\n").toByteArray()
        fun run(test: (ConnectPairTls, (String) -> String) -> Unit) {
            val pair = ConnectPairTls(server, device.pair.private, device.cert) { store }
            exchange(device, peer, peer.pin, true, pair, test = test)
        }
        run { pair, send ->
            check(runCatching { pair.write(reply.toByteArray()) }.isFailure)
            check(runCatching { pair.write(claim(UUID.randomUUID())) }.isFailure)
            pair.write(claim(server.id))
            check(runCatching { send(reply) }.isFailure)
        }
        check(keys.entries.isEmpty())
        val args = scope + mapOf("accountId" to account.toString(), "sessionId" to session.toString())
        var permitted = true
        fun reconnect(identity: Fixture = device, target: ConnectSessionBinding = args.sessionBinding()) =
            ConnectSessionTls(target, identity.pair.private, identity.cert, ConnectSessionStore(root, keys)) { permitted }
        for (extra in listOf("url", "create", "data", "token")) {
            check(runCatching { (args + (extra to "invalid")).sessionBinding() }.isFailure)
        }
        fun approval(pair: ConnectPairTls) = mapOf(
            "id" to pair.id, "sessionId" to session.toString(), "accountId" to account.toString()
        )
        fun accept(pair: ConnectPairTls) {
            var accepted = false
            pair.acceptStored(approval(pair)) { accepted = it }
            check(accepted)
        }
        fun register(line: String, finish: (ConnectPairTls) -> Unit = ::accept) = run { pair, send ->
            try {
                pair.write(claim(server.id))
                check(send("{\"type\":\"claimed\"}\n") == "{\"type\":\"claimed\"}\n")
                pair.write(poll)
                check(send("{\"type\":\"pending\"}\n") == "{\"type\":\"pending\"}\n")
                pair.write(poll)
                check(send(line.dropLast(8)).isEmpty())
                val receipt = send(line.takeLast(8))
                check(receipt == """{"type":"paired","session_id":"$session","account_id":"$account","stored":true}""" + "\n")
                finish(pair)
            } finally {
                pair.close()
            }
        }
        check(runCatching { register(reply.replace("account_id", "session_id")) }.isFailure)
        check(keys.entries.isEmpty())
        val refresh = "b".repeat(64)
        val rawKey = ByteArray(32) { 42 }
        val encoded = Base64.getUrlEncoder().withoutPadding().encodeToString(rawKey)
        val remoteId = UUID.randomUUID()
        val remote = ""","remote":{"device_id":"$remoteId","refresh":"$refresh"}"""
        val push = ""","push":{"device_id":"${UUID.randomUUID()}","refresh":"$refresh","key":"$encoded"}"""
        fun extended(fields: String) = reply.dropLast(2) + fields + "}\n"
        val origin = "https://relay.example:8443"
        val bound = ""","relay_origin":"$origin""""
        val both = extended(remote + push + bound)
        val direct = "https://direct.example:9443"
        val route = ""","direct_origin":"$direct""""
        for (bad in listOf(route + route, route + remote + bound, route.replace(direct, "$direct/"),
                route.replace("https:", "http:"), route.replace(":9443", ":443"))) {
            check(runCatching { register(extended(bad)) }.isFailure)
        }
        for (wrong in listOf("http://relay.example", "$origin/", "$origin#", "$origin?", "$origin@evil.example",
            "https://EXAMPLE.org", "https://relay.example:443", "https://1.1", "https://a:0")) {
            check(runCatching { register(both.replace(origin, wrong)) }.isFailure)
        }
        check(runCatching { register(extended(remote)) }.isFailure)
        for (invalid in listOf(push + remote, remote + remote, push + push,
            remote.replace(remoteId.toString(), UUID(0, 0).toString()),
            push.replace(refresh, refresh.uppercase()), remote.replace(refresh, refresh.drop(1)),
            push.replace(encoded, "$encoded="), push.replace(encoded, encoded.dropLast(1) + "p"),
            push.replace(encoded, encoded.dropLast(1)), push.replace("key", "unknown"))) {
            check(runCatching { register(extended(invalid + bound)) }.isFailure && keys.entries.isEmpty())
        }
        keys.failCreate = ConnectPart.PUSH_KEY.alias(binding.name)
        check(runCatching { register(both) }.isFailure && keys.entries.isEmpty())
        keys.failCreate = null
        register(both) { pair ->
            check(runCatching { pair.acceptStored(approval(pair)) { error("detached") } }.isFailure)
        }
        check(keys.entries.isEmpty())
        register(both) { stale ->
            store.forgetDevice(server, session)
            register(both) { }
            check(keys.entries.isEmpty())
            register(both)
            check(runCatching { accept(stale) }.isFailure)
        }
        check(keys.entries.values.toSet().size == 5 && store.isIntact(binding))
        val bundle = root.listFiles()!!.single().resolve(binding.name)
        val bytes = bundle.readBytes()
        check(listOf(origin, refresh, token, encoded, rawKey.decodeToString()).none { bytes.decodeToString().contains(it) })
        reconnect().close()
        for (index in listOf(92, 200, 308, 368)) {
            bundle.writeBytes(bytes.clone().apply { this[index] = this[index].inc() })
            check(!store.isIntact(binding) && runCatching { reconnect() }.isFailure)
        }
        bundle.writeBytes(bytes)
        val short = "c".repeat(64)
        val now = System.currentTimeMillis() / 1000
        val valid = """{"credentialId":"${UUID.randomUUID()}","bearer":"$short","expiresAt":${now + 110}}"""
        fun attempt(body: String, status: Int = 201, fingerprint: ByteArray = device.pin,
                    upgrade: Int = 101, target: ConnectSessionBinding = binding): Int {
            val sent = mutableListOf<ByteArrayOutputStream>()
            val result = runCatching {
                store.openRelay(target, fingerprint, {}) { uri ->
                    check(uri.toString() == origin)
                    val out = ByteArrayOutputStream()
                    sent.add(out)
                    val input = object : java.io.InputStream() {
                        val data by lazy {
                            val headers = if (sent.size == 1) {
                                "HTTP/1.1 $status Created\r\nContent-Length: ${body.length}\r\nLocation: https://never.example\r\n\r\n$body"
                            } else {
                                val key = out.toString().substringAfter("Sec-WebSocket-Key: ").substringBefore("\r\n")
                                val digest = MessageDigest.getInstance("SHA-1").digest((key + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11").toByteArray())
                                val accept = Base64.getEncoder().encodeToString(digest)
                                "HTTP/1.1 $upgrade Switching Protocols\r\nConnection: Upgrade\r\nUpgrade: websocket\r\nSec-WebSocket-Accept: $accept\r\n\r\n"
                            }
                            (headers.toByteArray() + byteArrayOf(2,1,7, -119,0, -128,1,8, -120,0)).inputStream()
                        }
                        override fun read() = data.read()
                    }
                    RelayWire(java.io.DataInputStream(input), out) {}
                }
            }
            if (sent.isNotEmpty()) {
                val post = sent.first().toString()
                check(post.startsWith("POST /v1/refresh/${server.id}/$remoteId/relay HTTP/1.1\r\nHost: relay.example:8443\r\n"))
                check(post.endsWith("Authorization: Bearer $refresh\r\n\r\n") && !post.contains(token))
            }
            if (sent.size == 2) {
                val get = sent.last().toString()
                check(get.startsWith("GET /v1/relay/${server.id}/$remoteId/device HTTP/1.1\r\nHost: relay.example:8443\r\n"))
                check(get.endsWith("Authorization: Bearer $short\r\n\r\n") && !get.contains(refresh))
            }
            if (body == valid && status == 201 && upgrade == 101 && fingerprint === device.pin && target === binding) {
                result.getOrThrow().use { socket ->
                    socket.write(ByteArray(65536))
                    check(socket.read()!!.single().toInt() == 7 && socket.read()!!.single().toInt() == 8)
                    check(socket.read() == null)
                }
            } else check(result.isFailure)
            return sent.size
        }
        check(attempt(valid) == 2 && attempt(valid, 307) == 1 && attempt(valid, upgrade = 302) == 2)
        check(attempt(valid, fingerprint = peer.pin) == 0)
        check(attempt(valid, target = ConnectSessionBinding(ConnectSessionServer(server.id,
            Base64.getUrlEncoder().withoutPadding().encodeToString(device.pin)), account, session)) == 0)
        for (wrong in listOf(valid.replace(short, refresh), valid.replace(short, "x"),
            valid.replace("${now + 110}", "$now"), valid.replace("${now + 110}", "${now + 500}"),
            valid.replace("bearer", "token"), valid.dropLast(1) + ",\"role\":\"server\"}")) check(attempt(wrong) == 1)
        println("PASS relay: fixed POST and device upgrade, pin/leaf, redirects, expiration, binary frames")
        keys.blocked = ConnectPart.REMOTE.alias(binding.name)
        check(runCatching { store.forgetUser(server, account) }.isFailure)
        check(keys.entries.keys.single() == keys.blocked && bundle.exists())
        keys.blocked = null
        store.forgetUser(server, account)
        for ((fields, count) in listOf(remote to 3, push to 4)) {
            register(extended(fields + bound))
            check(keys.entries.size == count && store.isIntact(binding))
            reconnect().close()
            store.forgetDevice(server, session)
            check(keys.entries.isEmpty() && !bundle.exists())
        }
        println("PASS delegated pairing: canonical fields, key isolation, integrity, cancellation, retry, revocation")
        val previous = ConnectSessionBinding(server, account, UUID.randomUUID())
        val sibling = ConnectSessionBinding(server, UUID.randomUUID(), session)
        store.save(previous, token.toByteArray())
        store.save(sibling, token.toByteArray())
        run { pair, send ->
            pair.write(claim(server.id))
            send("{\"type\":\"claimed\"}\n")
            pair.write(poll)
            check(send(reply.dropLast(8)).isEmpty())
            pair.close()
            check(runCatching { send(reply.takeLast(8)) }.isFailure)
        }
        register(reply) { pair ->
            check(store.isIntact(binding))
            check(runCatching { reconnect() }.isFailure)
            pair.close()
            pair.close()
            check(runCatching { accept(pair) }.isFailure)
        }
        check(!store.isIntact(binding))
        for (field in listOf("id", "sessionId", "accountId")) {
            register(reply) { pair ->
                var replied = false
                val wrong = approval(pair) + (field to UUID.randomUUID().toString())
                check(runCatching { pair.acceptStored(wrong) { replied = true } }.isFailure && !replied)
            }
            check(!store.isIntact(binding))
        }
        register(reply) { pair ->
            check(runCatching { pair.acceptStored(approval(pair)) { error("detached") } }.isFailure)
        }
        check(!store.isIntact(binding) && store.isIntact(previous) && store.isIntact(sibling))
        store.forgetDevice(server, previous.sessionId)
        store.forgetUser(server, sibling.accountId)
        register(reply) { stale ->
            store.forgetDevice(server, session)
            register(reply) { pair ->
                accept(pair)
                check(runCatching { accept(pair) }.isFailure)
            }
            check(runCatching { accept(stale) }.isFailure)
        }
        check(store.isIntact(binding))
        check(runCatching { reconnect(peer) }.isFailure)
        check(runCatching { reconnect(target = sibling) }.isFailure)
        check(runCatching { reconnect().apply { open(); open() } }.isFailure)
        val expected = "UCA1".toByteArray() + listOf(server.id, account, session).joinToString("") {
            it.toString().replace("-", "")
        }.chunked(2).map { it.toInt(16).toByte() }.toByteArray() + token.toByteArray()
        fun verifyReply(records: List<String>, flushAfter: Int = 0) {
            exchange(device, peer, peer.pin, true, session = reconnect(), expected = expected,
                replies = records, flushAfter = flushAfter)
            check(store.isIntact(binding))
        }
        val reference = args + mapOf("directOrigin" to null, "remote" to false,
            "deviceFingerprint" to Base64.getUrlEncoder().withoutPadding().encodeToString(device.pin))
        fun restore() = ConnectSessionStore(root, keys).restore { device.pin }
        check(restore() == null && runCatching { store.remember(reference) { device.pin } }.isFailure)
        verifyReply(listOf("UCO1"))
        check(restore() == null && store.remember(reference) { device.pin })
        check(restore() == reference && store.restore { peer.pin } == null && store.restore { error("missing") } == null)
        val current = root.listFiles()!!.single().resolve("current")
        val saved = current.readBytes()
        current.writeBytes(saved.clone().apply { this[lastIndex] = this[lastIndex].inc() })
        check(restore() == null)
        current.writeBytes(saved)
        check(runCatching { store.remember(reference + ("directOrigin" to direct)) { device.pin } }.isFailure)
        check(runCatching { store.remember(reference + ("remote" to true)) { device.pin } }.isFailure)
        check(runCatching { store.remember(reference - "directOrigin") { device.pin } }.isFailure)
        // Each gap is either inside a record, between coalesced records, or between receives.
        var cases = 0
        for (frame in listOf("UCO1", "UCR1", "UCE1")) {
            for (mask in 0 until 8) {
                val cuts = (1..3).filter { mask and (1 shl (it - 1)) != 0 }
                val records = (listOf(0) + cuts + 4).zipWithNext { a, b -> frame.substring(a, b) }
                for (flush in 0 until (1 shl cuts.size)) {
                    verifyReply(records, flush)
                    cases++
                }
            }
        }
        check(cases == 81)
        for (partial in listOf("U", "UC", "UCO", "UCR", "UCE", "XXX")) verifyReply(listOf(partial))
        for (bad in listOf("UCX1", "UCO1!", "UCR1!", "UCO1UCO1")) {
            verifyReply(listOf(bad))
            verifyReply(listOf(bad.take(2), bad.drop(2)), flushAfter = 1)
        }
        verifyReply(listOf("UCR1", "UCO1"))
        verifyReply(listOf(expected.decodeToString()))
        val app = "\u0008\u0000\u0000\u0000\u0001\u0000\u0000\u0000\u000cUCO1UCR1UCE1"
        fun active(parts: List<String>, flush: Int = 0,
                   test: (ConnectSessionTls, SSLEngine, ByteArray) -> Unit) =
            exchange(device, peer, peer.pin, true, session = reconnect(), expected = expected,
                replies = parts, flushAfter = flush, traffic = test)
        for (duplicate in listOf("UCO1", "UCR1", "UCE1", expected.decodeToString())) {
            verifyReply(listOf("UCO1$duplicate"))
            active(listOf("UCO1")) { transport, remote, first ->
                check(first.isEmpty())
                val failure = runCatching { transport.receive(remote.encrypt(duplicate.toByteArray())) }
                check(failure.exceptionOrNull() is IllegalStateException)
            }
        }
        for (cut in 0..4) {
            val parts = if (cut == 0) listOf("UCO1$app") else listOf("UCO1".take(cut), "UCO1".drop(cut) + app)
            active(parts, if (cut in 1..3) 1 else 0) { transport, remote, first ->
                check(first.contentEquals(app.toByteArray()))
                val bytes = app.toByteArray()
                val payload = ByteBuffer.allocate(16385).put(8).putInt(1).putInt(16376)
                    .put(ByteArray(16376) { it.toByte() }).array()
                val decoded = ByteBuffer.allocate(65536)
                for (chunk in listOf(payload.copyOf(1), payload.copyOfRange(1, payload.size))) {
                    val step = transport.write(chunk)
                    check(step["ready"] == true && (step["plaintext"] as ByteArray).isEmpty())
                    val encrypted = ByteBuffer.wrap(step["outbound"] as ByteArray)
                    while (encrypted.hasRemaining()) check(remote.unwrap(encrypted, decoded).bytesConsumed() > 0)
                }
                check(decoded.array().copyOf(decoded.position()).contentEquals(payload))
                for (chunk in listOf(bytes.copyOf(9), bytes.copyOfRange(9, bytes.size))) {
                    val encrypted = remote.encrypt(chunk)
                    val head = transport.receive(encrypted.copyOf(1))
                    check(head["ready"] == true && (head["plaintext"] as ByteArray).isEmpty())
                    val tail = transport.receive(encrypted.copyOfRange(1, encrypted.size))
                    check((tail["plaintext"] as ByteArray).contentEquals(chunk))
                }
                transport.close()
                transport.close()
            }
        }
        for (size in listOf(0, 16385)) active(listOf("UCO1")) { transport, _, _ ->
            check(runCatching { transport.write(ByteArray(size)) }.exceptionOrNull() is IllegalArgumentException)
        }
        for (size in listOf(0, 65537)) active(listOf("UCO1")) { transport, _, _ ->
            check(runCatching { transport.receive(ByteArray(size)) }.exceptionOrNull() is IllegalArgumentException)
        }
        active(listOf("UCO1")) { transport, remote, _ ->
            val encrypted = remote.encrypt(app.toByteArray()).also { it[it.lastIndex] = it.last().inc() }
            check(runCatching { transport.receive(encrypted) }.exceptionOrNull() is SSLException)
        }
        println("PASS approved-only APP traffic, coalesced first frame, body markers, limits, tamper, disposal")
        println("PASS $cases UCO1/UCR1/UCE1 record/receive combinations, partial close, invalid/duplicate rejection")
        check(runCatching { exchange(device, peer, peer.pin, false, session = reconnect()) }
            .exceptionOrNull()?.message == "Missing device authentication")
        check(runCatching { exchange(device, Fixture("wrong"), peer.pin, true, session = reconnect()) }
            .exceptionOrNull() is SSLHandshakeException)
        val file = root.listFiles()!!.single().resolve(binding.name)
        val original = file.readBytes()
        for (index in listOf(0, original.lastIndex)) {
            file.writeBytes(original.clone().apply { this[index] = this[index].inc() })
            check(runCatching { reconnect() }.isFailure)
        }
        file.writeBytes(original.copyOf(92)) // intact pre-receipt record
        check(store.isIntact(binding) && runCatching { reconnect() }.isFailure)
        file.writeBytes(original)
        val stale = reconnect()
        store.forgetDevice(server, session)
        register(reply)
        check(runCatching { exchange(device, peer, peer.pin, true, session = stale) }
            .exceptionOrNull()?.message == "Registration changed")
        println("PASS committed-only reconnect, mTLS, exact UCA1, no echo, one-shot auth, stale handle")
        println("PASS late reply, duplicate close, mismatched/duplicate acceptance, failed ack, reissue isolation")
        check(runCatching { register(reply) }.isFailure)
        check(store.isIntact(binding))
        check(!store.isIntact(ConnectSessionBinding(server, account, UUID.randomUUID())))
        check(!store.isIntact(ConnectSessionBinding(ConnectSessionServer(UUID.randomUUID(), pin), account, session)))
        val forget = scope + ("sessionId" to session.toString())
        check(runCatching { store.forget("forgetDevice", forget + ("url" to "invalid")) }.isFailure)
        store.forget("forgetDevice", forget)
        check(keys.entries.isEmpty())
        register(reply)
        check(restore() == null)
        store.clear(binding)
        register(extended(remote + push + bound + route))
        verifyReply(listOf("UCO1"))
        val full = reference + mapOf("directOrigin" to direct, "remote" to true)
        check(runCatching { store.remember(full + ("remote" to false)) { device.pin } }.isFailure)
        check(runCatching { store.remember(full + ("directOrigin" to origin)) { device.pin } }.isFailure)
        check(store.remember(full) { device.pin } && restore() == full)
        fun mux(tag: Int, payload: ByteArray, id: Int = -1) = ByteBuffer.allocate(9 + payload.size)
            .put(tag.toByte()).putInt(id).putInt(payload.size).put(payload).array()
        val pushId = UUID.randomUUID()
        val grant = ByteBuffer.allocate(112).putLong(pushId.mostSignificantBits).putLong(pushId.leastSignificantBits)
            .put(ByteArray(64) { 100 }).put(rawKey).array()
        val frame = mux(10, grant)
        fun request(transport: ConnectSessionTls, remote: SSLEngine, enabled: Boolean) {
            val step = transport.changeSessionPush(enabled)
            check(step.keys == setOf("ready", "plaintext", "outbound") && step["ready"] == true)
            check((step["plaintext"] as ByteArray).isEmpty())
            val wire = ByteBuffer.wrap(step["outbound"] as ByteArray)
            val clear = ByteBuffer.allocate(32768)
            while (wire.hasRemaining()) check(remote.unwrap(wire, clear).bytesConsumed() > 0)
            val command = if (enabled) "enable" else "disable"
            check(clear.array().copyOf(clear.position()).contentEquals(mux(9, command.toByteArray())))
        }
        fun usable() = ConnectSessionStore(root, keys).push({ device.pin }, full, configuring = true) { true } == true
        val accepted = file.readBytes()
        val savedCurrent = current.readBytes()
        active(listOf("UCO1")) { transport, peerTls, _ ->
            check(transport.changeSessionPush(true)["pushResult"] == "denied") // never overwrite
            check(usable())
            store.push({ device.pin }, full, configuring = true) { it.state = byteArrayOf(42) }
            permitted = false
            request(transport, peerTls, false)
            check(!usable() && !checkNotNull(file.parentFile).resolve("push-state").exists())
            check(keys.entries.keys.none { it.startsWith("unum.connect.push.") })
            check(transport.receive(peerTls.encrypt(mux(10, "disabled".toByteArray())))["pushResult"] == "disabled")
            check(transport.changeSessionPush(true)["pushResult"] == "denied")
            permitted = true
            for (status in listOf("denied", "unavailable")) {
                request(transport, peerTls, true)
                check(transport.receive(peerTls.encrypt(mux(10, status.toByteArray())))["pushResult"] == status)
                check(!usable())
            }
            transport.close()
        }
        check(restore() == full && attempt(valid) == 2)
        for (bad in listOf(mux(10, grant, 1), mux(10, grant.copyOf(111)), frame + frame,
            mux(10, "disabled".toByteArray()), mux(10, grant.clone().apply { this[16] = 65 }),
            mux(10, grant.clone().apply { this[6] = 0 }), mux(8, grant), mux(9, "enable".toByteArray()))) {
            active(listOf("UCO1")) { transport, peerTls, _ ->
                request(transport, peerTls, true)
                check(runCatching { transport.receive(peerTls.encrypt(bad)) }.isFailure)
                check(!usable() && restore() == full)
            }
        }
        active(listOf("UCO1")) { transport, peerTls, _ ->
            check(runCatching { transport.receive(peerTls.encrypt(frame.copyOf(1))) }.isFailure)
        }
        active(listOf("UCO1")) { transport, _, _ ->
            check(runCatching { transport.write(mux(9, "enable".toByteArray())) }.isFailure)
        }
        active(listOf("UCO1")) { transport, peerTls, _ ->
            request(transport, peerTls, true)
            permitted = false
            check(runCatching { transport.receive(peerTls.encrypt(frame)) }.isFailure)
            permitted = true
            check(!usable())
        }
        active(listOf("UCO1")) { transport, peerTls, _ ->
            request(transport, peerTls, true)
            store.disablePush()
            check(runCatching { transport.receive(peerTls.encrypt(frame)) }.isFailure)
            check(!usable())
        }
        active(listOf("UCO1")) { transport, peerTls, _ ->
            request(transport, peerTls, true)
            keys.failCreate = ConnectPart.PUSH_KEY.alias(binding.name + ".live")
            check(runCatching { transport.receive(peerTls.encrypt(frame)) }.isFailure)
            keys.failCreate = null
            check(!usable() && keys.entries.keys.none { it.endsWith(".live") })
        }
        active(listOf("UCO1")) { transport, peerTls, _ ->
            val opaque = mux(8, frame, 1)
            request(transport, peerTls, true)
            val stream = opaque + frame + app.toByteArray()
            val visible = ByteArrayOutputStream()
            var count = 0
            for (byte in stream) {
                val result = transport.receive(peerTls.encrypt(byteArrayOf(byte)))
                visible.write(result["plaintext"] as ByteArray)
                if ("pushResult" in result) {
                    check(result["pushResult"] == "enabled")
                    count++
                }
            }
            check(count == 1 && visible.toByteArray().contentEquals(opaque + app.toByteArray()))
            check(usable())
            check(store.push({ device.pin }, full, configuring = true) { access ->
                access.grant().use { check(it.device == pushId && it.origin == origin && it.refresh.all { b -> b.toInt() == 100 }) }
                access.withKey { check(it.encoded.contentEquals(rawKey)) }
                true
            } == true)
            check(restore() == full && attempt(valid) == 2)
            request(transport, peerTls, false)
            val result = transport.receive(peerTls.encrypt(opaque + mux(10, "disabled".toByteArray()) + opaque))
            check(result["pushResult"] == "disabled" && (result["plaintext"] as ByteArray).contentEquals(opaque + opaque))
            check(!usable() && file.readBytes().contentEquals(accepted) && current.readBytes().contentEquals(savedCurrent))
            transport.close()
        }
        active(listOf("UCO1")) { transport, peerTls, _ ->
            request(transport, peerTls, true)
            store.clear(binding)
            register(extended(remote + bound + route))
            verifyReply(listOf("UCO1"))
            check(store.remember(full) { device.pin })
            check(runCatching { transport.receive(peerTls.encrypt(frame)) }.isFailure)
            check(!usable() && restore() == full)
        }
        active(listOf("UCO1")) { transport, peerTls, _ ->
            request(transport, peerTls, true)
            val result = transport.receive(peerTls.encrypt(app.toByteArray() + frame + app.toByteArray()))
            check(result["pushResult"] == "enabled" && (result["plaintext"] as ByteArray).contentEquals((app + app).toByteArray()))
            check(usable() && restore() == full && attempt(valid) == 2)
            val sidecar = checkNotNull(file.parentFile).resolve("${binding.name}.push")
            val ciphertext = sidecar.readBytes()
            check(!ciphertext.decodeToString().contains("d".repeat(64)))
            sidecar.writeBytes(ciphertext.clone().apply { this[0] = this[0].inc() })
            check(runCatching { usable() }.isFailure && restore() == full && attempt(valid) == 2)
            sidecar.writeBytes(ciphertext)
            transport.close()
        }
        println("PASS native-only push: framing, authorization, stale receipt, key isolation, revocation, relay and restore")
        val late = ConnectSessionBinding(server, account, UUID.randomUUID())
        store.save(late, token.toByteArray())
        store.clear(late)
        check(restore() == full && !store.isIntact(late))
        store.clear(binding)
        check(restore() == null && keys.entries.isEmpty())
        register(extended(route))
        verifyReply(listOf("UCO1"))
        val local = reference + ("directOrigin" to direct)
        check(store.remember(local) { device.pin } && restore() == local)
        active(listOf("UCO1")) { transport, _, _ ->
            check(transport.changeSessionPush(true)["pushResult"] == "unavailable")
            transport.close()
        }
        val other = ConnectSessionBinding(server, UUID.randomUUID(), UUID.randomUUID())
        store.save(other, token.toByteArray())
        store.forget("forgetUser", scope + ("accountId" to account.toString()))
        check(!store.isIntact(binding) && store.isIntact(other))
        check(restore() == null && !current.exists())
        println("PASS approved reference, restart, pin, direct/remote binding, tamper, scoped logout, late clear")
        println("PASS pinned registration, redaction, injection, binding, device and user removal")
    } finally {
        root.deleteRecursively()
    }
}
