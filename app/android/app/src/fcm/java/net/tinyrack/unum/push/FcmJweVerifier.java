package net.tinyrack.unum.push;

import com.nimbusds.jose.EncryptionMethod;
import com.nimbusds.jose.JWEAlgorithm;
import com.nimbusds.jose.JWEObject;
import com.nimbusds.jose.crypto.DirectDecrypter;
import com.nimbusds.jose.shaded.gson.Strictness;
import com.nimbusds.jose.shaded.gson.stream.JsonReader;
import com.nimbusds.jose.shaded.gson.stream.JsonToken;
import com.nimbusds.jose.util.Base64URL;
import java.io.IOException;
import java.io.StringReader;
import java.nio.ByteBuffer;
import java.nio.charset.StandardCharsets;
import java.util.HashMap;
import java.util.Map;
import java.util.UUID;
import java.util.function.LongSupplier;
import java.util.function.Supplier;
import javax.crypto.SecretKey;

/** The supplier returns the same immutable binding while opted in, null when disabled.
 * Replace it on any scope/key change. Never derive the binding from message data. */
final class FcmJweVerifier implements FcmIngress.Verifier<FcmJweVerifier.Event> {
    record Binding(UUID server, UUID account, UUID session, SecretKey pushKey) {
        @Override public String toString() { return "PushBinding"; }
    }

    record Event(long v, UUID eventId, UUID serverId, UUID accountId, UUID sessionId,
                 UUID conversationId, long revision, String event, Long elapsedMs,
                 long issuedAt, long expiresAt) {
        @Override public String toString() { return "PushEvent"; }
    }

    private final Supplier<Binding> current;
    private final LongSupplier unixSeconds;
    private final ReplayWindow replay;

    FcmJweVerifier(Supplier<Binding> current, LongSupplier unixSeconds, ReplayWindow replay) {
        this.current = current;
        this.unixSeconds = unixSeconds;
        this.replay = replay;
    }

    // No-arg window is deliberately memory-only for the host harness.
    static final class ReplayWindow {
        private final FcmReplay store;

        ReplayWindow() { this(new FcmReplay()); }
        ReplayWindow(FcmReplay store) { this.store = java.util.Objects.requireNonNull(store); }

        private boolean claim(Event e, LongSupplier clock, java.util.function.BooleanSupplier active)
                throws IOException {
            var scope = new FcmReplay.Scope(e.serverId, e.accountId, e.sessionId, e.conversationId);
            return store.claim(scope, e.eventId, e.revision, e.issuedAt, e.expiresAt, clock, active);
        }
    }

    @Override public Event verify(Map<String, String> data) {
        try {
            if (data == null || data.size() != 1) return null;
            String compact = data.get("jwe");
            if (compact == null || compact.length() > 4096) return null;
            Binding b = current.get();
            if (b == null || b.pushKey == null || !"AES".equals(b.pushKey.getAlgorithm())) return null;
            String[] parts = compact.split("\\.", -1);
            if (parts.length != 5 || !parts[1].isEmpty() || parts[2].length() != 16
                    || parts[4].length() != 22) return null;
            for (String part : parts) {
                if (!Base64URL.encode(new Base64URL(part).decode()).toString().equals(part)) return null;
            }
            Map<String, Object> header = fields(new Base64URL(parts[0]).decode());
            if (header.size() != 2 || !"dir".equals(header.get("alg"))
                    || !"A256GCM".equals(header.get("enc"))) return null;
            JWEObject jwe = JWEObject.parse(compact);
            if (!JWEAlgorithm.DIR.equals(jwe.getHeader().getAlgorithm())
                    || !EncryptionMethod.A256GCM.equals(jwe.getHeader().getEncryptionMethod())) return null;
            jwe.decrypt(new DirectDecrypter(b.pushKey));
            Event e = event(fields(jwe.getPayload().toBytes()));
            if (!e.serverId.equals(b.server) || !e.accountId.equals(b.account)
                    || !e.sessionId.equals(b.session) || current.get() != b) return null;
            return replay.claim(e, unixSeconds, () -> current.get() == b) && current.get() == b ? e : null;
        } catch (Exception rejected) {
            // Parser/provider errors can contain input. Never forward or log them.
            return null;
        }
    }

    // Nimbus 10.6 bundles this streaming reader. Reject duplicate names before map conversion.
    private static Map<String, Object> fields(byte[] bytes) throws IOException {
        String json = StandardCharsets.UTF_8.newDecoder().decode(ByteBuffer.wrap(bytes)).toString();
        Map<String, Object> values = new HashMap<>();
        try (JsonReader r = new JsonReader(new StringReader(json))) {
            r.setStrictness(Strictness.STRICT);
            r.beginObject();
            while (r.hasNext()) {
                String name = r.nextName();
                if (values.containsKey(name) || values.size() >= 11) throw new IOException();
                switch (r.peek()) {
                    case STRING -> values.put(name, r.nextString());
                    case NUMBER -> {
                        String n = r.nextString();
                        if (!n.matches("0|[1-9][0-9]*")) throw new IOException();
                        values.put(name, Long.parseLong(n));
                    }
                    case NULL -> { r.nextNull(); values.put(name, null); }
                    default -> throw new IOException();
                }
            }
            r.endObject();
            if (r.peek() != JsonToken.END_DOCUMENT) throw new IOException();
        }
        return values;
    }

    private static UUID id(Object value) {
        UUID id = UUID.fromString((String) value);
        if (!id.toString().equals(value)) throw new IllegalArgumentException();
        return id;
    }

    private static Event event(Map<String, Object> m) {
        Event e = new Event((Long) m.remove("v"), id(m.remove("event_id")), id(m.remove("server_id")),
                id(m.remove("account_id")), id(m.remove("session_id")), id(m.remove("conversation_id")),
                (Long) m.remove("revision"), (String) m.remove("event"), (Long) m.remove("elapsed_ms"),
                (Long) m.remove("issued_at"), (Long) m.remove("expires_at"));
        if (!m.isEmpty() || e.v != 1 || e.eventId.version() != 4 || e.eventId.variant() != 2
                || !("completed".equals(e.event) || "failed".equals(e.event) || "waiting".equals(e.event))) {
            throw new IllegalArgumentException();
        }
        return e;
    }
}
