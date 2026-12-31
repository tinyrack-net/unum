package net.tinyrack.unum

import java.io.ByteArrayOutputStream
import java.net.Socket
import java.nio.ByteBuffer
import java.security.MessageDigest
import java.util.Base64
import java.security.Principal
import java.security.PrivateKey
import java.security.cert.CertificateException
import java.security.cert.X509Certificate
import javax.net.ssl.SSLContext
import javax.net.ssl.SSLEngine
import javax.net.ssl.SSLEngineResult.HandshakeStatus
import javax.net.ssl.SSLEngineResult.Status
import javax.net.ssl.X509ExtendedKeyManager
import javax.net.ssl.X509TrustManager

// One identity and one fresh context per connection: no cross-server alias
// selection, cached sessions or resumption without a new CertificateRequest.
private class DeviceKey(private val key: PrivateKey, private val leaf: X509Certificate) : X509ExtendedKeyManager() {
    override fun getPrivateKey(alias: String?) = key.takeIf { alias == "device" }
    override fun getCertificateChain(alias: String?) = arrayOf(leaf).takeIf { alias == "device" }
    override fun getClientAliases(type: String?, issuers: Array<out Principal>?) =
        arrayOf("device").takeIf { type == "EC" }
    override fun chooseClientAlias(types: Array<out String>?, issuers: Array<out Principal>?, socket: Socket?) =
        "device".takeIf { types?.contains("EC") == true }
    override fun chooseEngineClientAlias(types: Array<out String>?, issuers: Array<out Principal>?, engine: SSLEngine?) =
        chooseClientAlias(types, issuers, null)
    override fun getServerAliases(type: String?, issuers: Array<out Principal>?) = null
    override fun chooseServerAlias(type: String?, issuers: Array<out Principal>?, socket: Socket?) = null
}

// The outer WS endpoint may be an unrelated relay. Only the invitation's
// exact leaf digest authenticates the inner server, never the relay or a CA.
private class ServerPin(private val pin: ByteArray) : X509TrustManager {
    override fun checkServerTrusted(chain: Array<out X509Certificate>, authType: String) {
        val leaf = chain.firstOrNull() ?: throw CertificateException()
        leaf.checkValidity()
        if (!MessageDigest.isEqual(pin, MessageDigest.getInstance("SHA-256").digest(leaf.encoded))) {
            throw CertificateException()
        }
    }
    override fun checkClientTrusted(chain: Array<out X509Certificate>, authType: String): Unit =
        throw CertificateException()
    override fun getAcceptedIssuers() = emptyArray<X509Certificate>()
}

internal class ConnectTls(key: PrivateKey, private val leaf: X509Certificate, pin: ByteArray) {
    private val engine = SSLContext.getInstance("TLSv1.3").apply {
        init(arrayOf(DeviceKey(key, leaf)), arrayOf(ServerPin(pin)), null)
    }.createSSLEngine().apply {
        useClientMode = true
        enabledProtocols = arrayOf("TLSv1.3")
        beginHandshake()
    }
    private val buffer = ByteBuffer.allocate(maxOf(32768, engine.session.packetBufferSize, engine.session.applicationBufferSize))
    private var pending = ByteArray(0)
    private var ready = false

    fun authenticatedDevice(server: ConnectSessionServer): ByteArray {
        check(ready && !engine.isInboundDone && !engine.isOutboundDone)
        check(engine.handshakeStatus == HandshakeStatus.NOT_HANDSHAKING)
        val session = engine.session
        check(session.protocol == "TLSv1.3" && session.localCertificates?.singleOrNull() == leaf)
        leaf.checkValidity()
        val peer = session.peerCertificates.first() as X509Certificate
        peer.checkValidity()
        val sha = MessageDigest.getInstance("SHA-256")
        check(MessageDigest.isEqual(sha.digest(peer.encoded), Base64.getUrlDecoder().decode(server.serverCertSha256)))
        return sha.digest(leaf.encoded)
    }

    fun open() = pump(ByteArray(0), false) + ("certificate" to leaf.encoded)
    fun receive(data: ByteArray) = pump(data, false)
    fun write(data: ByteArray): Map<String, Any> {
        check(ready)
        return pump(data, true)
    }

    // WS frame boundaries need not coincide with TLS records. Keep only an
    // incomplete last record and return all generated flights in wire order.
    private fun pump(data: ByteArray, writing: Boolean): Map<String, Any> {
        require(data.size <= 1024 * 1024)
        val network = ByteBuffer.wrap(if (writing) pending else pending + data)
        val app = ByteBuffer.wrap(if (writing) data else ByteArray(0))
        val outbound = ByteArrayOutputStream()
        val plaintext = ByteArrayOutputStream()
        while (true) {
            val before = engine.handshakeStatus
            val wrap = when (before) {
                HandshakeStatus.NEED_TASK -> {
                    checkNotNull(engine.delegatedTask).run()
                    continue
                }
                HandshakeStatus.NEED_WRAP -> true
                HandshakeStatus.NEED_UNWRAP -> if (network.hasRemaining()) false else break
                HandshakeStatus.NOT_HANDSHAKING -> when {
                    app.hasRemaining() -> true
                    network.hasRemaining() -> false
                    else -> break
                }
                else -> error("Unexpected handshake state")
            }
            buffer.clear()
            val result = if (wrap) engine.wrap(app, buffer) else engine.unwrap(network, buffer)
            if (result.status == Status.BUFFER_UNDERFLOW) {
                check(!wrap && result.bytesProduced() == 0)
                break
            }
            check(result.status == Status.OK)
            if (result.handshakeStatus == HandshakeStatus.FINISHED) {
                val session = engine.session
                check(session.protocol == "TLSv1.3")
                check(session.localCertificates?.singleOrNull() == leaf) { "Missing device authentication" }
                ready = true
            }
            if (buffer.position() > 0) {
                check(wrap || ready)
                val target = if (wrap) outbound else plaintext
                target.write(buffer.array(), 0, buffer.position())
                check(target.size() <= 2 * 1024 * 1024)
            }
            check(result.bytesConsumed() != 0 || result.bytesProduced() != 0 || before != engine.handshakeStatus)
        }
        check(!app.hasRemaining() && network.remaining() <= buffer.capacity())
        pending = ByteArray(network.remaining()).also { network.get(it) }
        return mapOf("ready" to ready, "outbound" to outbound.toByteArray(), "plaintext" to plaintext.toByteArray())
    }
}
