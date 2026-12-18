#!/usr/bin/env bash
# This is a device build for re-signing, not an App Store or Ad Hoc export.
set -euo pipefail
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
mkdir -p out/mobile "$work/Payload"
app="$work/Payload/Runner.app"
ditto app/build/ios/iphoneos/Runner.app "$app"
plist="$app/Info.plist"
[[ $(plutil -extract CFBundleIdentifier raw "$plist") == net.tinyrack.unum ]]
[[ $(plutil -extract CFBundleShortVersionString raw "$plist") == "${VERSION:?}" ]]
[[ $(plutil -extract DTPlatformName raw "$plist") == iphoneos ]]
exe=$(plutil -extract CFBundleExecutable raw "$plist")
lipo "$app/$exe" -verify_arch arm64
test ! -e "$app/embedded.mobileprovision"
ipa="out/mobile/unum-$VERSION-ios-unsigned.ipa"
ditto -c -k --keepParent --norsrc "$work/Payload" "$ipa"
unzip -tq "$ipa"
unzip -Z1 "$ipa" | grep -Fx 'Payload/Runner.app/Info.plist'
