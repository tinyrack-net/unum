package net.tinyrack.unum

import java.io.ByteArrayOutputStream
import java.nio.ByteBuffer
import java.security.MessageDigest
import java.security.PrivateKey
import java.security.cert.X509Certificate
import java.util.Base64
import java.util.UUID

internal interface ConnectTransport {
    val id: String
    fun open(): Map<String, Any>
    fun receive(data: ByteArray): Map<String, Any>
    fun write(data: ByteArray): Map<String, Any>
    fun close()
}

internal fun Map<*, *>.sessionBinding(): ConnectSessionBinding {
    require(keys == setOf("serverId", "serverCertSha256", "accountId", "sessionId"))
    return ConnectSessionBinding(serverScope(), identifier(get("accountId")), identifier(get("sessionId")))
}

internal class SessionRejected : Exception()
internal class SessionUnavailable : Exception()

// Keep exactly one header and at most one bounded private reply. Ordinary
// payloads are opaque, including embedded bytes resembling control headers.
private class SessionMux {
    private val header = ByteBuffer.allocate(9)
    private var remaining = 0
    private var control: ByteArray? = null
    val boundary get() = header.position() == 0 && remaining == 0

    fun clear() {
        control?.fill(0)
        control = null
    }

    fun feed(bytes: ByteArray, start: Int, output: ByteArrayOutputStream?,
             expecting: Boolean, complete: (ByteArray) -> Unit) {
        var offset = start
        var allowed = expecting
        while (offset < bytes.size) {
            if (remaining == 0) {
                if (header.position() == 0) {
                    val tag = bytes[offset].toInt()
                    check(tag in 1..8 || (tag == 10 && allowed))
                }
                val count = minOf(header.remaining(), bytes.size - offset)
                header.put(bytes, offset, count)
                offset += count
                if (header.hasRemaining()) return
                val tag = header.get(0).toInt()
                val id = header.getInt(1)
                remaining = header.getInt(5)
                if (tag == 10) {
                    check(allowed && id == -1 && remaining in setOf(6, 8, 11, 112))
                    control = ByteArray(remaining)
                } else {
                    check(id != 0 && id != -1 && remaining in 0..65536)
                    check(remaining == 0 || (tag != 3 && tag != 4))
                    output?.write(header.array())
                }
                header.clear()
            }
            val count = minOf(remaining, bytes.size - offset)
            val payload = control
            if (payload == null) output?.write(bytes, offset, count)
            else bytes.copyInto(payload, payload.size - remaining, offset, offset + count)
            remaining -= count
            offset += count
            if (payload != null && remaining == 0) {
                allowed = false
                control = null
                complete(payload)
            }
        }
    }
}

// Only native authentication can open the application stream.
internal class ConnectSessionTls(
    val binding: ConnectSessionBinding, key: PrivateKey, leaf: X509Certificate,
    private val store: ConnectSessionStore,
    private val pushAllowed: () -> Boolean = { false },
) : ConnectTransport {
    override val id = UUID.randomUUID().toString()
    private val proof = store.confirmed(binding, MessageDigest.getInstance("SHA-256").digest(leaf.encoded))
    private val tls = ConnectTls(key, leaf, Base64.getUrlDecoder().decode(binding.server.serverCertSha256))
    private enum class Phase { NEW, HANDSHAKE, WAITING, APPROVED, CLOSED }
    private var phase = Phase.NEW
    private val reply = ByteArray(4)
    private var received = 0
    private val incoming = SessionMux()
    private val outgoing = SessionMux()
    private var change: Boolean? = null
    private val attempt = Any()

    @Synchronized
    override fun open(): Map<String, Any> {
        check(phase == Phase.NEW)
        val first = tls.open()
        check(first["ready"] == false)
        phase = Phase.HANDSHAKE
        return first
    }

    @Synchronized
    override fun receive(data: ByteArray): Map<String, Any> {
        val previous = phase
        check(previous != Phase.NEW && previous != Phase.CLOSED)
        phase = Phase.CLOSED // Any failure is terminal, including a failed credential lookup.
        require(data.size in 1..65536)
        val step = tls.receive(data)
        val bytes = step.getValue("plaintext") as ByteArray
        val application = ByteArrayOutputStream()
        var response: ByteArray? = null
        var pushResult: String? = null
        var outbound = step.getValue("outbound") as ByteArray
        try {
            phase = when {
                previous == Phase.APPROVED -> {
                    incoming.feed(bytes, 0, application, change != null) { response = it }
                    // Commit only after the whole step passed framing checks.
                    response?.let { pushResult = completeChange(it) }
                    Phase.APPROVED
                }
                bytes.isNotEmpty() -> {
                    check(previous == Phase.WAITING)
                    val count = minOf(bytes.size, reply.size - received)
                    bytes.copyInto(reply, received, 0, count)
                    received += count
                    when {
                        received < reply.size -> Phase.WAITING
                        reply.contentEquals("UCO1".toByteArray()) -> {
                            incoming.feed(bytes, count, application, false) { error("Unexpected control") }
                            store.approved(binding, proof)
                            Phase.APPROVED
                        }
                        count != bytes.size -> error("Unexpected data after session failure")
                        reply.contentEquals("UCR1".toByteArray()) -> throw SessionRejected()
                        reply.contentEquals("UCE1".toByteArray()) -> throw SessionUnavailable()
                        else -> error("Invalid session response")
                    }
                }
                previous == Phase.HANDSHAKE && step["ready"] == true -> {
                    // Keep the final handshake flight ahead of the encrypted UCA1.
                    val auth = store.authenticate(binding, proof, tls)
                    val wire = auth.getValue("outbound") as ByteArray
                    check(wire.isNotEmpty() && (auth["plaintext"] as ByteArray).isEmpty())
                    outbound += wire
                    Phase.WAITING
                }
                else -> previous
            }
        } finally {
            response?.fill(0)
            bytes.fill(0)
            if (phase == Phase.CLOSED) close()
            if (phase != Phase.WAITING) reply.fill(0)
        }
        return buildMap {
            put("ready", phase == Phase.APPROVED)
            put("outbound", outbound)
            put("plaintext", application.toByteArray())
            pushResult?.let { put("pushResult", it) }
        }
    }

    private fun completeChange(bytes: ByteArray): String {
        val enabled = checkNotNull(change)
        val result = when {
            bytes.contentEquals("denied".toByteArray()) -> "denied"
            bytes.contentEquals("unavailable".toByteArray()) -> "unavailable"
            !enabled && bytes.contentEquals("disabled".toByteArray()) -> "disabled"
            enabled && bytes.size == 112 && pushAllowed() -> "enabled"
            else -> error("Invalid push reply")
        }
        store.finishChange(binding, proof, tls.authenticatedDevice(binding.server), attempt,
            bytes.takeIf { result == "enabled" })
        change = null
        return result
    }

    @Synchronized
    fun changeSessionPush(enabled: Boolean): Map<String, Any> {
        check(phase == Phase.APPROVED && change == null && outgoing.boundary)
        val immediate = if (enabled && !pushAllowed()) "denied" else
            store.beginChange(binding, proof, tls.authenticatedDevice(binding.server), attempt, enabled)
        if (immediate != null) return mapOf("ready" to true, "outbound" to byteArrayOf(),
            "plaintext" to byteArrayOf(), "pushResult" to immediate)
        change = enabled
        val command = (if (enabled) "enable" else "disable").toByteArray()
        val frame = ByteBuffer.allocate(9 + command.size).put(9).putInt(-1).putInt(command.size).put(command)
        return protectedWrite(frame.array())
    }

    @Synchronized
    override fun write(data: ByteArray): Map<String, Any> {
        check(phase == Phase.APPROVED)
        phase = Phase.CLOSED
        require(data.size in 1..16384)
        outgoing.feed(data, 0, null, false) { error("Reserved control") }
        return protectedWrite(data)
    }

    private fun protectedWrite(data: ByteArray): Map<String, Any> {
        phase = Phase.CLOSED
        val step = tls.write(data)
        check((step["plaintext"] as ByteArray).isEmpty() && (step["outbound"] as ByteArray).isNotEmpty())
        phase = Phase.APPROVED
        return step
    }

    @Synchronized
    override fun close() {
        phase = Phase.CLOSED
        incoming.clear()
        if (change != null) store.cancelChange(binding, attempt)
        change = null
        reply.fill(0)
    }
}
