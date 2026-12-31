#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
headers="$FLUTTER_ROOT/engine/src/flutter/shell/platform/darwin"
tmp="$PWD/UnumConnectTLS/target/runner"
mkdir -p "$tmp/Flutter"
cp "$headers"/common/framework/Headers/*.h "$headers"/ios/framework/Headers/*.h "$tmp/Flutter/"
echo 'module Flutter { umbrella header "Flutter.h" export * }' > "$tmp/Flutter/module.modulemap"
cat > "$tmp/GeneratedPluginRegistrant.h" <<'HEADER'
#import <Flutter/Flutter.h>
@interface GeneratedPluginRegistrant : NSObject
+ (void)registerWithRegistry:(NSObject<FlutterPluginRegistry>*)registry;
@end
HEADER
plutil -lint Runner.xcodeproj/project.pbxproj
xcrun --sdk iphoneos swiftc -swift-version 5 -target arm64-apple-ios15.0 -sdk "$(xcrun --sdk iphoneos --show-sdk-path)" -module-cache-path "$tmp/cache" -I "$tmp" -import-objc-header Runner/Runner-Bridging-Header.h -whole-module-optimization -c Runner/*.swift ConnectNotification/PushWire.swift ConnectNotification/SharedPushKeychain.swift UnumConnectTLS/cert/RegistrationCandidate.swift -o "$tmp/runner.o"
xcrun nm -u "$tmp/runner.o" | grep _ib_
cat ConnectNotification/PushWire.swift ConnectNotification/SharedPushKeychain.swift Runner/ConnectPush.swift Runner/ConnectPair.swift Runner/ConnectStore.swift Runner/ConnectRelay.swift UnumConnectTLS/cert/RegistrationCandidate.swift UnumConnectTLS/PairChecks.swift UnumConnectTLS/IdentityChecks.swift > "$tmp/main.swift"
xcrun swift "$tmp/main.swift"
