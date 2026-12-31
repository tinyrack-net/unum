# Connect notification verifier (M2)

Run `bash verify.sh /absolute/path/to/JOSESwift-3.0.0` on macOS with Xcode.
The local source tree is read only. The script builds the library separately
for host synthetic tests and the unsigned iOS 15 arm64 extension link. No
Runner target, provisioning, registration or notification delivery is involved.

The extension now loads only its dedicated notification item after checking the
registered access group. The Runner's default Keychain group must never appear
in extension entitlements. The item is device-only and unavailable while locked;
missing consent, key, replay state or a matching authenticated event results in
a generic message. Replay files are private to the extension, not an App Group.
An unsigned build checks these inputs, not signed access rights or device delivery.

The APNs alert itself must already be generic (the OS can display it without
running the service). Only `aps` and one custom `jwe` field are supported.
Never use incoming display text, include plaintext in userInfo, or log errors.

## FilePushReplayStore

Supply an existing, stable, trusted app-private directory URL and a local device
UUID. Only on a new grant, call `provision(root:device:)` and retain the returned
`generation` with the grant. On restart use `init(root:device:generation:)` with
those same values. Never provision on a read error. Invalidate `current` before
`dispose()` and rotate credentials before issuing a new grant. Do not re-enter
the store from callbacks: transactions and disposal lock the root directory.

Each device has a private backup-excluded directory. The atomic snapshot contains
only replay metadata, with complete file protection on iOS (locked/unavailable
means generic). Its checksum detects accidental corruption, not hostile rewrites
or rollback of the entire directory. No container discovery or production wiring.
