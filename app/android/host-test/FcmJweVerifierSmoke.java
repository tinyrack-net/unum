package net.tinyrack.unum.push;

import com.nimbusds.jose.*;
import com.nimbusds.jose.crypto.DirectEncrypter;
import com.nimbusds.jose.util.Base64URL;
import java.util.Map;
import java.util.UUID;
import java.util.concurrent.atomic.AtomicInteger;
import java.util.stream.IntStream;
import javax.crypto.KeyGenerator;
import javax.crypto.SecretKey;

// Host-only: no Firebase, device, stored keys or network.
public final class FcmJweVerifierSmoke {
    private static void check(boolean ok) {
        if (!ok) throw new AssertionError();
    }

    private static String encrypt(String json, SecretKey key) throws Exception {
        var jwe = new JWEObject(new JWEHeader(JWEAlgorithm.DIR, EncryptionMethod.A256GCM), new Payload(json));
        jwe.encrypt(new DirectEncrypter(key));
        return jwe.serialize();
    }

    public static void main(String[] args) throws Exception {
        var gen = KeyGenerator.getInstance("AES");
        gen.init(256);
        var b = new FcmJweVerifier.Binding(UUID.randomUUID(), UUID.randomUUID(), UUID.randomUUID(), gen.generateKey());
        var id = UUID.randomUUID();
        String json = """
                {"v":1,"event_id":"%s","server_id":"%s","account_id":"%s","session_id":"%s",
                "conversation_id":"%s","revision":6,"event":"waiting","issued_at":100,"expires_at":160}
                """.formatted(id, b.server(), b.account(), b.session(), UUID.randomUUID());
        String token = encrypt(json, b.pushKey());
        var data = Map.of("jwe", token);
        var window = new FcmJweVerifier.ReplayWindow();
        var verifier = new FcmJweVerifier(() -> b, () -> 100, window);
        check(verifier.verify(Map.of("jwe", token, "extra", "x")) == null);
        check(verifier.verify(Map.of("jwe", "bad")) == null);
        check(verifier.verify(Map.of("jwe", encrypt(json, gen.generateKey()))) == null);
        int tag = token.lastIndexOf('.') + 1;
        String changed = token.substring(0, tag) + (token.charAt(tag) == 'A' ? 'B' : 'A') + token.substring(tag + 1);
        check(verifier.verify(Map.of("jwe", changed)) == null);
        for (String pair : new String[]{"A256KW:A256GCM", "dir:A128GCM"}) {
            String[] fields = pair.split(":");
            String h = "{\"alg\":\"%s\",\"enc\":\"%s\"}".formatted(fields[0], fields[1]);
            check(verifier.verify(Map.of("jwe", Base64URL.encode(h) + token.substring(token.indexOf('.')))) == null);
        }
        for (String invalid : new String[]{json.replace("\"v\":1", "\"v\":2"),
                json.replace("{", "{\"v\":1,"), json.replace("{", "{\"title\":\"한글\","),
                json.replace("waiting", "running"), json.replace(":6,", ":6.0,"),
                json.replace(id.toString(), new UUID(0, 0).toString()),
                json.replace(b.server().toString(), UUID.randomUUID().toString()),
                json.replace(b.account().toString(), UUID.randomUUID().toString()),
                json.replace(b.session().toString(), UUID.randomUUID().toString())}) {
            check(verifier.verify(Map.of("jwe", encrypt(invalid, b.pushKey()))) == null);
        }
        for (long now : new long[]{99, 160}) {
            check(new FcmJweVerifier(() -> b, () -> now, window).verify(data) == null);
        }
        var calls = new AtomicInteger();
        check(new FcmJweVerifier(() -> calls.getAndIncrement() == 0 ? b : null, () -> 100, window).verify(data) == null);
        check(new FcmJweVerifier(() -> null, () -> 100, window).verify(data) == null);
        var delivered = new AtomicInteger();
        var ingress = new FcmIngress<>(() -> true, verifier, e -> {
            check(e.eventId().equals(id) && e.elapsedMs() == null && e.revision() == 6);
            delivered.incrementAndGet();
        });
        ingress.receive(true, data);
        check(delivered.get() == 0);
        IntStream.range(0, 16).parallel().forEach(i -> ingress.receive(false, data));
        check(delivered.get() == 1);
        check(verifier.verify(Map.of("jwe", encrypt(json.replace(":6,", ":7,"), b.pushKey()))) == null);
        String next = json.replace(id.toString(), UUID.randomUUID().toString());
        check(verifier.verify(Map.of("jwe", encrypt(next, b.pushKey()))) == null);
        check(verifier.verify(Map.of("jwe", encrypt(next.replace(":6,", ":5,"), b.pushKey()))) == null);
        next = next.replace(":6,", ":7,\"elapsed_ms\":1234,").replace("waiting", "completed");
        check(verifier.verify(Map.of("jwe", encrypt(next, b.pushKey()))).elapsedMs() == 1234);
        System.out.println("PASS Nimbus JWE: policy, auth, wire, scope, time, consent, concurrent replay, revisions");
    }
}
