package net.tinyrack.unum.push

import java.nio.ByteBuffer
import java.security.KeyFactory
import java.security.spec.RSAPublicKeySpec
import java.util.UUID
import javax.crypto.Cipher

internal interface PushTokens {
    fun current(active: () -> Boolean): String
    fun deleteIfInitialized()
}

// Pending consent is process-local. Never recover an attempt after a restart or retry a commit.
internal class PushLifecycle(private val tokens: PushTokens, private val keys: BrokerKeys,
                             private val store: PushRegistry, private val now: () -> Long,
                             private val allowed: () -> Boolean) {
    private class Attempt(val scope: BrokerScope, val id: UUID, val issued: Long)
    private var pending: Attempt? = null
    private val policy = arrayOf("deviceId", "expiresAt", "completed", "failed", "waiting", "minimumSeconds")

    fun prepare(args: Map<*, *>): Map<String, Any>? {
        val scope = BrokerScope.parse(args, "consent")
        if (args["consent"] != "push-v2" || !allowed()) return null
        pending = null
        try {
            // Some devices expose the API but cannot use SHA-256 MGF1. Verify a public
            // software encryption round-trip before asking Firebase for a token.
            val key = keys.begin()
            val der = publicDer(key)
            val publicKey = KeyFactory.getInstance("RSA").generatePublic(RSAPublicKeySpec(key.modulus, key.publicExponent))
            val probe = ByteArray(96)
            val wrapped = Cipher.getInstance("RSA/ECB/OAEPPadding").run {
                init(Cipher.ENCRYPT_MODE, publicKey, brokerOaep)
                doFinal(probe)
            }
            check(keys.unwrap(wrapped).contentEquals(probe) && allowed())
            val token = tokens.current(allowed)
            check(token.length in 1..4096 && token.all {
                it in 'a'..'z' || it in 'A'..'Z' || it in '0'..'9' || it == '_' || it == ':' || it == '-'
            } && allowed())
            val attempt = Attempt(scope, UUID.randomUUID(), now())
            pending = attempt
            return mapOf("attempt" to attempt.id.toString(), "publicKey" to der, "provider" to "fcm",
                "token" to token.toByteArray(Charsets.US_ASCII))
        } finally {
            if (pending == null) keys.discard()
        }
    }

    private fun record(args: Map<*, *>, scope: BrokerScope, key: ByteArray, since: Long): BrokerRecord {
        val expiry = when (val value = args["expiresAt"]) {
            is Long -> value
            is Int -> value.toLong()
            else -> error("Invalid expiry")
        }
        val time = now()
        val minimum = args["minimumSeconds"] as Int
        require(time >= since && expiry > time && expiry <= time + 86400 && minimum in listOf(0, 5, 10, 30, 60))
        return BrokerRecord(scope, uuid(args["deviceId"]), key, since, expiry, minimum,
            listOf(args["completed"] as Boolean, args["failed"] as Boolean, args["waiting"] as Boolean))
    }

    fun commit(args: Map<*, *>): Boolean {
        val attempt = pending ?: return false
        if (args["attempt"] != attempt.id.toString()) return false
        pending = null
        try {
            val scope = BrokerScope.parse(args, *policy, "attempt", "wrappedKey")
            val bytes = args["wrappedKey"] as ByteArray
            if (scope != attempt.scope || bytes.size != 256 || !allowed() || now() - attempt.issued !in 0..300) return false
            record(args, scope, ByteArray(32), attempt.issued).use { next ->
                val plain = keys.unwrap(bytes)
                try {
                    if (plain.size != 96) return false
                    val input = ByteBuffer.wrap(plain)
                    if (BrokerScope(input.id(), input.id(), input.id()) != scope || input.id() != next.device) return false
                    input.get(next.key)
                } finally { plain.fill(0) }
                if (!allowed() || !next.live(now())) return false
                store.write(next)
                return true
            }
        } finally { keys.discard() }
    }

    fun update(args: Map<*, *>): Boolean {
        val scope = BrokerScope.parse(args, *policy)
        store.read()?.use { old ->
            if (!allowed() || old.scope != scope || !old.live(now())) return false
            val next = record(args, scope, old.key, old.since)
            if (next.device != old.device) return false
            next.dirty = old.dirty
            next.tap = old.tap?.takeIf { next.accepts(it.event, now()) }
            store.write(next)
            return true
        }
        return false
    }

    // Preserve the id for server-side revocation even if permissions or the lease lapse.
    fun state(scope: BrokerScope) = store.read()?.use { if (it.scope == scope) it.device.toString() else null }

    fun changed(mark: Boolean): Boolean = store.read()?.use { record ->
        if (mark && !record.dirty) {
            record.dirty = true
            store.write(record)
        }
        record.dirty && record.live(now()) && allowed()
    } ?: false

    // A stale clear must not disable a different scope. Even a pending-only opt-in can be revoked.
    fun clear(scope: BrokerScope): Boolean {
        if (pending?.scope == scope) pending = null
        if (pending == null) keys.discard()
        // A damaged sealed record is unusable. Clear must still revoke and permit a fresh opt-in.
        val other = try { store.read()?.use { it.scope != scope } == true }
            catch (_: javax.crypto.AEADBadTagException) { false }
        if (other) return false
        store.clear()
        return pending == null
    }
}
