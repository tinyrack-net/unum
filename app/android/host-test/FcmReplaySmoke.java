package net.tinyrack.unum.push;

import com.nimbusds.jose.*;
import com.nimbusds.jose.crypto.DirectEncrypter;
import java.nio.file.Files;
import java.nio.file.Path;
import java.util.Arrays;
import java.util.Map;
import java.util.UUID;
import java.util.stream.IntStream;
import javax.crypto.KeyGenerator;
import net.tinyrack.unum.push.FcmJweVerifier.Binding;

/** Synthetic host files only. Every delivery opens a fresh verifier and store. */
public final class FcmReplaySmoke {
    private static void check(boolean ok) { if (!ok) throw new AssertionError(); }

    private static Map<String, String> message(Binding b, UUID conversation, UUID id, int rev, int expiry)
            throws Exception {
        var payload = new Payload("""
                {"v":1,"event_id":"%s","server_id":"%s","account_id":"%s","session_id":"%s",
                "conversation_id":"%s","revision":%d,"event":"completed","issued_at":10,"expires_at":%d}
                """.formatted(id, b.server(), b.account(), b.session(), conversation, rev, expiry));
        var jwe = new JWEObject(new JWEHeader(JWEAlgorithm.DIR, EncryptionMethod.A256GCM), payload);
        jwe.encrypt(new DirectEncrypter(b.pushKey()));
        return Map.of("jwe", jwe.serialize());
    }

    private static boolean receive(Path dir, Binding b, Map<String, String> data, long now) {
        var window = new FcmJweVerifier.ReplayWindow(new FcmReplay(dir));
        return new FcmJweVerifier(() -> b, () -> now, window).verify(data) != null;
    }

    public static void main(String[] args) throws Exception {
        Path dir = Files.createTempDirectory("mock-fcm-");
        try {
            test(dir);
        } finally {
            for (String name : new String[]{"window", "checkpoint", "pending"}) Files.deleteIfExists(dir.resolve(name));
            Files.delete(dir);
        }
    }

    private static void test(Path dir) throws Exception {
        var gen = KeyGenerator.getInstance("AES");
        gen.init(256);
        var a = new Binding(UUID.randomUUID(), UUID.randomUUID(), UUID.randomUUID(), gen.generateKey());
        var b = new Binding(a.server(), a.account(), UUID.randomUUID(), a.pushKey());
        UUID c = UUID.randomUUID(), other = UUID.randomUUID(), id = UUID.randomUUID();
        var first = message(a, c, id, 1, 80);
        var next = message(a, c, UUID.randomUUID(), 3, 50);
        Path file = dir.resolve("window");
        check(!receive(dir, b, first, 20));
        check(!receive(dir, a, Map.of("jwe", "invalid"), 20));
        check(!Files.exists(file));
        check(receive(dir, a, first, 20));
        byte[] old = Files.readAllBytes(file);
        check(old.length == 16 + 96);
        check(!receive(dir, a, first, 21));
        check(!receive(dir, a, message(a, c, id, 2, 80), 21));
        check(!receive(dir, a, next, 19));
        check(Arrays.equals(old, Files.readAllBytes(file)));
        check(IntStream.range(0, 24).parallel().filter(i -> receive(dir, a, next, 30)).count() == 1);
        check(!receive(dir, a, message(a, c, UUID.randomUUID(), 2, 90), 55));
        var fresh = message(a, c, UUID.randomUUID(), 4, 90);
        byte[] good = Files.readAllBytes(file);
        Files.write(file, old);
        check(!receive(dir, a, fresh, 55));
        good[20] ^= 1;
        Files.write(file, good);
        check(!receive(dir, a, fresh, 55));
        Files.write(file, new byte[3]);
        check(!receive(dir, a, fresh, 55));
        Files.delete(file);
        check(!receive(dir, a, fresh, 55));
        var store = new FcmReplay(dir);
        store.clearAll();
        check(receive(dir, a, first, 20));
        var different = message(a, other, id, 1, 80);
        var session = message(b, c, id, 1, 80);
        check(receive(dir, a, different, 20) && receive(dir, b, session, 20));
        store.clearConversation(new FcmReplay.Scope(a.server(), a.account(), a.session(), c));
        check(receive(dir, a, first, 20) && !receive(dir, a, different, 20));
        store.clearSession(a.server(), a.account(), a.session());
        check(!receive(dir, b, session, 20) && receive(dir, a, different, 20));
        check(!receive(dir, a, different, 80));
        check(receive(dir, a, fresh, 80) && Files.size(file) == 16 + 96);
        Files.createDirectory(dir.resolve("pending"));
        check(!receive(dir, a, message(a, c, UUID.randomUUID(), 5, 90), 81));
        check(!receive(dir, a, fresh, 81));
        store.clearAll();
        check(Files.size(file) == 16);
        System.out.println("PASS restart, clock/snapshot rollback, 24-way race, corrupt/missing/IO, scope cleanup, expiry");
    }
}
