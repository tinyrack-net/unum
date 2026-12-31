package net.tinyrack.unum

import android.content.Context
import android.os.Build
import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyProperties
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import io.flutter.plugin.common.StandardMethodCodec
import java.math.BigInteger
import java.security.KeyPairGenerator
import java.security.KeyStore
import java.security.SecureRandom
import java.security.cert.X509Certificate
import java.security.spec.ECGenParameterSpec
import java.util.Date
import javax.security.auth.x500.X500Principal

internal object ConnectIdentity {
    // Do not overwrite an existing registration, even across Flutter engines.
    @Synchronized
    fun load(server: ConnectSessionServer, create: Boolean): KeyStore.PrivateKeyEntry {
        val alias = "unum.connect.v1.${server.id}.${server.serverCertSha256}"
        val store = KeyStore.getInstance("AndroidKeyStore").apply { load(null) }
        if (!store.containsAlias(alias)) {
            check(create)
            val now = System.currentTimeMillis()
            val spec = KeyGenParameterSpec.Builder(alias, KeyProperties.PURPOSE_SIGN)
                .setAlgorithmParameterSpec(ECGenParameterSpec("secp256r1"))
                // Conscrypt can pass a precomputed TLS signature digest to Keystore.
                .setDigests(KeyProperties.DIGEST_SHA256, KeyProperties.DIGEST_NONE)
                .setCertificateSubject(X500Principal("CN=Unum Connect"))
                .setCertificateSerialNumber(BigInteger(128, SecureRandom()).add(BigInteger.ONE))
                .setCertificateNotBefore(Date(now - 86400000L))
                .setCertificateNotAfter(Date(now + 3650L * 86400000L))
                .build()
            KeyPairGenerator.getInstance(KeyProperties.KEY_ALGORITHM_EC, "AndroidKeyStore").apply {
                initialize(spec)
                generateKeyPair()
            }
        }
        val entry = store.getEntry(alias, null) as KeyStore.PrivateKeyEntry
        val leaf = entry.certificate as X509Certificate
        leaf.checkValidity()
        leaf.verify(leaf.publicKey)
        return entry
    }

    fun verify(server: ConnectSessionServer): ByteArray {
        val entry = load(server, create = false)
        // A present certificate alone does not prove the key remains usable.
        val challenge = ByteArray(32).also(SecureRandom()::nextBytes)
        val signature = java.security.Signature.getInstance("SHA256withECDSA").run {
            initSign(entry.privateKey)
            update(challenge)
            sign()
        }
        check(java.security.Signature.getInstance("SHA256withECDSA").run {
            initVerify(entry.certificate.publicKey)
            update(challenge)
            verify(signature)
        })
        return java.security.MessageDigest.getInstance("SHA-256").digest(entry.certificate.encoded)
    }
}

internal class ConnectTlsChannel(messenger: BinaryMessenger, private val activity: UnumActivity) {
    private val store by lazy { openConnectSessionStore(activity.applicationContext) }
    private val sessions = mutableMapOf<String, ConnectTransport>()
    private class Link(val binding: ConnectSessionBinding, val socket: ConnectRelay)
    private val relays = mutableMapOf<String, Link>()
    private val readers = java.util.concurrent.Executors.newFixedThreadPool(4) { task ->
        Thread(task, "Connect relay read")
    }
    // FCM token Tasks.await must not stall TLS or Relay on the serial messenger queue.
    private val brokerLane = java.util.concurrent.Executors.newSingleThreadExecutor { task ->
        Thread(task, "Unum notification broker")
    }
    private var detached = false
    private val channel = MethodChannel(
        messenger, "net.tinyrack.unum/connect_tls", StandardMethodCodec.INSTANCE,
        messenger.makeBackgroundTaskQueue()
    ).apply { setMethodCallHandler(::handle) }

    fun brokerTokenChanged() = channel.invokeMethod("brokerTokenChanged", null)
    fun pushTapAvailable() = channel.invokeMethod("pushTapAvailable", null)

    fun detach() {
        channel.setMethodCallHandler(null)
        val remaining = synchronized(sessions) {
            detached = true
            relays.values.forEach { runCatching { it.socket.close() } }
            readers.shutdown()
            brokerLane.shutdown()
            relays.clear()
            sessions.values.toList().also { sessions.clear() }
        }
        if (remaining.isNotEmpty()) kotlin.concurrent.thread(name = "Connect session cleanup") {
            for (tls in remaining) runCatching { tls.close() }
        }
    }

    private fun relay(method: String, args: Map<*, *>, result: MethodChannel.Result) {
        if (method == "openRelay") {
            val binding = args.sessionBinding()
            val id = java.util.UUID.randomUUID().toString()
            synchronized(sessions) { check(!detached && relays.size < 4) }
            val device = ConnectIdentity.verify(binding.server)
            val socket = store.openRelay(binding, device, { synchronized(sessions) { check(!detached) } })
            try {
                synchronized(sessions) {
                    check(!detached)
                    relays[id] = Link(binding, socket)
                    result.success(id)
                }
            } catch (failure: Exception) {
                synchronized(sessions) { relays.remove(id) }
                socket.close()
                throw failure
            }
            return
        }
        require(args.keys == if (method == "writeRelay") setOf("id", "data") else setOf("id"))
        val id = args["id"] as String
        fun close() { synchronized(sessions) { relays.remove(id) }?.socket?.close() }
        if (method == "closeRelay") {
            close()
            return result.success(null)
        }
        val socket = synchronized(sessions) { checkNotNull(relays[id]).socket }
        if (method == "writeRelay") {
            try { socket.write(args["data"] as ByteArray) }
            catch (failure: Exception) { close(); throw failure }
            return result.success(null)
        }
        // Never block the serial messenger while the peer waits for a write.
        check(socket.reading.compareAndSet(false, true))
        readers.execute {
            val bytes = try { socket.read() } catch (_: Exception) {
                runCatching { close() }
                return@execute result.error("connect_relay", "Relay unavailable", null)
            }
            if (bytes == null) runCatching { close() }
            socket.reading.set(false)
            result.success(bytes)
        }
    }

    // The messenger's default background queue is serial. Never block the UI
    // on Keystore or TLS, including when an engine is detached mid-handshake.
    private fun handle(call: MethodCall, result: MethodChannel.Result) {
        if (call.method == "deviceModel") return result.success(Build.MODEL)
        if (call.method == "sdkInt") return result.success(Build.VERSION.SDK_INT)
        val empty = (call.arguments as? Map<*, *>)?.isEmpty() == true
        when (call.method) {
            "pushAvailable", "requestPushPermission", "configurePush" -> return result.success(false)
            "disablePush" -> return result.success(true)
            "consumePushTap" -> return result.success(null)
            "pushRegistrationStatus" -> return result.success("unsupported")
            "changeSessionPush" -> return result.error("unsupported", "Legacy push disabled", null)
            "brokerAvailable" -> return result.success(empty && NativePush.supported(activity))
            "brokerAuthorized" -> return result.success(empty && NativePush.supported(activity) && NativePush.permitted(activity))
            "requestBrokerPermission" -> {
                if (!empty || !NativePush.supported(activity)) return result.success(false)
                return activity.runOnUiThread { NativePush.request(activity, result) }
            }
            "prepareBroker", "commitBroker", "brokerState", "updateBroker", "clearBroker", "consumeBrokerTap" -> {
                val fallback = when (call.method) {
                    "commitBroker", "updateBroker", "clearBroker" -> false
                    else -> null
                }
                val args = call.arguments as? Map<*, *> ?: return result.success(fallback)
                synchronized(sessions) {
                    if (detached) return result.success(fallback)
                    brokerLane.execute {
                        val response = try {
                            synchronized(sessions) { check(!detached) }
                            NativePush.handle(activity, call.method, args)
                        } catch (_: Exception) { fallback }
                        // StandardMethodCodec copies Uint8List synchronously. Do not retain the SDK token.
                        val token = (response as? Map<*, *>)?.get("token") as? ByteArray
                        try {
                            synchronized(sessions) { result.success(if (detached) fallback else response) }
                        } finally { token?.fill(0) }
                    }
                }
                return
            }
        }
        if (Build.VERSION.SDK_INT < 29) return result.error("unsupported", "Requires Android 10", null)
        val args = call.arguments as? Map<*, *> ?: return result.error("invalid", null, null)
        val id = args["id"] as? String
        if (call.method in setOf("openRelay", "readRelay", "writeRelay", "closeRelay")) {
            try { relay(call.method, args, result) }
            catch (_: Exception) { result.error("connect_relay", "Relay unavailable", null) }
            return
        }
        var acknowledged = false
        try {
            val response = when (call.method) {
                "open", "openSession" -> {
                    synchronized(sessions) { check(!detached && sessions.size < 8) }
                    val tls = if (call.method == "openSession") {
                        val binding = args.sessionBinding()
                        val entry = ConnectIdentity.load(binding.server, create = false)
                        ConnectSessionTls(binding, entry.privateKey, entry.certificate as X509Certificate, store)
                    } else {
                        require(args.keys == setOf("serverId", "serverCertSha256", "create"))
                        val server = args.serverScope()
                        val entry = ConnectIdentity.load(server, args["create"] as Boolean)
                        ConnectPairTls(server, entry.privateKey, entry.certificate as X509Certificate) { store }
                    }
                    val first = tls.open() + ("id" to tls.id)
                    synchronized(sessions) {
                        check(!detached)
                        sessions[tls.id] = tls
                    }
                    first
                }
                "acceptStored" -> {
                    val tls = synchronized(sessions) { checkNotNull(sessions[id]) }
                    require(tls is ConnectPairTls)
                    tls.acceptStored(args) { accepted ->
                        // Detach may win while the worker verifies the staged record.
                        synchronized(sessions) {
                            check(!detached && sessions[id] === tls)
                            result.success(accepted)
                            acknowledged = true
                        }
                    }
                    return
                }
                "receive", "write" -> {
                    val tls = synchronized(sessions) { checkNotNull(sessions[id]) }
                    require(args.keys == setOf("id", "data"))
                    val data = args["data"] as ByteArray
                    if (call.method == "receive") tls.receive(data) else tls.write(data)
                }
                "rememberSession" -> {
                    synchronized(sessions) { check(!detached) }
                    store.remember(args, ConnectIdentity::verify)
                }
                "restoreSession" -> {
                    require(args.isEmpty())
                    synchronized(sessions) { check(!detached) }
                    store.restore(ConnectIdentity::verify)
                }
                "clearSession", "forgetDevice", "forgetUser" -> {
                    synchronized(sessions) { check(!detached) }
                    val exact = if (call.method == "clearSession") args.sessionBinding() else null
                    fun matches(binding: ConnectSessionBinding) = if (exact != null) binding.name == exact.name
                        else args["serverId"] == binding.server.id.toString() &&
                            args["serverCertSha256"] == binding.server.serverCertSha256 &&
                            (args["sessionId"] == binding.sessionId.toString() ||
                             args["accountId"] == binding.accountId.toString())
                    try {
                        if (exact != null) store.clear(exact) else store.forget(call.method, args)
                    } finally {
                        synchronized(sessions) {
                            relays.values.removeAll { link ->
                                matches(link.binding).also { if (it) runCatching { link.socket.close() } }
                            }
                            sessions.values.removeAll { tls ->
                                if (tls is ConnectSessionTls && matches(tls.binding)) {
                                    tls.close()
                                    true
                                } else false
                            }
                        }
                    }
                    null
                }
                "close" -> {
                    synchronized(sessions) { sessions.remove(id) }?.close()
                    null
                }
                else -> return result.notImplemented()
            }
            result.success(response)
        } catch (failure: Exception) {
            if (call.method in setOf("receive", "write", "acceptStored")) {
                val failed = synchronized(sessions) { sessions.remove(id) }
                runCatching { failed?.close() }
            }
            if (acknowledged) return
            val code = when (failure) {
                is SessionRejected -> "connect_session_rejected"
                is SessionUnavailable -> "connect_session_unavailable"
                else -> "connect_tls"
            }
            return result.error(code, "Connect TLS operation failed", null)
        }
    }
}
