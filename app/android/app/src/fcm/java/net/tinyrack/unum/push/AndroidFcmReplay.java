package net.tinyrack.unum.push;

import android.content.Context;

/** Opt-in only. Keep the store for logout/revocation; invalidate the binding before clearing. */
final class AndroidFcmReplay {
    private AndroidFcmReplay() {}

    static FcmReplay open(Context context) {
        return new FcmReplay(context.getNoBackupFilesDir().toPath().resolve("connect-fcm-replay"));
    }
}
