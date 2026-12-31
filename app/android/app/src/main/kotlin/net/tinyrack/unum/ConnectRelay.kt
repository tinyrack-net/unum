package net.tinyrack.unum

import java.io.Closeable
import java.io.DataInputStream
import java.io.OutputStream
import java.net.InetSocketAddress
import java.net.Socket
import java.net.URI
import java.security.MessageDigest
import java.security.SecureRandom
import java.util.Base64
import java.util.UUID
import java.util.concurrent.ScheduledThreadPoolExecutor
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean
import javax.net.ssl.SSLContext
import javax.net.ssl.SSLSocket

// Only canonical ASCII authorities. Never repair or resolve against another URL.
internal fun relayOrigin(padded: ByteArray): String {
    val value = padded.decodeToString(throwOnInvalidSequence = true).trimEnd('\u0000')
    val uri = URI(value)
    val host = requireNotNull(uri.host)
    val port = uri.port
    require(port == -1 || (port in 1..65535 && port != 443))
    require(value == "https://$host" + if (port == -1) "" else ":$port")
    require(host.length <= 253 && host.split('.').all {
        it.matches(Regex("[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?"))
    })
    if (host.substringAfterLast('.').matches(Regex("[0-9]+|0x[0-9a-f]*"))) {
        val parts = host.split('.')
        require(parts.size == 4 && parts.all { it.toIntOrNull() in 0..255 && it.toInt().toString() == it })
    }
    return value
}

// Dedicated HTTP/1.1 connections. No proxy, redirects, cookies, retries, client
// certificates, shared interceptors or authorization strings in request objects.
internal class RelayWire(val input: DataInputStream, val output: OutputStream, val closeWire: () -> Unit) : Closeable {
    override fun close() = closeWire()
}

private val deadlines = ScheduledThreadPoolExecutor(1) { task ->
    Thread(task, "Connect relay deadlines").apply { isDaemon = true }
}.apply { removeOnCancelPolicy = true }

internal fun dialRelay(origin: URI): RelayWire {
    val port = if (origin.port == -1) 443 else origin.port
    val raw = Socket(java.net.Proxy.NO_PROXY)
    val timeout = deadlines.schedule({ raw.close() }, 20, TimeUnit.SECONDS)
    try {
        raw.connect(InetSocketAddress(origin.host, port), 10000)
        val context = SSLContext.getInstance("TLS").apply { init(emptyArray(), null, null) }
        val tls = context.socketFactory.createSocket(raw, origin.host, port, true) as SSLSocket
        tls.soTimeout = 15000
        tls.sslParameters = tls.sslParameters.apply { endpointIdentificationAlgorithm = "HTTPS" }
        tls.startHandshake()
        return RelayWire(DataInputStream(tls.inputStream.buffered()), tls.outputStream) { raw.close() }
    } catch (e: Exception) {
        raw.close()
        throw e
    } finally { timeout.cancel(false) }
}

internal class HttpReply(private val input: DataInputStream, status: Int) {
    private var remaining = 16384
    private fun line(): String = buildString {
        while (true) {
            check(--remaining > 0)
            val c = input.readUnsignedByte()
            if (c == 13) {
                check(input.readUnsignedByte() == 10)
                break
            }
            check(c in 32..126 || c == 9)
            append(c.toChar())
        }
    }

    val headers = mutableMapOf<String, String>()
    init {
        check(line().startsWith("HTTP/1.1 $status "))
        while (true) {
            val field = line()
            if (field.isEmpty()) break
            val name = field.substringBefore(':').lowercase()
            check(':' in field && name.matches(Regex("[a-z0-9-]+")))
            if (name in setOf("content-length", "transfer-encoding", "content-encoding", "upgrade", "connection",
                    "sec-websocket-accept", "sec-websocket-extensions", "sec-websocket-protocol")) {
                check(headers.put(name, field.substringAfter(':').trim()) == null)
            }
        }
        check("content-encoding" !in headers)
    }

    fun credential(): ByteArray {
        val bytes = ByteArray(1024)
        try {
            val length = headers["content-length"]
            if (length != null) {
                check("transfer-encoding" !in headers)
                val size = length.toInt()
                check(size in 1..bytes.size)
                input.readFully(bytes, 0, size)
                return bytes.copyOf(size)
            }
            check(headers["transfer-encoding"].equals("chunked", true))
            var used = 0
            while (true) {
                val size = line().toInt(16)
                check(size in 0..bytes.size - used)
                if (size != 0) input.readFully(bytes, used, size)
                check(line().isEmpty())
                if (size == 0) return bytes.copyOf(used)
                used += size
            }
        } finally { bytes.fill(0) }
    }
}

private val random = SecureRandom()
private fun nonce(n: Int) = ByteArray(n).also(random::nextBytes)
private fun now() = System.currentTimeMillis() / 1000

private fun RelayWire.request(head: String, credential: ByteArray) {
    output.write((head + "Authorization: Bearer ").toByteArray())
    output.write(credential)
    output.write("\r\n\r\n".toByteArray())
    output.flush()
}

// Only the registry's canonical device-issue response. Keep the short bearer
// in mutable native memory, not in a String, error message or channel result.
internal fun parseCredential(body: ByteArray, refresh: ByteArray, clock: Long = now()): Long {
    val prefix = "{\"credentialId\":\""
    val middle = "\",\"bearer\":\""
    val start = prefix.length + 36 + middle.length
    val suffix = "\",\"expiresAt\":"
    check(body.size in (start + 64 + suffix.length + 2)..(start + 64 + suffix.length + 12))
    check(body.decodeToString(0, prefix.length) == prefix)
    identifier(body.decodeToString(prefix.length, prefix.length + 36))
    check(body.decodeToString(start - middle.length, start) == middle)
    check(body.decodeToString(start + 64, start + 64 + suffix.length) == suffix && body.last().toInt() == 125)
    val seconds = body.decodeToString(start + 64 + suffix.length, body.lastIndex)
    val expiry = seconds.toLong()
    check(seconds == expiry.toString() && expiry > clock && expiry <= clock + 120)
    check((0..63).all { body[start + it].toInt() in 48..57 || body[start + it].toInt() in 97..102 })
    body.copyInto(body, 0, start, start + 64)
    check((0..63).any { refresh[it] != body[it] })
    return expiry
}

internal class ConnectRelay private constructor(private val wire: RelayWire) : Closeable {
    val reading = AtomicBoolean()
    override fun close() = wire.close()

    companion object {
        fun open(origin: String, server: UUID, device: UUID, refresh: ByteArray,
                 current: () -> Unit, dial: (URI) -> RelayWire): ConnectRelay {
            val target = URI(origin)
            val host = " HTTP/1.1\r\nHost: ${target.rawAuthority}\r\n"
            val response = dial(target).use { connection ->
                val timeout = deadlines.schedule({ connection.close() }, 15, TimeUnit.SECONDS)
                try {
                    current()
                    connection.request("POST /v1/refresh/$server/$device/relay" + host +
                        "Connection: close\r\nContent-Length: 0\r\n", refresh)
                    HttpReply(connection.input, 201).credential()
                } finally { timeout.cancel(false) }
            }
            try {
                val expiry = parseCredential(response, refresh)
                refresh.fill(0)
                val wire = dial(target)
                val timeout = deadlines.schedule({ wire.close() }, 15, TimeUnit.SECONDS)
                try {
                    val key = Base64.getEncoder().encodeToString(nonce(16))
                    current()
                    check(expiry > now())
                    val short = response.copyOf(64)
                    try {
                        wire.request("GET /v1/relay/$server/$device/device" + host +
                            "Connection: Upgrade\r\nUpgrade: websocket\r\nSec-WebSocket-Version: 13\r\nSec-WebSocket-Key: $key\r\n", short)
                    } finally { short.fill(0) }
                    val headers = HttpReply(wire.input, 101).headers
                    val accept = MessageDigest.getInstance("SHA-1").digest((key + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11").toByteArray())
                    check(headers["connection"].equals("upgrade", true) && headers["upgrade"].equals("websocket", true))
                    check(headers["sec-websocket-accept"] == Base64.getEncoder().encodeToString(accept))
                    check(headers.keys.none { it in setOf("sec-websocket-extensions", "sec-websocket-protocol", "transfer-encoding", "content-length") })
                    current()
                    return ConnectRelay(wire)
                } catch (e: Exception) {
                    wire.close()
                    throw e
                } finally { timeout.cancel(false) }
            } finally { response.fill(0) }
        }
    }

    fun write(data: ByteArray) {
        require(data.size in 1..65536)
        send(2, data)
    }

    @Synchronized
    private fun send(opcode: Int, data: ByteArray) {
        val frame = java.nio.ByteBuffer.allocate(data.size + 14)
        frame.put((128 + opcode).toByte())
        when (data.size) {
            in 0..125 -> frame.put((128 + data.size).toByte())
            in 126..65535 -> frame.put(254.toByte()).putShort(data.size.toShort())
            else -> frame.put(255.toByte()).putLong(data.size.toLong())
        }
        val mask = nonce(4)
        frame.put(mask)
        data.forEachIndexed { i, b -> frame.put((b.toInt() xor mask[i % 4].toInt()).toByte()) }
        val timeout = deadlines.schedule({ wire.close() }, 15, TimeUnit.SECONDS)
        try {
            wire.output.write(frame.array(), 0, frame.position())
            wire.output.flush()
        } finally { timeout.cancel(false) }
    }

    private var fragmented = false

    fun read(): ByteArray? {
        val input = wire.input
        while (true) {
            val first = try { input.readUnsignedByte() } catch (_: java.net.SocketTimeoutException) { continue }
            check(first and 112 == 0)
            val opcode = first and 15
            val fin = first and 128 != 0
            val size = when (val n = input.readUnsignedByte()) {
                in 0..125 -> n
                126 -> input.readUnsignedShort().also { check(it >= 126) }
                127 -> input.readLong().also { check(it == 65536L) }.toInt()
                else -> error("Masked relay frame")
            }
            if (opcode >= 8) check(fin && size <= 125)
            val data = ByteArray(size).also { input.readFully(it) }
            when (opcode) {
                8 -> { check(size != 1); send(8, data); return null }
                9 -> send(10, data)
                10 -> Unit
                0, 2 -> {
                    check(fragmented == (opcode == 0))
                    fragmented = !fin
                    if (size > 0) return data
                }
                else -> error("Unexpected relay frame")
            }
        }
    }
}
