package net.tinyrack.unum.push

import android.content.Context
import com.google.android.gms.tasks.Tasks
import com.google.firebase.FirebaseApp
import com.google.firebase.FirebaseOptions
import com.google.firebase.messaging.FirebaseMessaging
import java.util.concurrent.TimeUnit

internal class AndroidPushTokens(private val context: Context) : PushTokens {
    companion object {
        // Resource discovery is not initialization. There is no embedded project,
        // fallback sender ID, Google Services Gradle plugin or automatic provider.
        fun configured(context: Context) = runCatching {
            val options = FirebaseOptions.fromResource(context) ?: return@runCatching false
            !options.apiKey.isNullOrBlank() && !options.projectId.isNullOrBlank() &&
                !options.applicationId.isBlank() && !options.gcmSenderId.isNullOrBlank()
        }.getOrDefault(false)
    }

    // Tasks.await timeout does not cancel SDK work. Never start a second operation
    // while issuance/deletion may still be pending in this process.
    private var operation: com.google.android.gms.tasks.Task<*>? = null

    override fun current(active: () -> Boolean): String {
        check(operation?.isComplete != false && configured(context) && active())
        val app = checkNotNull(FirebaseApp.initializeApp(context))
        check(app.name == FirebaseApp.DEFAULT_APP_NAME && app.options == FirebaseOptions.fromResource(context))
        check(active())
        val messaging = FirebaseMessaging.getInstance()
        messaging.isAutoInitEnabled = false
        check(active())
        return Tasks.await(messaging.token.also { operation = it }, 20, TimeUnit.SECONDS)
    }

    override fun deleteIfInitialized() {
        // A logout after process death must not initialize Firebase just for cleanup.
        if (FirebaseApp.getApps(context).none { it.name == FirebaseApp.DEFAULT_APP_NAME }) return
        val messaging = FirebaseMessaging.getInstance()
        messaging.isAutoInitEnabled = false
        // A timed-out issuance may still succeed after revocation. Chain cleanup
        // behind it and block new issuance until the cleanup task has settled.
        val previous = operation
        val deletion = if (previous != null && !previous.isComplete) {
            previous.continueWithTask { messaging.deleteToken() }
        } else messaging.deleteToken()
        operation = deletion
        // Local revocation is complete. Do not block clearBroker on provider network I/O.
    }
}
