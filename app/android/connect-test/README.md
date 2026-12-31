# Android Connect probe (offline build, not an app flavor)

Run `python app/android/connect-test/build.py` from the repository root on Windows.
Requires JDK 21 on PATH, ANDROID_HOME with platform and build tools 36.0.0,
Flutter on PATH with the android-x64 embedding cache and existing Gradle caches
(9.5.0-all, Kotlin stdlib 2.2.10, lifecycle-common 2.7.0, jspecify 1.0.0,
webkit 1.14.0). The builder never invokes Flutter, Gradle, adb or an emulator.
It produces a uniquely named, self-targeted testOnly APK in out/ and verifies
its temporary signature. No launcher, backup, permissions or network sockets.

`scripts/android_native.py` builds play debug from integration_test/android_test.dart
and replaces net.tinyrack.unum. Its location, keyboard, pod, chat and Files
checks are unrelated. Do not run its install/exercise path for this probe.
For a separately authorized run require the same dedicated emulator lock,
exact AVD name and pinned transport checks as the adapter, boot complete,
user 0 and a never-installed fresh package (no replacement). Target only
`<generated package>/net.tinyrack.unum.ConnectProbe`. No arguments runs the
original single-process suite once. Expect status PASS
and result -1. Stop on a prompt or failure. Only the disposable test package
can be removed after testing, with authorization. Never clear the app.

The unchanged main/play/noPush Kotlin sources are compiled together. The probe
calls the native types used by UnumActivity → ConnectTlsChannel, not Flutter,
Marionette or Firebase. TLS 1.3 runs between two in-memory engines with separate
AndroidKeyStore identities. Tests cover non-exportable handles, signed identity,
claim/poll, sanitized registration, cancellation before acceptance, authenticated
UCA1 and split UCR1/UCO1, encrypted reference re-open, corruption rejection,
forgetDevice/forgetUser/clear and alias cleanup. The server is synthetic;
there is no real /api/me, UI, MethodChannel, relay, push, hardware attestation,
device reboot or physical-device coverage.

## Two-process extension (requires separate emulator authorization)

`python app/android/connect-test/run_cold.py --run-unum-test` builds a new APK,
locks the dedicated AVD, pins its current serial and transport, checks API 36 and user 0,
installs with -t -R and runs register then resume. Each invocation requires a
new package. No retry, uninstall, force-stop, device setup or logcat access.
Only this run's status and PIDs are recorded in out/<package>/cold.log.

Register runs the original checks and persists a fresh synthetic registration.
The peer handoff stores only PID, public IDs, certificate hashes and SHA-256 of
the expected synthetic UCA1. Resume requires a different PID, restores the
registration without creating keys or pairing, checks that prior approval did
not survive in memory, performs fresh mTLS, validates the UCA1 digest and split
UCO1, then exchanges application bytes in both directions. Success requires
session cleanup and removal of the test aliases and peer handoff. The package
and one-shot markers remain. An interrupted test may leave synthetic state;
never resume an uncertain run or touch an existing installation.

## Android ↔ Rust TestApp (separate testOnly APK)

From the Windows repository root, build the ignored test with
`cargo test --offline --locked -p unum-core --bin unum-server --no-run`.
Only with explicit authorization run `python app/android/connect-test/run_rust.py --run-unum-test target/debug/deps/unum_server-<hash>.exe` using the test executable just reported.
This variant uses a distinct rustprobe package and INTERNET only. The default
build and cold probe do not include RustProbe or request INTERNET. The same
lock, transport, AVD, boot and user checks as run_cold.py apply. The driver
never replaces or uninstalls a package. Use only disposable synthetic data.

The Rust fixture binds a random IPv4 loopback port; the Android carrier uses
only the emulator host alias, numeric 10.0.2.2, without DNS or proxy. Public
certificate pins are exchanged over the host driver. A separate pinned mTLS
control connection takes the place of QR delivery and carries the one-use
invite in memory. The actual pair and session connections each perform new
TLS 1.3 handshakes using the Android Keystore key and Rust peer verification.
The simulated approver checks the claimed fingerprint in the real store.
The Android client checks the sanitized registration, UCO1, mux response and
account identity before remembering the registration. The server validates
the returned account and session IDs, revokes in the live owner scope and
waits for the active session to end. No real service, outer WebSocket,
Flutter UI, relay, push or administrator HTTP endpoint is exercised.
Only phase status goes to out/<package>/rust.log. Stop on failure; synthetic
state can survive in an interrupted test package. Never re-run it in place.
