package net.tinyrack.unum

import java.nio.ByteBuffer
import java.security.PrivateKey
import java.security.cert.X509Certificate
import java.util.Base64
import java.util.UUID

private const val ID = "[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}"
internal fun identifier(value: Any?): UUID {
    require(value is String && Regex(ID).matches(value))
    return UUID.fromString(value)
}

internal fun Map<*, *>.serverScope() = ConnectSessionServer(
    identifier(get("serverId")), get("serverCertSha256") as String
)

internal fun ConnectSessionStore.forget(method: String, args: Map<*, *>) {
    val field = when (method) {
        "forgetDevice" -> "sessionId"
        "forgetUser" -> "accountId"
        else -> error("Unknown operation")
    }
    require(args.keys == setOf("serverId", "serverCertSha256", field))
    val server = args.serverScope()
    val id = identifier(args[field])
    if (field == "sessionId") forgetDevice(server, id) else forgetUser(server, id)
}

// Canonical Dart claim/poll and Rust serde frames only. No raw TLS escape hatch.
internal class ConnectPairTls(
    private val server: ConnectSessionServer, key: PrivateKey, leaf: X509Certificate,
    private val store: () -> ConnectSessionStore,
) : ConnectTransport {
    override val id = UUID.randomUUID().toString()
    private val tls = ConnectTls(key, leaf, Base64.getUrlDecoder().decode(server.serverCertSha256))
    private enum class Phase { CLAIM, CLAIM_REPLY, POLL, POLL_REPLY, DONE }
    private var phase = Phase.CLAIM
    private val frame = ByteArray(4096)
    private var used = 0
    private var staged: ConnectSessionBinding? = null
    private var closed = false

    private companion object {
        val claim = Regex("""\{"type":"claim","server_id":"($ID)","invite_id":"$ID","secret":"[A-Za-z0-9_-]{43}","name":"(?:[^"\\\p{Cc}]|\\["\\]){1,80}"\}""")
        const val POLL = "{\"type\":\"poll\"}\n"
        const val CLAIMED = "{\"type\":\"claimed\"}\n"
        const val PENDING = "{\"type\":\"pending\"}\n"
        const val ERROR = "{\"type\":\"error\"}\n"
    }

    override fun open() = tls.open()

    // Serialize detach cleanup with the entire receive, including a slow save.
    @Synchronized
    override fun close() {
        closed = true
        frame.fill(0)
        staged?.let { store().discard(it) }
        staged = null
    }

    @Synchronized
    fun acceptStored(args: Map<*, *>, acknowledge: (Boolean) -> Unit) {
        check(!closed)
        require(args.keys == setOf("id", "sessionId", "accountId"))
        require(args["id"] == id)
        val binding = checkNotNull(staged)
        require(identifier(args["sessionId"]) == binding.sessionId &&
            identifier(args["accountId"]) == binding.accountId)
        store().accept(binding, tls.authenticatedDevice(server), acknowledge)
        staged = null
    }

    @Synchronized
    override fun receive(data: ByteArray): Map<String, Any> {
        check(!closed)
        return sanitize(tls.receive(data))
    }

    @Synchronized
    override fun write(data: ByteArray): Map<String, Any> {
        check(!closed)
        require(data.size in 1..frame.size && data.last() == 10.toByte())
        val next = when (phase) {
            Phase.CLAIM -> {
                val request = data.decodeToString(0, data.size - 1, throwOnInvalidSequence = true)
                require(claim.matchEntire(request)?.groupValues?.get(1) == server.id.toString())
                Phase.CLAIM_REPLY
            }
            Phase.POLL -> {
                require(data.contentEquals(POLL.toByteArray()))
                Phase.POLL_REPLY
            }
            else -> error("Unexpected write")
        }
        return sanitize(tls.write(data)).also { phase = next }
    }

    private fun sanitize(step: Map<String, Any>): Map<String, Any> {
        val bytes = step["plaintext"] as ByteArray
        if (bytes.isEmpty()) return step
        try {
            check(step["ready"] == true && (phase == Phase.CLAIM_REPLY || phase == Phase.POLL_REPLY))
            require(used + bytes.size <= frame.size)
            bytes.copyInto(frame, used)
            used += bytes.size
            val lf = bytes.indexOf(10)
            if (lf < 0) {
                require(used < frame.size)
                return step + ("plaintext" to ByteArray(0))
            }
            require(lf == bytes.lastIndex)
            return step + ("plaintext" to reply().toByteArray())
        } finally {
            bytes.fill(0)
            if (used > 0 && frame[used - 1] == 10.toByte()) {
                frame.fill(0)
                used = 0
            }
        }
    }

    private fun reply(): String {
        val previous = phase
        phase = Phase.DONE
        if (used <= 32) {
            val line = frame.decodeToString(0, used)
            if (line == ERROR) return ERROR
            require(line == if (previous == Phase.CLAIM_REPLY) CLAIMED else PENDING)
            phase = Phase.POLL
            return line
        }
        require(previous == Phase.POLL_REPLY)
        // Parse the canonical bytes directly; never stringify a credential or the frame.
        var offset = 0
        fun take(literal: String): Boolean {
            if (offset + literal.length > used || literal.indices.any {
                    frame[offset + it].toInt() != literal[it].code
                }) return false
            offset += literal.length
            return true
        }
        fun expect(literal: String) = require(take(literal))
        fun uuid(): UUID {
            require(offset + 36 <= used)
            val value = identifier(frame.decodeToString(offset, offset + 36))
            offset += 36
            return value
        }
        val secrets = mutableMapOf<ConnectPart, ByteArray>()
        fun credential(part: ConnectPart) {
            val bytes = ByteArray(part.length)
            secrets[part] = bytes
            if (part != ConnectPart.SESSION) {
                val id = uuid()
                ByteBuffer.wrap(bytes).putLong(id.mostSignificantBits).putLong(id.leastSignificantBits)
                expect("\",\"refresh\":\"")
            }
            require(offset + 64 <= used)
            frame.copyInto(bytes, bytes.size - 64, offset, offset + 64)
            offset += 64
        }
        try {
            expect("{\"type\":\"paired\",\"session_id\":\"")
            val session = uuid()
            expect("\",\"account_id\":\"")
            val binding = ConnectSessionBinding(server, uuid(), session)
            expect("\",\"token\":\"")
            credential(ConnectPart.SESSION)
            expect("\"")
            if (take(",\"remote\":{\"device_id\":\"")) {
                credential(ConnectPart.REMOTE)
                expect("\"}")
            }
            if (take(",\"push\":{\"device_id\":\"")) {
                credential(ConnectPart.PUSH)
                expect("\",\"key\":\"")
                require(offset + 43 <= used)
                val encoded = frame.copyOfRange(offset, offset + 43)
                try {
                    val key = Base64.getUrlDecoder().decode(encoded)
                    secrets[ConnectPart.PUSH_KEY] = key
                    val canonical = Base64.getUrlEncoder().withoutPadding().encode(key)
                    try { require(key.size == 32 && canonical.contentEquals(encoded)) }
                    finally { canonical.fill(0) }
                } finally { encoded.fill(0) }
                offset += 43
                expect("\"}")
            }
            if (ConnectPart.REMOTE in secrets || ConnectPart.PUSH in secrets) {
                expect(",\"relay_origin\":\"")
                val start = offset
                while (offset < used && frame[offset].toInt() in 33..126 && frame[offset] != 34.toByte()) offset++
                require(offset - start in 1..ConnectPart.ORIGIN.length)
                secrets[ConnectPart.ORIGIN] = ByteArray(ConnectPart.ORIGIN.length).also {
                    frame.copyInto(it, 0, start, offset)
                }
                expect("\"")
            }
            if (take(",\"direct_origin\":\"")) {
                val start = offset
                while (offset < used && frame[offset].toInt() in 33..126 && frame[offset] != 34.toByte()) offset++
                require(offset - start in 1..270)
                secrets[ConnectPart.DIRECT] = ByteArray(ConnectPart.DIRECT.length).also {
                    frame.copyInto(it, 0, start, offset)
                }
                expect("\"")
            }
            expect("}\n")
            require(offset == used)
            store().stage(binding, secrets)
            staged = binding
            return """{"type":"paired","session_id":"${binding.sessionId}","account_id":"${binding.accountId}","stored":true}""" + "\n"
        } finally {
            secrets.values.forEach { it.fill(0) }
        }
    }
}
