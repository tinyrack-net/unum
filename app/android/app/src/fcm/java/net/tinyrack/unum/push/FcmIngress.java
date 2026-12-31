package net.tinyrack.unum.push;

import java.util.Map;

/** Data-only boundary. Only the verifier's typed result may leave this adapter. */
final class FcmIngress<T> {
    interface Consent { boolean allowed(); }
    interface Verifier<T> {
        // Return null on rejection. Must authenticate and validate scope and freshness.
        T verify(Map<String, String> untrusted);
    }
    interface Sink<T> { void accept(T verified); }

    private final Consent consent;
    private final Verifier<T> verifier;
    private final Sink<T> sink;

    FcmIngress(Consent consent, Verifier<T> verifier, Sink<T> sink) {
        this.consent = consent;
        this.verifier = verifier;
        this.sink = sink;
    }

    static FcmIngress<Void> disabled() {
        return new FcmIngress<>(() -> false, data -> null, ignored -> {});
    }

    void receive(boolean hasNotification, Map<String, String> data) {
        if (hasNotification || data == null || data.isEmpty() || !consent.allowed()) return;
        T verified;
        try {
            verified = verifier.verify(data);
        } catch (RuntimeException rejected) {
            // Never log payloads or verifier diagnostics from untrusted input.
            return;
        }
        if (verified != null && consent.allowed()) sink.accept(verified);
    }
}
