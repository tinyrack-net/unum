package net.tinyrack.unum.push

import java.nio.ByteBuffer
import java.util.UUID
import javax.crypto.spec.SecretKeySpec

internal fun uuid(value: Any?, v4: Boolean = true): UUID = UUID.fromString(value as String).also {
    require(it.toString() == value && (!v4 || (it.version() == 4 && it.variant() == 2)))
}

internal data class BrokerScope(val server: UUID, val account: UUID, val session: UUID) {
    companion object {
        fun parse(args: Map<*, *>, vararg extra: String): BrokerScope {
            require(args.keys == setOf("serverId", "accountId", "sessionId") + extra)
            return BrokerScope(uuid(args["serverId"]), uuid(args["accountId"], false), uuid(args["sessionId"]))
        }
    }
}

internal fun ByteBuffer.id() = UUID(long, long)
private fun ByteBuffer.writeId(id: UUID) = putLong(id.mostSignificantBits).putLong(id.leastSignificantBits)
private val kinds = listOf("completed", "failed", "waiting")
internal class Tap(val ticket: UUID, val event: FcmJweVerifier.Event)
internal class BrokerRecord(val scope: BrokerScope, val device: UUID, val key: ByteArray,
                            val since: Long, val until: Long, val minimum: Int, val events: List<Boolean>,
                            var tap: Tap? = null, var dirty: Boolean = false) : AutoCloseable {
    override fun close() = key.fill(0)
    fun live(time: Long) = time >= since && time < until
    fun accepts(e: FcmJweVerifier.Event, time: Long) = live(time) && e.issuedAt() in since..time &&
        time < e.expiresAt() && events[kinds.indexOf(e.event())] &&
        (e.event() != "completed" || (e.elapsedMs() ?: 0L) >= minimum * 1000L)

    fun encode(): ByteArray = ByteBuffer.allocate(224).apply {
        putInt(2)
        writeId(scope.server).writeId(scope.account).writeId(scope.session).writeId(device)
        put(key).putLong(since).putLong(until).putInt(minimum)
        events.forEach { put(if (it) 1 else 0) }
        put(if (dirty) 1 else 0)
        put(if (tap == null) 0 else 1)
        tap?.let { t ->
            val e = t.event
            writeId(t.ticket).writeId(e.eventId()).writeId(e.conversationId())
            putLong(e.revision()).putInt(kinds.indexOf(e.event())).putLong(e.elapsedMs() ?: -1L)
            putLong(e.issuedAt()).putLong(e.expiresAt())
        }
    }.array()

    companion object {
        fun decode(bytes: ByteArray): BrokerRecord = ByteBuffer.wrap(bytes).run {
            check(bytes.size == 224 && int == 2)
            val scope = BrokerScope(id(), id(), id())
            val device = id()
            val key = ByteArray(32).also { get(it) }
            val record = BrokerRecord(scope, device, key, long, long, int, List(3) { get().toInt() == 1 })
            record.dirty = get().toInt() == 1
            if (get().toInt() == 1) record.tap = Tap(id(), FcmJweVerifier.Event(1, id(), scope.server,
                scope.account, scope.session, id(), long, kinds[int], long.takeIf { it >= 0 }, long, long))
            record
        }
    }
}

internal class PushDelivery(private val store: PushRegistry, private val replay: FcmReplay,
                            private val now: () -> Long, private val allowed: () -> Boolean) {
    companion object {
        fun android(context: android.content.Context, store: PushRegistry, now: () -> Long, allowed: () -> Boolean) =
            PushDelivery(store, AndroidFcmReplay.open(context), now, allowed)
    }

    fun receive(data: Map<String, String>, foreground: () -> Boolean, display: (UUID, Long) -> Unit) {
        if (!allowed()) return
        store.read()?.use { record ->
            fun active() = allowed() && record.live(now())
            if (!active()) return
            val b = record.scope
            val binding = FcmJweVerifier.Binding(b.server, b.account, b.session, SecretKeySpec(record.key, "AES"))
            val verifier = FcmJweVerifier({ binding.takeIf { active() } }, { now() }, FcmJweVerifier.ReplayWindow(replay))
            FcmIngress(::active, verifier) { e ->
                // Claim even filtered and foreground events, invalidating older conversation taps.
                if (record.tap?.event?.conversationId() == e.conversationId()) {
                    record.tap = null
                    store.write(record)
                }
                if (!record.accepts(e, now()) || foreground()) return@FcmIngress
                val ticket = UUID.randomUUID()
                record.tap = Tap(ticket, e)
                store.write(record)
                val time = now()
                if (allowed() && !foreground() && record.accepts(e, time)) {
                    display(ticket, minOf(e.expiresAt(), record.until) - time)
                }
            }.receive(false, data)
        }
    }

    fun consume(scope: BrokerScope, ticket: UUID): Map<String, Any?>? = store.read()?.use { record ->
        if (record.scope != scope) return null
        val e = record.tap?.takeIf { it.ticket == ticket }?.event ?: return null
        record.tap = null
        store.write(record)
        if (!allowed() || !record.accepts(e, now())) return null
        mapOf("v" to e.v(), "event_id" to e.eventId().toString(), "server_id" to e.serverId().toString(),
            "account_id" to e.accountId().toString(), "session_id" to e.sessionId().toString(),
            "conversation_id" to e.conversationId().toString(), "revision" to e.revision(), "event" to e.event(),
            "elapsed_ms" to e.elapsedMs(), "issued_at" to e.issuedAt(), "expires_at" to e.expiresAt())
    }
}
