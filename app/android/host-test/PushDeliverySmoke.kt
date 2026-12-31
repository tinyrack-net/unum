package net.tinyrack.unum.push

import com.nimbusds.jose.*
import com.nimbusds.jose.crypto.DirectEncrypter
import java.nio.file.Files
import java.util.UUID
import javax.crypto.spec.SecretKeySpec

fun main() = Fixture().use {
    with(it) {
        val key = secret
        val reference = scope
        val delivery = delivery()
        val conversation = UUID.randomUUID()
        fun data(revision: Long, event: String = "waiting", elapsed: Int = 0): Map<String, String> {
            val json = """{"v":1,"event_id":"${UUID.randomUUID()}","server_id":"${scope.server}","account_id":"${scope.account}",
                "session_id":"${scope.session}","conversation_id":"$conversation","revision":$revision,"event":"$event",
                "elapsed_ms":$elapsed,"issued_at":100,"expires_at":600}"""
            val jwe = JWEObject(JWEHeader(JWEAlgorithm.DIR, EncryptionMethod.A256GCM), Payload(json))
            jwe.encrypt(DirectEncrypter(SecretKeySpec(key, "AES")))
            return mapOf("jwe" to jwe.serialize())
        }
        val tickets = mutableListOf<UUID>()
        fun receive(payload: Map<String, String>, foreground: Boolean = false) {
            delivery().receive(payload, { foreground }) { id, seconds -> check(seconds == 400L); tickets.add(id) }
        }
        val first = data(1)
        receive(first)
        check(broker.commit(prepare()))
        val bytes = Files.readAllBytes(path)
        check(!bytes.toList().windowed(32).contains(secret.toList()))
        check(tickets.isEmpty())
        receive(first, true)
        receive(first)
        receive(data(2, "failed"))
        receive(data(3, "completed", 9999))
        check(tickets.isEmpty())
        val valid = data(4, "completed", 10000)
        receive(valid)
        receive(valid)
        val ticket = tickets.single()
        check(broker.update(settings))
        check(delivery.consume(reference, UUID.randomUUID()) == null)
        check(delivery.consume(scope.copy(session = UUID.randomUUID()), ticket) == null)
        check(delivery().consume(reference, ticket)?.get("conversation_id") == conversation.toString())
        check(delivery().consume(reference, ticket) == null)
        receive(data(5))
        allowed = false
        check(delivery.consume(reference, tickets.last()) == null)
        allowed = true
        receive(data(6))
        broker.clear(scope)
        check(delivery.consume(reference, tickets.last()) == null)
        check(broker.commit(prepare()))
        receive(data(7))
        time = 500
        check(delivery.consume(reference, tickets.last()) == null)
        receive(data(8))
        check(tickets.size == 4)
        Files.write(path, Files.readAllBytes(path).also { it[0] = it[0].inc() })
        check(runCatching { receive(data(9)) }.isFailure)
        check(broker.clear(scope) && broker.state(scope) == null)
        println("PASS broker: encrypted state, filtering, durable replay, one-shot tap, revocation, tampering")
    }
}
