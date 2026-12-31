package net.tinyrack.unum.push;

import java.util.ArrayList;
import java.util.List;
import java.util.Map;

// Host only. No Android, Firebase, network, or credentials.
public final class FcmIngressSmoke {
    private enum Verified { EVENT }
    private boolean optedIn;
    private int attempts;
    private final List<Verified> delivered = new ArrayList<>();

    private Verified mockVerify(Map<String, String> data) {
        attempts++;
        return switch (data.get("fixture")) {
            case "accepted" -> Verified.EVENT;
            case "malformed" -> throw new IllegalArgumentException();
            case "revoked" -> {
                optedIn = false;
                yield Verified.EVENT;
            }
            default -> null;
        };
    }

    private void run() {
        var ingress = new FcmIngress<>(() -> optedIn, this::mockVerify, delivered::add);
        var accepted = Map.of("fixture", "accepted");
        FcmIngress.disabled().receive(false, accepted);
        ingress.receive(false, accepted);
        optedIn = true;
        ingress.receive(true, accepted);
        ingress.receive(false, Map.of());
        ingress.receive(false, null);
        if (attempts != 0) throw new AssertionError("unexpected verification");
        ingress.receive(false, Map.of("fixture", "rejected"));
        ingress.receive(false, Map.of("fixture", "malformed"));
        ingress.receive(false, Map.of("fixture", "revoked"));
        if (attempts != 3 || !delivered.isEmpty()) throw new AssertionError("unsafe delivery");
        optedIn = true;
        ingress.receive(false, accepted);
        if (!delivered.equals(List.of(Verified.EVENT))) throw new AssertionError("missing event");
        System.out.println("FCM ingress mock passed");
    }

    public static void main(String[] args) {
        new FcmIngressSmoke().run();
    }
}
