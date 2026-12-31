package net.tinyrack.unum

import android.Manifest
import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.os.Build
import io.flutter.plugin.common.MethodChannel
import net.tinyrack.unum.push.AndroidPushTokens
import net.tinyrack.unum.push.PushLifecycle
import net.tinyrack.unum.push.PushRegistry
import net.tinyrack.unum.push.PushDelivery
import net.tinyrack.unum.push.UnumMessagingService
import net.tinyrack.unum.push.AndroidBrokerKeys
import net.tinyrack.unum.push.BrokerScope
import java.util.UUID
import java.util.concurrent.atomic.AtomicReference

internal object NativePush {
    fun supported(context: Context) = Build.VERSION.SDK_INT >= 35 && AndroidPushTokens.configured(context)

    private class Broker(context: Context) {
        private val keys = AndroidBrokerKeys()
        val tokens = AndroidPushTokens(context)
        private val store = PushRegistry(context.noBackupFilesDir.toPath().resolve("unum-broker-v2"), keys)
        private val now = { System.currentTimeMillis() / 1000 }
        private val allowed = { permitted(context) }
        val lifecycle = PushLifecycle(tokens, keys, store, now, allowed)
        val delivery = PushDelivery.android(context, store, now, allowed)
    }

    private var instance: Broker? = null
    private fun broker(context: Context) = instance ?: Broker(context.applicationContext).also { instance = it }

    @JvmStatic
    @Synchronized
    fun tokenChanged(context: Context) {
        if (!supported(context)) return
        runCatching {
            if (broker(context).lifecycle.changed(true)) visible.forEach { it.brokerTokenChanged() }
        }
    }

    private const val channel = "unum.connect.v1"
    private const val code = 0x5621
    private const val action = "net.tinyrack.unum.CONNECT_TAP"
    private val ticket = AtomicReference<UUID?>()
    private val visible = java.util.concurrent.ConcurrentHashMap.newKeySet<UnumActivity>()
    private var waiting: Pair<UnumActivity, MethodChannel.Result>? = null

    fun permitted(context: Context): Boolean {
        val nm = context.getSystemService(NotificationManager::class.java)
        return (Build.VERSION.SDK_INT < 33 || context.checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) ==
            PackageManager.PERMISSION_GRANTED) && nm.areNotificationsEnabled() &&
            nm.getNotificationChannel(channel)?.importance != NotificationManager.IMPORTANCE_NONE
    }

    fun request(activity: UnumActivity, result: MethodChannel.Result) {
        if (activity !in visible || waiting != null || activity.isFinishing || activity.isDestroyed) return result.success(false)
        if (Build.VERSION.SDK_INT < 33 || activity.checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) ==
            PackageManager.PERMISSION_GRANTED) return result.success(permitted(activity))
        waiting = activity to result
        try {
            activity.requestPermissions(arrayOf(Manifest.permission.POST_NOTIFICATIONS), code)
        } catch (_: Exception) {
            waiting = null
            result.success(false)
        }
    }

    fun permission(activity: UnumActivity, request: Int): Boolean {
        val pending = waiting ?: return false
        if (request != code || pending.first !== activity) return false
        waiting = null
        pending.second.success(permitted(activity))
        return true
    }

    fun foreground(activity: UnumActivity, value: Boolean) {
        if (!value) { visible.remove(activity); return }
        visible.add(activity)
        // Flutter refreshes updateBroker on resume after restoring the active scope.
        // A rotation before that point is retained, not signalled to an unready engine.
    }

    fun detach(activity: UnumActivity) {
        visible.remove(activity)
        waiting?.takeIf { it.first === activity }?.let { waiting = null; it.second.success(false) }
    }

    fun launch(activity: UnumActivity, intent: Intent?): Boolean {
        if (Build.VERSION.SDK_INT < 29 || intent?.action != action) return false
        val id = intent.identifier ?: return false
        val value = runCatching { UUID.fromString(id) }.getOrNull() ?: return false
        if (id != value.toString() || value.version() != 4) return false
        ticket.set(value)
        return true
    }

    private fun components(context: Context, enable: Boolean) {
        val state = if (enable) PackageManager.COMPONENT_ENABLED_STATE_ENABLED else PackageManager.COMPONENT_ENABLED_STATE_DISABLED
        val service = ComponentName(context, UnumMessagingService::class.java)
        val receiver = ComponentName(context, "com.google.firebase.iid.FirebaseInstanceIdReceiver")
        for (name in if (enable) listOf(service, receiver) else listOf(receiver, service)) {
            val pm = context.packageManager
            if (pm.getComponentEnabledSetting(name) != state) {
                pm.setComponentEnabledSetting(name, state, PackageManager.DONT_KILL_APP)
            }
        }
    }

    @Synchronized
    fun handle(activity: UnumActivity, method: String, args: Map<*, *>): Any? {
        val context = activity.applicationContext
        if (!supported(context) && method != "clearBroker" && method != "brokerState") {
            return if (method == "commitBroker" || method == "updateBroker") false else null
        }
        if (Build.VERSION.SDK_INT < 35) return if (method == "clearBroker") true else null
        val service = broker(context)
        val lifecycle = service.lifecycle
        val nm = context.getSystemService(NotificationManager::class.java)
        return when (method) {
            "prepareBroker" -> {
                if (args["consent"] != "push-v2" || !permitted(context)) return null
                nm.createNotificationChannel(NotificationChannel(channel, "Unum", NotificationManager.IMPORTANCE_DEFAULT))
                lifecycle.prepare(args)
            }
            "commitBroker" -> {
                if (!lifecycle.commit(args)) return false
                try {
                    components(context, true)
                    check(permitted(context))
                    ticket.set(null)
                    nm.cancel(code)
                    true
                } catch (_: Exception) {
                    lifecycle.clear(BrokerScope.parse(args.filterKeys { it in setOf("serverId", "accountId", "sessionId") }))
                    components(context, false)
                    false
                }
            }
            "brokerState" -> lifecycle.state(BrokerScope.parse(args))
            "updateBroker" -> lifecycle.update(args).also { updated ->
                if (updated && activity in visible && lifecycle.changed(false)) activity.brokerTokenChanged()
            }
            "consumeBrokerTap" -> {
                val scope = BrokerScope.parse(args)
                val id = ticket.get() ?: return null
                service.delivery.consume(scope, id)?.also { ticket.compareAndSet(id, null) }
            }
            "clearBroker" -> {
                if (lifecycle.clear(BrokerScope.parse(args))) {
                    ticket.set(null)
                    nm.cancel(code)
                    components(context, false)
                    runCatching { service.tokens.deleteIfInitialized() }
                }
                true
            }
            else -> null
        }
    }

    @JvmStatic
    @Synchronized
    fun receive(context: Context, data: Map<String, String>) {
        if (!supported(context)) return
        try {
            broker(context).delivery.receive(data, { visible.isNotEmpty() }) { id, seconds ->
                val intent = Intent(context, MainActivity::class.java).setAction(action).setIdentifier(id.toString())
                    .addFlags(Intent.FLAG_ACTIVITY_CLEAR_TOP or Intent.FLAG_ACTIVITY_SINGLE_TOP)
                val tap = PendingIntent.getActivity(context, code, intent, PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_ONE_SHOT)
                val notice = Notification.Builder(context, channel).setSmallIcon(context.applicationInfo.icon)
                    .setVisibility(Notification.VISIBILITY_PRIVATE).setContentTitle("Unum")
                    .setContentText(context.getString(R.string.connect_update)).setAutoCancel(true)
                    .setTimeoutAfter(seconds * 1000).setContentIntent(tap).build()
                if (permitted(context) && visible.isEmpty()) context.getSystemService(NotificationManager::class.java).notify(code, notice)
            }
        } catch (_: Exception) { /* Reject silently. Never log incoming or decrypted data. */ }
    }
}
