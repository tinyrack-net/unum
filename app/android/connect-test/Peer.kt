package net.tinyrack.unum

import java.nio.ByteBuffer
import java.security.KeyStore
import java.security.cert.X509Certificate
import javax.net.ssl.*
import javax.net.ssl.SSLEngineResult.HandshakeStatus.*

// Isolated peer: no system trust, network, client mocks or private key export.
internal class Peer(server: KeyStore.PrivateKeyEntry, private val device: X509Certificate,
                    private val client: ConnectTransport) {
    private val manager = run {
        // Only the ephemeral server alias is selectable, never the device identity.
        val delegate = object : X509ExtendedKeyManager() {
            override fun getPrivateKey(alias: String?) = server.privateKey.takeIf { alias == "peer" }
            override fun getCertificateChain(alias: String?) = arrayOf(server.certificate as X509Certificate).takeIf { alias == "peer" }
            override fun getServerAliases(type: String?, issuers: Array<out java.security.Principal>?) =
                arrayOf("peer").takeIf { type == "EC" }
            override fun chooseEngineServerAlias(type: String?, issuers: Array<out java.security.Principal>?, engine: SSLEngine?) =
                "peer".takeIf { type == "EC" }
            override fun chooseServerAlias(type: String?, issuers: Array<out java.security.Principal>?, socket: java.net.Socket?) = null
            override fun chooseClientAlias(types: Array<out String>?, issuers: Array<out java.security.Principal>?, socket: java.net.Socket?) = null
            override fun getClientAliases(type: String?, issuers: Array<out java.security.Principal>?) = null
        }
        delegate
    }
    private val trust = object : X509TrustManager {
        override fun getAcceptedIssuers() = arrayOf(device)
        override fun checkClientTrusted(chain: Array<out X509Certificate>, authType: String) {
            check(chain.single() == device)
            device.checkValidity()
            device.verify(device.publicKey)
        }
        override fun checkServerTrusted(chain: Array<out X509Certificate>, authType: String) = error("server only")
    }
    private val tls = SSLContext.getInstance("TLSv1.3").apply {
        init(arrayOf(manager), arrayOf(trust), null)
    }.createSSLEngine().apply {
        useClientMode = false
        enabledProtocols = arrayOf("TLSv1.3")
        needClientAuth = true
        beginHandshake()
    }
    private val wire = ByteBuffer.allocate(131072)
    private val clear = ByteBuffer.allocate(65536)
    private val output = ByteBuffer.allocate(65536)

    private fun fromClient(step: Map<String, Any>) {
        check((step["plaintext"] as ByteArray).isEmpty())
        wire.put(step["outbound"] as ByteArray)
    }

    private fun unwrap() {
        wire.flip()
        val result = tls.unwrap(wire, clear)
        check(result.status == SSLEngineResult.Status.OK && result.bytesConsumed() > 0)
        wire.compact()
    }

    private fun send(bytes: ByteArray): Map<String, Any> {
        output.clear()
        val result = tls.wrap(ByteBuffer.wrap(bytes), output)
        check(result.status == SSLEngineResult.Status.OK && result.bytesConsumed() == bytes.size)
        // Conscrypt can finish a server handshake with a zero-byte wrap.
        // Do not pass a synthetic empty network record to the client.
        if (output.position() == 0) {
            check(bytes.isEmpty() && tls.handshakeStatus != NEED_WRAP)
            return mapOf("outbound" to byteArrayOf(), "plaintext" to byteArrayOf())
        }
        return client.receive(output.array().copyOf(output.position()))
    }

    fun handshake(expected: ByteArray = byteArrayOf(), authDigest: ByteArray? = null) {
        val first = client.open()
        check(device.encoded.contentEquals(first["certificate"] as ByteArray))
        fromClient(first)
        var budget = 100
        while (tls.handshakeStatus != NOT_HANDSHAKING || wire.position() != 0) {
            check(--budget > 0)
            when (tls.handshakeStatus) {
                NEED_TASK -> tls.delegatedTask.run()
                NEED_WRAP -> fromClient(send(byteArrayOf()))
                NEED_UNWRAP, NOT_HANDSHAKING -> unwrap()
                else -> error("invalid peer state")
            }
        }
        check(tls.session.protocol == "TLSv1.3" && tls.session.peerCertificates.single() == device)
        if (authDigest == null) expect(expected) else {
            // Cold peer retains only a verifier for the complete original UCA1.
            check(clear.position() == 116)
            val hash = java.security.MessageDigest.getInstance("SHA-256")
            hash.update(clear.array(), 0, clear.position())
            check(java.security.MessageDigest.isEqual(hash.digest(), authDigest))
            clear.array().fill(0)
            clear.clear()
        }
    }

    private fun expect(bytes: ByteArray) {
        check(clear.position() == bytes.size && clear.array().copyOf(bytes.size).contentEquals(bytes))
        clear.array().fill(0)
        clear.clear()
    }

    fun request(line: String) {
        val bytes = line.toByteArray()
        fromClient(client.write(bytes))
        while (wire.position() > 0) unwrap()
        expect(bytes)
    }

    fun reply(line: String, expected: String = "", ready: Boolean = true) {
        val result = send(line.toByteArray())
        check(result["ready"] == ready && (result["outbound"] as ByteArray).isEmpty())
        check((result["plaintext"] as ByteArray).contentEquals(expected.toByteArray()))
    }
}
