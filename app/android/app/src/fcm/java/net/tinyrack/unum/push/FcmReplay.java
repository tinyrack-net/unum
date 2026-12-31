package net.tinyrack.unum.push;

import java.io.IOException;
import java.nio.ByteBuffer;
import java.nio.channels.FileChannel;
import java.nio.file.Files;
import java.nio.file.Path;
import java.security.MessageDigest;
import java.security.NoSuchAlgorithmException;
import java.util.ArrayList;
import java.util.Objects;
import java.util.UUID;
import java.util.function.BooleanSupplier;
import java.util.function.LongSupplier;
import java.util.function.Predicate;
import static java.nio.file.StandardCopyOption.*;
import static java.nio.file.StandardOpenOption.*;

/** Private no-backup directory only. No notification content, key, token or ciphertext. */
final class FcmReplay {
    record Scope(UUID server, UUID account, UUID session, UUID conversation) {}
    private record Row(Scope scope, UUID id, long revision, long expires) {}
    private static final int MAGIC = 0x46434d01, MAX = 4096, HEADER = 16, ROW = 96;
    private static final Object LOCAL = new Object();
    private final Path dir;
    private final State memory;

    FcmReplay() { dir = null; memory = new State(); }
    FcmReplay(Path dir) { this.dir = Objects.requireNonNull(dir); memory = null; }

    private static final class State {
        long watermark;
        final ArrayList<Row> rows = new ArrayList<>();
    }

    // Called only after authentication, closed-schema checks and current binding checks.
    boolean claim(Scope scope, UUID id, long revision, long issued, long expires,
                  LongSupplier clock, BooleanSupplier active) throws IOException {
        return update(false, state -> {
            long now = clock.getAsLong();
            if (!active.getAsBoolean() || now < issued || now >= expires || now < state.watermark) return false;
            long until = expires;
            int live = 0;
            for (Row row : state.rows) {
                if (row.expires <= now) continue;
                live++;
                if (!row.scope.equals(scope)) continue;
                if (row.id.equals(id) || row.revision >= revision) return false;
                // A shorter-lived successor must not reopen the previous revision window.
                until = Math.max(until, row.expires);
            }
            if (live >= MAX) return false;
            state.rows.removeIf(row -> row.expires <= now);
            state.rows.add(new Row(scope, id, revision, until));
            state.watermark = now;
            return true;
        });
    }

    // Revoke the current binding first. Callers must handle cleanup errors, never reuse old keys.
    void clearSession(UUID server, UUID account, UUID session) throws IOException {
        update(false, state -> state.rows.removeIf(row -> row.scope.server.equals(server)
                && row.scope.account.equals(account) && row.scope.session.equals(session)));
    }

    void clearConversation(Scope scope) throws IOException {
        update(false, state -> state.rows.removeIf(row -> row.scope.equals(scope)));
    }

    // Explicit global opt-out only. Also usable when a corrupt snapshot cannot be scoped safely.
    void clearAll() throws IOException {
        update(true, state -> { state.rows.clear(); state.watermark = 0; return true; });
    }

    private boolean update(boolean reset, Predicate<State> change) throws IOException {
        synchronized (LOCAL) {
            if (memory != null) return change.test(memory);
            Files.createDirectories(dir);
            Path snapshot = dir.resolve("window"), pending = dir.resolve("pending");
            // Stable process lock doubles as a SHA-256 checkpoint. A crash between replacement
            // and checkpoint, or restoration of just the snapshot, fails closed. Not a MAC or
            // protection against rollback of the entire private directory.
            try (FileChannel anchor = FileChannel.open(dir.resolve("checkpoint"), CREATE, READ, WRITE);
                 var lock = anchor.lock()) {
                State state = new State();
                if (!reset) {
                    if (anchor.size() == 32) {
                        ByteBuffer expected = ByteBuffer.allocate(32);
                        while (expected.hasRemaining()) if (anchor.read(expected) <= 0) throw new IOException();
                        long size = Files.size(snapshot);
                        if (size < HEADER || size > HEADER + MAX * ROW) throw new IOException();
                        byte[] bytes = Files.readAllBytes(snapshot);
                        if (!MessageDigest.isEqual(expected.array(), digest(bytes))) throw new IOException();
                        state = decode(bytes);
                    } else if (anchor.size() != 0 || !Files.notExists(snapshot)) {
                        throw new IOException();
                    }
                }
                if (!change.test(state)) return false;
                byte[] bytes = encode(state);
                try {
                    try (FileChannel out = FileChannel.open(pending, CREATE, WRITE, TRUNCATE_EXISTING)) {
                        write(out, bytes);
                    }
                    Files.move(pending, snapshot, ATOMIC_MOVE, REPLACE_EXISTING);
                    anchor.position(0);
                    anchor.truncate(32);
                    write(anchor, digest(bytes));
                    return true;
                } finally {
                    Files.deleteIfExists(pending);
                }
            }
        }
    }

    private static void write(FileChannel out, byte[] data) throws IOException {
        ByteBuffer buf = ByteBuffer.wrap(data);
        while (buf.hasRemaining()) out.write(buf);
        out.force(true);
    }

    private static byte[] digest(byte[] bytes) {
        try { return MessageDigest.getInstance("SHA-256").digest(bytes); }
        catch (NoSuchAlgorithmException unavailable) { throw new IllegalStateException(); }
    }

    private static byte[] encode(State state) {
        ByteBuffer b = ByteBuffer.allocate(HEADER + state.rows.size() * ROW);
        b.putInt(MAGIC).putLong(state.watermark).putInt(state.rows.size());
        for (Row r : state.rows) {
            put(b, r.scope.server);
            put(b, r.scope.account);
            put(b, r.scope.session);
            put(b, r.scope.conversation);
            put(b, r.id);
            b.putLong(r.revision).putLong(r.expires);
        }
        return b.array();
    }

    private static State decode(byte[] bytes) throws IOException {
        ByteBuffer b = ByteBuffer.wrap(bytes);
        if (b.getInt() != MAGIC) throw new IOException();
        State state = new State();
        state.watermark = b.getLong();
        int count = b.getInt();
        if (state.watermark < 0 || count < 0 || count > MAX || b.remaining() != count * ROW) throw new IOException();
        while (b.hasRemaining()) {
            Scope scope = new Scope(get(b), get(b), get(b), get(b));
            Row row = new Row(scope, get(b), b.getLong(), b.getLong());
            if (row.revision < 0 || row.expires <= state.watermark || row.id.version() != 4
                    || row.id.variant() != 2) throw new IOException();
            state.rows.add(row);
        }
        return state;
    }

    private static void put(ByteBuffer b, UUID id) {
        b.putLong(id.getMostSignificantBits()).putLong(id.getLeastSignificantBits());
    }
    private static UUID get(ByteBuffer b) { return new UUID(b.getLong(), b.getLong()); }
}
