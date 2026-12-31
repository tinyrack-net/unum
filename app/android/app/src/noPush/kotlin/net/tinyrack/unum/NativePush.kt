package net.tinyrack.unum

import android.content.Intent
import io.flutter.plugin.common.MethodChannel

// Both default distributions compile this stub instead of any messaging code.
internal object NativePush {
    fun permitted(context: android.content.Context) = false
    fun supported(context: android.content.Context) = false
    fun request(activity: UnumActivity, result: MethodChannel.Result) = result.success(false)
    fun launch(activity: UnumActivity, intent: Intent?) = false
    fun foreground(activity: UnumActivity, value: Boolean) {}
    fun detach(activity: UnumActivity) {}
    fun permission(activity: UnumActivity, code: Int) = false
    fun handle(activity: UnumActivity, method: String, args: Map<*, *>): Any? = when (method) {
        "clearBroker" -> true
        "commitBroker", "updateBroker" -> false
        else -> null
    }
}
