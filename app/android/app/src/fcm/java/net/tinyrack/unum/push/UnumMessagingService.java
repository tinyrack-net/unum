package net.tinyrack.unum.push;

import android.content.Intent;
import com.google.firebase.messaging.FirebaseMessagingService;
import com.google.firebase.messaging.RemoteMessage;
import net.tinyrack.unum.NativePush;

public final class UnumMessagingService extends FirebaseMessagingService {
    // The SDK can display notification payloads before onMessageReceived. Only
    // forward data-only deliveries and the SDK token-change signal.
    @Override public void handleIntent(Intent intent) {
        if ("com.google.firebase.messaging.NEW_TOKEN".equals(intent.getAction())) {
            super.handleIntent(intent);
            return;
        }
        if (!"com.google.android.c2dm.intent.RECEIVE".equals(intent.getAction())) return;
        var extras = intent.getExtras();
        if (extras == null || !extras.containsKey("jwe")) return;
        for (String k : extras.keySet()) {
            if (k.startsWith("gcm.n.") || k.startsWith("gcm.notification.") || k.startsWith("google.c.a.")) return;
        }
        super.handleIntent(intent);
    }

    @Override public void onNewToken(String ignored) {
        NativePush.tokenChanged(this);
    }

    @Override public void onMessageReceived(RemoteMessage message) {
        if (message.getNotification() == null) NativePush.receive(this, message.getData());
    }
}
