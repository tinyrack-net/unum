package net.tinyrack.unum

import java.io.File
import java.io.FileOutputStream
import java.nio.ByteBuffer
import java.nio.file.Files
import java.nio.file.StandardCopyOption
import java.security.MessageDigest
import java.util.Base64
import java.util.UUID
import javax.crypto.Cipher
import javax.crypto.SecretKey
import javax.crypto.spec.GCMParameterSpec


private fun digest(value: String): String = MessageDigest.getInstance("SHA-256")
    .digest(value.toByteArray()).joinToString("") { "%02x".format(it) }

internal class ConnectSessionServer(val id: UUID, val serverCertSha256: String) {
    init {
        require(serverCertSha256.length == 43)
        val pin = Base64.getUrlDecoder().decode(serverCertSha256)
        require(pin.size == 32 && Base64.getUrlEncoder().withoutPadding().encodeToString(pin) == serverCertSha256)
    }

    internal val scope = digest("$id:$serverCertSha256")
}

internal class ConnectSessionBinding(
    val server: ConnectSessionServer,
    val accountId: UUID,
    val sessionId: UUID,
) {
    init {
        require(sessionId.version() == 4 && sessionId.variant() == 2)
    }

    internal val name = "${server.scope}.${digest(accountId.toString())}.${digest(sessionId.toString())}"
    internal fun aad() = "unum.connect.session.v1:${server.id}:${server.serverCertSha256}:$accountId:$sessionId".toByteArray()
}

internal interface ConnectSessionKeys {
    fun create(alias: String): SecretKey
    fun existing(alias: String): SecretKey?
    fun delete(alias: String)
}

// Each part has an independent AndroidKeyStore AES key. Delegations contain
// a binary UUID followed by the ASCII refresh; PUSH_KEY is the raw key.
internal enum class ConnectPart(val domain: String, val length: Int) {
    SESSION("session", 64), REMOTE("remote.refresh", 80),
    PUSH("push.refresh", 80), PUSH_KEY("push.key", 32), ORIGIN("relay.origin", 270),
    // Distinct padded length keeps all legacy layouts unambiguous.
    DIRECT("direct.origin", 280);

    fun alias(name: String) = "unum.connect.$domain.aes.v1.$name"
}

// Single app process, worker thread only. Call after pinned pairing and authenticated
// account discovery. Never accept a URL, expose plaintext or use a TLS engine handle as sessionId.
internal class ConnectSessionStore internal constructor(noBackupDir: File, private val keys: ConnectSessionKeys,
    private val beforePushRemoval: (ConnectSessionStore) -> Unit = {}) {
    private val dir = File(noBackupDir, "unum-connect-sessions-v1")

    private val reference = File(dir, "current")

    private companion object {
        val lock = Any()
        // Binding object identity distinguishes attempts, even after forget + reissue.
        val pending = mutableMapOf<File, ConnectSessionBinding>()
        val changing = mutableMapOf<File, Any>()
        val pushParts = listOf(ConnectPart.PUSH, ConnectPart.PUSH_KEY)
        val approvals = mutableMapOf<File, ByteArray>()
        val record = Regex("[0-9a-f]{64}(?:\\.[0-9a-f]{64}){2}")
        const val IV = 12
        const val OVERHEAD = IV + 16
        const val SIZE = OVERHEAD + 64
        const val PROOF = OVERHEAD + 1
        // Distinct fixed lengths, with or without a receipt. Legacy session-only
        // records retain their original format and AAD.
        val layouts = listOf(
            listOf(ConnectPart.SESSION),
            listOf(ConnectPart.SESSION, ConnectPart.REMOTE),
            listOf(ConnectPart.SESSION, ConnectPart.PUSH, ConnectPart.PUSH_KEY),
            // Old unbound delegations remain readable for direct session use only.
            listOf(ConnectPart.SESSION, ConnectPart.REMOTE, ConnectPart.PUSH, ConnectPart.PUSH_KEY),
            listOf(ConnectPart.SESSION, ConnectPart.REMOTE, ConnectPart.ORIGIN),
            listOf(ConnectPart.SESSION, ConnectPart.PUSH, ConnectPart.PUSH_KEY, ConnectPart.ORIGIN),
            ConnectPart.values().toList() - ConnectPart.DIRECT,
            listOf(ConnectPart.SESSION, ConnectPart.DIRECT),
            listOf(ConnectPart.SESSION, ConnectPart.REMOTE, ConnectPart.ORIGIN, ConnectPart.DIRECT),
            listOf(ConnectPart.SESSION, ConnectPart.PUSH, ConnectPart.PUSH_KEY, ConnectPart.ORIGIN, ConnectPart.DIRECT),
            ConnectPart.values().toList(),
        ).associateBy { parts -> parts.sumOf { OVERHEAD + it.length } }
    }

    fun save(binding: ConnectSessionBinding, token: ByteArray) =
        saveParts(binding, mapOf(ConnectPart.SESSION to token))

    fun stage(binding: ConnectSessionBinding, secrets: Map<ConnectPart, ByteArray>) = synchronized(lock) {
        saveParts(binding, secrets)
        pending[File(dir, binding.name)] = binding
    }

    // Authenticate the complete layout under the session key, and bind each
    // additional part to this attempt's randomized sealed session token.
    private fun aad(binding: ConnectSessionBinding, part: ConnectPart, body: ByteArray): ByteArray {
        if (body.size == SIZE) return binding.aad()
        val base = binding.aad() + ":${body.size}:${part.domain}:".toByteArray()
        return if (part == ConnectPart.SESSION) base else base + body.copyOf(SIZE)
    }

    private fun saveParts(binding: ConnectSessionBinding, secrets: Map<ConnectPart, ByteArray>) {
        try {
            val layout = layouts.entries.single { it.value.toSet() == secrets.keys }
            require(layout.value.none { it == ConnectPart.REMOTE || it == ConnectPart.PUSH } || ConnectPart.ORIGIN in secrets)
            for ((part, bytes) in secrets) {
                require(bytes.size == part.length)
                if (part == ConnectPart.ORIGIN || part == ConnectPart.DIRECT) relayOrigin(bytes)
                else if (part != ConnectPart.PUSH_KEY) require((bytes.size - 64 until bytes.size).all {
                    bytes[it].toInt() in 48..57 || bytes[it].toInt() in 97..102
                })
            }
            synchronized(lock) {
                check(dir.mkdirs() || dir.isDirectory)
                val file = File(dir, binding.name)
                check(file.createNewFile())
                try {
                    val body = ByteArray(layout.key)
                    val output = ByteBuffer.wrap(body)
                    for (part in layout.value) {
                        val cipher = Cipher.getInstance("AES/GCM/NoPadding")
                        cipher.init(Cipher.ENCRYPT_MODE, keys.create(part.alias(file.name)))
                        cipher.updateAAD(aad(binding, part, body))
                        check(cipher.iv.size == IV)
                        output.put(cipher.iv).put(cipher.doFinal(secrets.getValue(part)))
                    }
                    check(!output.hasRemaining())
                    file.outputStream().use { out ->
                        out.write(body)
                        out.fd.sync()
                    }
                } catch (failure: Exception) {
                    try { erase(file) } catch (cleanup: Exception) { failure.addSuppressed(cleanup) }
                    throw failure
                }
            }
        } finally {
            secrets.values.forEach { it.fill(0) }
        }
    }

    fun accept(binding: ConnectSessionBinding, device: ByteArray, acknowledge: (Boolean) -> Unit) = synchronized(lock) {
        val file = File(dir, binding.name)
        check(pending[file] === binding && isIntact(binding))
        val sealed = file.readBytes()
        check(sealed.size in layouts)
        val proof = receipt(binding, device, sealed)
        // A failed messenger reply leaves ownership with the attempt for cleanup.
        acknowledge(true)
        // Never persist a usable receipt before acknowledgment. A crash or
        // partial append leaves an unusable record, still indexed for forget.
        FileOutputStream(file, true).use {
            it.write(proof)
            it.fd.sync()
        }
        pending.remove(file)
        Unit
    }

    fun discard(binding: ConnectSessionBinding) = synchronized(lock) {
        val file = File(dir, binding.name)
        if (pending[file] === binding) erase(file)
    }

    // Independent GCM domain, fresh provider IV, version byte. Authenticate
    // the exact registration and pairing leaf, not just a mutable accepted bit.
    private fun receipt(binding: ConnectSessionBinding, device: ByteArray, record: ByteArray): ByteArray {
        val key = checkNotNull(keys.existing(ConnectPart.SESSION.alias(binding.name)))
        val cipher = Cipher.getInstance("AES/GCM/NoPadding")
        val signing = record.size in layouts
        val size = if (signing) record.size else record.size - PROOF
        check(size in layouts)
        if (signing) cipher.init(Cipher.ENCRYPT_MODE, key)
        else cipher.init(Cipher.DECRYPT_MODE, key, GCMParameterSpec(128, record, size, IV))
        cipher.updateAAD("accepted:".toByteArray() + binding.aad() + device + record.copyOf(size))
        if (signing) return (cipher.iv + cipher.doFinal(byteArrayOf(1))).also { check(it.size == PROOF) }
        check(cipher.doFinal(record, size + IV, 17).contentEquals(byteArrayOf(1)))
        return record.copyOfRange(size, record.size)
    }

    private fun decrypt(binding: ConnectSessionBinding, body: ByteArray, part: ConnectPart, offset: Int): ByteArray {
        val key = checkNotNull(keys.existing(part.alias(binding.name)))
        val cipher = Cipher.getInstance("AES/GCM/NoPadding")
        cipher.init(Cipher.DECRYPT_MODE, key, GCMParameterSpec(128, body, offset, IV))
        cipher.updateAAD(aad(binding, part, body))
        return cipher.doFinal(body, offset + IV, part.length + 16)
    }

    // Local integrity only, not authorization to reconnect.
    fun isIntact(binding: ConnectSessionBinding): Boolean = synchronized(lock) {
        val file = File(dir, binding.name)
        val length = file.length()
        val size = layouts.keys.singleOrNull { length == it.toLong() || length == (it + PROOF).toLong() }
            ?: return@synchronized false
        try {
            val body = file.readBytes().also { check(it.size.toLong() == length) }.copyOf(size)
            var offset = 0
            val parts = layouts.getValue(size)
            val replaced = ConnectPart.PUSH in parts && length == (size + PROOF).toLong() &&
                overrideFile(binding.name).exists()
            for (part in parts) {
                // The receipt still covers the original encrypted bytes after crypto-erasure.
                if (!replaced || part !in pushParts) decrypt(binding, body, part, offset).fill(0)
                offset += OVERHEAD + part.length
            }
            true
        } catch (_: Exception) {
            false
        }
    }

    private fun committed(binding: ConnectSessionBinding): ByteArray {
        val file = File(dir, binding.name)
        val length = file.length()
        check(file !in pending && layouts.keys.any { length == (it + PROOF).toLong() })
        return file.readBytes().also { check(it.size.toLong() == length) }
    }

    fun confirmed(binding: ConnectSessionBinding, device: ByteArray) = synchronized(lock) {
        receipt(binding, device, committed(binding))
    }

    // UCO1 alone never persists anything. Flutter requests persistence only
    // after /api/me succeeds, possibly after the transport has already closed.
    fun approved(binding: ConnectSessionBinding, proof: ByteArray) = synchronized(lock) {
        val sealed = committed(binding)
        check(proof.contentEquals(sealed.copyOfRange(sealed.size - PROOF, sealed.size)))
        approvals[File(dir, binding.name)] = proof
    }

    private fun fields(binding: ConnectSessionBinding, device: ByteArray, proof: ByteArray): Map<String, Any?> {
        val sealed = committed(binding)
        check(device.size == 32 && MessageDigest.isEqual(proof, receipt(binding, device, sealed)))
        check(isIntact(binding))
        val body = sealed.copyOf(sealed.size - PROOF)
        val layout = layouts.getValue(body.size)
        val direct = if (ConnectPart.DIRECT in layout) {
            val bytes = decrypt(binding, body, ConnectPart.DIRECT, body.size - OVERHEAD - ConnectPart.DIRECT.length)
            try { relayOrigin(bytes) } finally { bytes.fill(0) }
        } else null
        val remote = ConnectPart.REMOTE in layout
        check(!remote || ConnectPart.ORIGIN in layout)
        return mapOf(
            "serverId" to binding.server.id.toString(), "serverCertSha256" to binding.server.serverCertSha256,
            "accountId" to binding.accountId.toString(), "sessionId" to binding.sessionId.toString(),
            "deviceFingerprint" to Base64.getUrlEncoder().withoutPadding().encodeToString(device),
            "directOrigin" to direct, "remote" to remote,
        )
    }

    // Only the opaque record name is cleartext. Routes and fingerprint are
    // reconstructed from the authenticated bundle and live identity, never cached.
    private fun referenceCipher(name: String, iv: ByteArray? = null, domain: String = "restore"): Cipher {
        val key = checkNotNull(keys.existing(ConnectPart.SESSION.alias(name)))
        return Cipher.getInstance("AES/GCM/NoPadding").apply {
            if (iv == null) init(Cipher.ENCRYPT_MODE, key)
            else init(Cipher.DECRYPT_MODE, key, GCMParameterSpec(128, iv))
            updateAAD("unum.connect.$domain.v1:$name".toByteArray())
        }
    }

    fun remember(args: Map<*, *>, identity: (ConnectSessionServer) -> ByteArray) = synchronized(lock) {
        val binding = ConnectSessionBinding(args.serverScope(), identifier(args["accountId"]), identifier(args["sessionId"]))
        val proof = checkNotNull(approvals[File(dir, binding.name)])
        require(fields(binding, identity(binding.server), proof) == args)
        val cipher = referenceCipher(binding.name)
        check(cipher.iv.size == IV)
        val body = ByteBuffer.allocate(16 * 3 + 32 + PROOF)
        for (id in listOf(binding.server.id, binding.accountId, binding.sessionId)) {
            body.putLong(id.mostSignificantBits).putLong(id.leastSignificantBits)
        }
        body.put(Base64.getUrlDecoder().decode(binding.server.serverCertSha256)).put(proof)
        val temp = File(dir, "current.tmp")
        temp.outputStream().use {
            it.write(binding.name.toByteArray() + cipher.iv + cipher.doFinal(body.array()))
            it.fd.sync()
        }
        disablePush()
        Files.move(temp.toPath(), reference.toPath(), StandardCopyOption.ATOMIC_MOVE, StandardCopyOption.REPLACE_EXISTING)
        true
    }

    private class Current(val binding: ConnectSessionBinding, val device: ByteArray, val proof: ByteArray)

    private fun current(identity: (ConnectSessionServer) -> ByteArray): Current? {
        val nameSize = 64 * 3 + 2
        val length = nameSize + OVERHEAD + 16 * 3 + 32 + PROOF
        if (reference.length() != length.toLong()) return null
        val raw = reference.readBytes().also { check(it.size == length) }
        val name = raw.decodeToString(0, nameSize)
        check(record.matches(name))
        val cipher = referenceCipher(name, raw.copyOfRange(nameSize, nameSize + IV))
        val input = ByteBuffer.wrap(cipher.doFinal(raw, nameSize + IV, length - nameSize - IV))
        fun uuid() = UUID(input.long, input.long)
        val serverId = uuid()
        val account = uuid()
        val session = uuid()
        val pin = Base64.getUrlEncoder().withoutPadding().encodeToString(ByteArray(32).also { input.get(it) })
        val binding = ConnectSessionBinding(ConnectSessionServer(serverId, pin), account, session)
        check(binding.name == name)
        return Current(binding, identity(binding.server), ByteArray(PROOF).also { input.get(it) })
    }

    fun restore(identity: (ConnectSessionServer) -> ByteArray): Map<String, Any?>? = synchronized(lock) {
        try {
            current(identity)?.let { fields(it.binding, it.device, it.proof) }
        } catch (_: Exception) {
            null
        }
    }

    // The accepted bundle, receipt and current reference are immutable. Keep an
    // independent authenticated override (including an explicit off tombstone)
    // bound to the exact receipt. Never fall back to a paired grant on errors.
    private fun overrideFile(name: String) = File(dir, "$name.push")
    private fun liveAlias(name: String, part: ConnectPart) = part.alias("$name.live")

    private fun overrideBytes(active: Current): ByteArray? {
        val name = active.binding.name
        val file = overrideFile(name)
        if (!file.exists()) return null
        val size = file.length()
        check(size == OVERHEAD + 1L || size == (3 * OVERHEAD + 112).toLong())
        val sealed = file.readBytes().also { check(it.size.toLong() == size) }
        val cipher = referenceCipher(name, sealed.copyOf(IV), "push-override")
        cipher.updateAAD(active.proof)
        val data = cipher.doFinal(sealed, IV, sealed.size - IV)
        return if (data.contentEquals(byteArrayOf(0))) byteArrayOf() else data
    }

    private fun hasGrant(active: Current, parts: List<ConnectPart>) =
        overrideBytes(active)?.isNotEmpty() ?: (ConnectPart.PUSH in parts)

    private fun saveOverride(active: Current, grant: ByteArray?) {
        val name = active.binding.name
        val bytes = ByteBuffer.allocate(if (grant == null) 1 else 112 + 2 * OVERHEAD)
        if (grant != null) {
            var offset = 0
            for (part in pushParts) {
                val cipher = Cipher.getInstance("AES/GCM/NoPadding")
                cipher.init(Cipher.ENCRYPT_MODE, keys.create(liveAlias(name, part)))
                check(cipher.iv.size == IV)
                cipher.updateAAD(active.proof + part.domain.toByteArray())
                bytes.put(cipher.iv).put(cipher.doFinal(grant, offset, part.length))
                offset += part.length
            }
        }
        val cipher = referenceCipher(name, domain = "push-override")
        cipher.updateAAD(active.proof)
        check(cipher.iv.size == IV)
        val temp = File(dir, "$name.push.tmp")
        temp.outputStream().use {
            it.write(cipher.iv + cipher.doFinal(bytes.array()))
            it.fd.sync()
        }
        Files.move(temp.toPath(), overrideFile(name).toPath(), StandardCopyOption.ATOMIC_MOVE,
            StandardCopyOption.REPLACE_EXISTING)
    }

    private fun removePushKeys(name: String, paired: Boolean) {
        var failed = false
        for (part in pushParts) {
            try { keys.delete(liveAlias(name, part)) } catch (_: Exception) { failed = true }
            if (paired) try { keys.delete(part.alias(name)) } catch (_: Exception) { failed = true }
        }
        check(!failed)
    }

    private fun checkedCurrent(binding: ConnectSessionBinding, proof: ByteArray, device: ByteArray): Current {
        val active = checkNotNull(current { device })
        check(active.binding.name == binding.name && MessageDigest.isEqual(active.proof, proof))
        check(MessageDigest.isEqual(confirmed(binding, device), proof))
        return active
    }

    fun beginChange(binding: ConnectSessionBinding, proof: ByteArray, device: ByteArray,
                    attempt: Any, enable: Boolean): String? = synchronized(lock) {
        val active = checkedCurrent(binding, proof, device)
        val file = File(dir, binding.name)
        if (enable) {
            check(file !in changing)
            val parts = layouts.getValue(committed(binding).size - PROOF)
            if (ConnectPart.ORIGIN !in parts || ConnectPart.REMOTE !in parts) return@synchronized "unavailable"
            if (hasGrant(active, parts)) return@synchronized "denied"
            check(isIntact(binding))
        } else {
            // Revoke locally before any I/O with the peer, even if its reply is lost.
            try { disablePush() } finally {
                try { saveOverride(active, null) } finally { removePushKeys(binding.name, paired = true) }
            }
        }
        changing[file] = attempt
        null
    }

    fun cancelChange(binding: ConnectSessionBinding, attempt: Any) = synchronized(lock) {
        changing.remove(File(dir, binding.name), attempt)
    }

    fun finishChange(binding: ConnectSessionBinding, proof: ByteArray, device: ByteArray,
                     attempt: Any, grant: ByteArray?) = synchronized(lock) {
        val active = checkedCurrent(binding, proof, device)
        check(cancelChange(binding, attempt))
        if (grant != null) {
            check(grant.size == 112 && isIntact(binding))
            val parts = layouts.getValue(committed(binding).size - PROOF)
            check(!hasGrant(active, parts))
            val input = ByteBuffer.wrap(grant)
            val id = UUID(input.long, input.long)
            check(id.version() == 4 && id.variant() == 2)
            check((16 until 80).all { grant[it].toInt() in 48..57 || grant[it].toInt() in 97..102 })
            // A failed earlier install may have left orphaned aliases, never a usable grant.
            removePushKeys(binding.name, paired = false)
            try { saveOverride(active, grant) } catch (failure: Exception) {
                removePushKeys(binding.name, paired = false)
                throw failure
            }
        }
    }

    private val pushState = File(dir, "push-state")

    fun disablePush() = synchronized(lock) {
        // A local opt-out wins over any late enable response from another engine.
        changing.keys.removeAll { it.parentFile == dir }
        if (pushState.exists()) {
            // Capture only a one-use removal grant while the authenticated bundle still exists.
            // Never wait for networking or SDK work here; local revocation takes priority.
            try { beforePushRemoval(this) } finally { check(pushState.delete()) }
        }
    }

    // Run local operations only, serial with re-pair, logout and revocation.
    // The consent record and tap share dedicated AAD tied to the accepted receipt.
    fun <T> push(identity: (ConnectSessionServer) -> ByteArray, expected: Map<*, *>?,
                 configuring: Boolean = false, action: (PushAccess) -> T): T? = synchronized(lock) {
        if (!configuring && !pushState.exists()) return@synchronized null
        val active = current(identity) ?: return@synchronized null
        val binding = active.binding
        val sealed = committed(binding)
        check(MessageDigest.isEqual(active.proof, receipt(binding, active.device, sealed)))
        val body = sealed.copyOf(sealed.size - PROOF)
        val parts = layouts.getValue(body.size)
        val live = overrideBytes(active)
        if (live?.isEmpty() ?: (ConnectPart.PUSH !in parts)) return@synchronized null
        if (ConnectPart.ORIGIN !in parts ||
            (ConnectPart.DIRECT !in parts && ConnectPart.REMOTE !in parts)) return@synchronized null
        if (expected != null && fields(binding, active.device, active.proof) != expected) return@synchronized null
        // The acceptance receipt authenticates the whole sealed bundle. Reject missing
        // aliases without unwrapping any session or refresh credential on delivery.
        val required = if (live == null) parts else parts.union(pushParts)
        fun alias(part: ConnectPart) = if (live != null && part in pushParts) liveAlias(binding.name, part)
            else part.alias(binding.name)
        if (required.any { keys.existing(alias(it)) == null }) return@synchronized null
        fun read(part: ConnectPart): ByteArray {
            if (live != null && part in pushParts) {
                val start = if (part == ConnectPart.PUSH) 0 else OVERHEAD + ConnectPart.PUSH.length
                val cipher = Cipher.getInstance("AES/GCM/NoPadding")
                cipher.init(Cipher.DECRYPT_MODE, checkNotNull(keys.existing(alias(part))),
                    GCMParameterSpec(128, live, start, IV))
                cipher.updateAAD(active.proof + part.domain.toByteArray())
                return cipher.doFinal(live, start + IV, part.length + 16)
            }
            val offset = parts.takeWhile { it != part }.sumOf { OVERHEAD + it.length }
            return decrypt(binding, body, part, offset)
        }
        // Old consent/tap ciphertext must not become valid for a reissued grant.
        val stateBinding = if (live == null) active.proof else active.proof + live
        val state = if (pushState.exists()) {
            check(pushState.length() in OVERHEAD.toLong()..4096L)
            val bytes = pushState.readBytes()
            val cipher = referenceCipher(binding.name, bytes.copyOf(IV), "push-state")
            cipher.updateAAD(stateBinding)
            cipher.doFinal(bytes, IV, bytes.size - IV)
        } else null
        val access = PushAccess(binding, state, { read(ConnectPart.PUSH_KEY) }) {
            val padded = read(ConnectPart.ORIGIN)
            val origin = try { relayOrigin(padded) } finally { padded.fill(0) }
            val bytes = read(ConnectPart.PUSH)
            try {
                val input = ByteBuffer.wrap(bytes)
                val device = UUID(input.long, input.long)
                check(device.version() == 4 && device.variant() == 2)
                check((16 until bytes.size).all { bytes[it].toInt() in 48..57 || bytes[it].toInt() in 97..102 })
                PushGrant(origin, binding.server.id, device, bytes.copyOfRange(16, 80))
            } finally { bytes.fill(0) }
        }
        try {
            val result = action(access)
            if (access.state !== state) {
                val cipher = referenceCipher(binding.name, domain = "push-state")
                cipher.updateAAD(stateBinding)
                val temp = File(dir, "push-state.tmp")
                temp.outputStream().use {
                    it.write(cipher.iv + cipher.doFinal(checkNotNull(access.state)))
                    it.fd.sync()
                }
                Files.move(temp.toPath(), pushState.toPath(), StandardCopyOption.ATOMIC_MOVE, StandardCopyOption.REPLACE_EXISTING)
            }
            access.afterCommit?.invoke()
            result
        } finally {
            access.close()
        }
    }

    // Short-lived native handoff. Never retain a session key, key-store handle or TLS bearer
    // for registry operations. Logout may finish while a single DELETE is queued.
    internal class PushGrant(val origin: String, val server: UUID, val device: UUID,
                             val refresh: ByteArray) : java.io.Closeable {
        override fun close() = refresh.fill(0)
    }

    internal class PushAccess(val binding: ConnectSessionBinding, var state: ByteArray?,
                              private var unlock: (() -> ByteArray)?, private var delegation: (() -> PushGrant)?) {
        fun grant(): PushGrant = checkNotNull(delegation).invoke()
        var afterCommit: (() -> Unit)? = null
        fun withKey(action: (SecretKey) -> Unit) {
            val bytes = checkNotNull(unlock).invoke()
            try { action(javax.crypto.spec.SecretKeySpec(bytes, "AES")) } finally { bytes.fill(0) }
        }
        fun close() { unlock = null; delegation = null }
    }

    fun clear(binding: ConnectSessionBinding) = synchronized(lock) {
        val file = File(dir, binding.name)
        if (file.exists()) erase(file)
    }

    // Recheck the acceptance receipt before each send, without holding the
    // store lock over DNS/TLS or a waiting relay. Never decrypt SESSION or PUSH.
    fun openRelay(binding: ConnectSessionBinding, device: ByteArray, active: () -> Unit,
                  dial: (java.net.URI) -> RelayWire = ::dialRelay): ConnectRelay {
        val record = synchronized(lock) { committed(binding) }
        val proof = receipt(binding, device, record)
        val body = record.copyOf(record.size - PROOF)
        val layout = layouts.getValue(body.size)
        check(ConnectPart.ORIGIN in layout && ConnectPart.REMOTE in layout)
        val padded = decrypt(binding, body, ConnectPart.ORIGIN, layout.takeWhile { it != ConnectPart.ORIGIN }.sumOf { OVERHEAD + it.length })
        val origin = try { relayOrigin(padded) } finally { padded.fill(0) }
        val bytes = decrypt(binding, body, ConnectPart.REMOTE, SIZE)
        val refresh = ByteArray(64)
        try {
            val input = ByteBuffer.wrap(bytes)
            val id = UUID(input.long, input.long)
            check(id.variant() == 2 && id.version() == 4)
            input.get(refresh)
            check(refresh.all { it.toInt() in 48..57 || it.toInt() in 97..102 })
            val current = {
                check(MessageDigest.isEqual(proof, confirmed(binding, device)))
                active()
            }
            return ConnectRelay.open(origin, binding.server.id, id, refresh, current, dial)
        } finally {
            bytes.fill(0)
            refresh.fill(0)
        }
    }

    fun authenticate(binding: ConnectSessionBinding, proof: ByteArray, tls: ConnectTls) = synchronized(lock) {
        val device = tls.authenticatedDevice(binding.server)
        val record = committed(binding)
        check(MessageDigest.isEqual(proof, receipt(binding, device, record))) { "Registration changed" }
        val frame = ByteBuffer.allocate(116)
        try {
            frame.put("UCA1".toByteArray())
            for (id in listOf(binding.server.id, binding.accountId, binding.sessionId)) {
                frame.putLong(id.mostSignificantBits).putLong(id.leastSignificantBits)
            }
            val token = decrypt(binding, record.copyOf(record.size - PROOF), ConnectPart.SESSION, 0)
            try {
                check(token.size == 64 && token.all { it.toInt() in 48..57 || it.toInt() in 97..102 })
                frame.put(token)
            } finally {
                token.fill(0)
            }
            tls.write(frame.array())
        } finally {
            frame.array().fill(0)
        }
    }

    // Device IDs on the Connect wire are backing session UUIDs.
    fun forgetDevice(server: ConnectSessionServer, sessionId: UUID) =
        forget(server, 2, digest(sessionId.toString()))

    fun forgetUser(server: ConnectSessionServer, accountId: UUID) =
        forget(server, 1, digest(accountId.toString()))

    private fun forget(server: ConnectSessionServer, field: Int, target: String) = synchronized(lock) {
        if (!dir.exists()) return@synchronized
        var failed = false
        for (file in checkNotNull(dir.listFiles())) {
            if (!record.matches(file.name)) continue
            val parts = file.name.split('.')
            if (parts[0] != server.scope || parts[field] != target) continue
            try { erase(file) } catch (_: Exception) { failed = true }
        }
        check(!failed) { "Incomplete Connect session cleanup" }
    }

    private fun erase(file: File) {
        // Keep the index for retry if key deletion fails. No decryption needed.
        var failed = false
        approvals.remove(file)
        changing.remove(file)
        try {
            if (reference.exists() && reference.inputStream().use {
                    val header = ByteArray(file.name.length)
                    it.read(header) == header.size && header.decodeToString() == file.name
                }) {
                disablePush()
                check(reference.delete())
            }
        } catch (_: Exception) { failed = true }
        try { removePushKeys(file.name, paired = false) } catch (_: Exception) { failed = true }
        for (extra in listOf(overrideFile(file.name), File(dir, "${file.name}.push.tmp"))) {
            if (extra.exists() && !extra.delete()) failed = true
        }
        for (part in ConnectPart.values()) {
            try { keys.delete(part.alias(file.name)) } catch (_: Exception) { failed = true }
        }
        if (failed) {
            // Even if the session alias survived, invalidate the receipt and
            // ciphertext. Keep just the empty filename for a later retry.
            file.outputStream().use { it.fd.sync() }
            error("Incomplete Connect key cleanup")
        }
        check(file.delete())
        pending.remove(file)
    }
}
