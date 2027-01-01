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

## Unsigned Release and manual re-signing

The normal `flutter build ios --release --no-codesign` and `VERSION=… bash
scripts/release/ios.sh` flow does not opt into APNs. To prepare the production
variant set `FLUTTER_XCODE_UNUM_APNS=YES` for **both** commands. Only Release
selects the two Production.entitlements files and defines Swift `UNUM_APNS`.
Simulator and Catalyst stay off. An unsigned binary cannot register: the
signing prefix is absent. Registration also needs server capability and user
consent. No signing assets are distributed.

For the APNs variant use an authorized iOS distribution identity and two
matching device distribution profiles, not Developer ID. Verify both profiles
cover the device, certificate, validity period, same Team ID and App ID prefix,
and authorize the following identifiers and groups (with that prefix):

* `net.tinyrack.unum`: production Push Notifications; private app group and
  `net.tinyrack.unum.push` keychain access.
* `net.tinyrack.unum.ConnectNotification`: own private group and only the
  same push group. Never grant it the Runner login group or `aps-environment`.

Verify the IPA checksum and extract it into a fresh empty directory. From the
matching repository revision run `python3 app/ios/ConnectNotification/prepare_resign.py
/path/to/Payload APP_ID_PREFIX TEAM_ID` (no trailing dots). This expands the
unsigned Info.plist group values and writes two entitlement files **beside**
Payload. It neither reads profiles nor signs. Check each file against its own
profile. Copy each profile as `embedded.mobileprovision` inside its own bundle.
Sign nested frameworks and dylibs first, then `PlugIns/ConnectNotification.appex`
with ConnectNotification.entitlements, finally Runner.app with Runner.entitlements.
Do not use recursive signing or copy the app entitlements into the extension.
Verify both with `codesign --verify --strict`, inspect signed entitlements and
both Info.plists for exact agreement, then zip only Payload. Do not install if
any check fails. Unsigned checks cannot prove on-device delivery or access.
