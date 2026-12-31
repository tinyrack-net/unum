package net.tinyrack.unum

import java.io.File
import java.nio.file.Files
import java.util.UUID
import javax.crypto.KeyGenerator
import javax.crypto.SecretKey

internal class FakeKeys : ConnectSessionKeys {
    val entries = mutableMapOf<String, SecretKey>()
    var blocked: String? = null
    var failCreate: String? = null
    override fun create(alias: String): SecretKey {
        check(alias != failCreate && ConnectPart.values().any { alias.startsWith(it.alias("")) } && alias !in entries)
        return KeyGenerator.getInstance("AES").apply { init(256) }.generateKey().also { entries[alias] = it }
    }
    override fun existing(alias: String) = entries[alias]
    override fun delete(alias: String) {
        check(alias != blocked)
        entries.remove(alias)
    }
}

fun main() {
    val root = Files.createTempDirectory("session-test").toFile()
    try {
        val keys = FakeKeys()
        val store = ConnectSessionStore(root, keys)
        val server = ConnectSessionServer(UUID.randomUUID(), "A".repeat(43))
        check(runCatching { ConnectSessionServer(server.id, "B".repeat(43)) }.isFailure)
        val user = UUID.randomUUID()
        val device = UUID.randomUUID()
        val first = ConnectSessionBinding(server, user, device)
        val second = ConnectSessionBinding(server, user, UUID.randomUUID())
        val other = ConnectSessionBinding(server, UUID.randomUUID(), UUID.randomUUID())
        val rotated = ConnectSessionBinding(ConnectSessionServer(server.id, "C".repeat(42) + "A"), user, device)
        val remote = ConnectSessionBinding(ConnectSessionServer(UUID.randomUUID(), server.serverCertSha256), user, device)
        fun token() = ByteArray(64) { 'a'.code.toByte() }
        val invalid = ByteArray(64) { 10 }
        check(runCatching { store.save(first, invalid) }.isFailure && invalid.all { it == 0.toByte() })
        val all = listOf(first, second, other, rotated, remote)
        for (binding in all) {
            check(!store.isIntact(binding))
            val bytes = token()
            store.save(binding, bytes)
            check(bytes.all { it == 0.toByte() })
            check(ConnectSessionStore(root, keys).isIntact(binding))
        }
        check(keys.entries.size == all.size && runCatching { store.save(first, token()) }.isFailure)
        val dir = root.listFiles()!!.single()
        val file = File(dir, first.name)
        val sealed = file.readBytes()
        check(!sealed.decodeToString().contains(token().decodeToString()))
        val alias = keys.entries.keys.single { it.endsWith(first.name) }
        val key = keys.entries.remove(alias)!!
        check(!store.isIntact(first))
        keys.entries[alias] = key
        for (target in all.drop(1)) {
            // Even moving both the key and ciphertext must not bypass AAD.
            val dest = File(dir, target.name)
            val original = dest.readBytes()
            val name = keys.entries.keys.single { it.endsWith(target.name) }
            val old = keys.entries.put(name, key)!!
            dest.writeBytes(sealed)
            check(!store.isIntact(target))
            dest.writeBytes(original)
            keys.entries[name] = old
        }
        file.writeBytes(sealed.clone().apply { this[0] = this[0].inc() })
        check(!store.isIntact(first))
        file.writeBytes(sealed.take(8).toByteArray())
        check(!store.isIntact(first))
        keys.blocked = alias
        check(runCatching { store.forgetUser(server, user) }.isFailure)
        check(file.exists() && file.length() == 0L && !store.isIntact(second))
        keys.blocked = null
        store.forgetDevice(server, device)
        check(!file.exists() && alias !in keys.entries)
        store.save(first, token())
        store.save(second, token())
        store.forgetDevice(server, device)
        check(!store.isIntact(first) && store.isIntact(second))
        repeat(2) { store.forgetUser(server, user) }
        check(!store.isIntact(second) && all.drop(2).all(store::isIntact))
        check(keys.entries.size == 3 && dir.listFiles()!!.size == 3)
        println("PASS ConnectSession: binding, integrity, isolation, revocation, retry")
    } finally {
        root.deleteRecursively()
    }
}
