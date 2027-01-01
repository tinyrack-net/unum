#!/usr/bin/env bash
# This is a device build for re-signing, not an App Store or Ad Hoc export.
set -euo pipefail
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
mkdir -p out/mobile "$work/Payload"
app="$work/Payload/Runner.app"
ditto app/build/ios/iphoneos/Runner.app "$app"
ext="$app/PlugIns/ConnectNotification.appex"
case "${FLUTTER_XCODE_UNUM_APNS:-NO}" in
  YES) condition=UNUM_APNS ;;
  NO) condition='' ;;
  *) echo 'Expected YES or NO for FLUTTER_XCODE_UNUM_APNS' >&2; exit 1 ;;
esac

value() { plutil -extract "$2" raw "$1/Info.plist"; }
check_bundle() {
  local bundle=$1 id=$2 exe=$3
  [[ $(value "$bundle" CFBundleIdentifier) == "$id" ]]
  [[ $(value "$bundle" CFBundleShortVersionString) == "${VERSION:?}" ]]
  [[ $(value "$bundle" DTPlatformName) == iphoneos ]]
  [[ $(value "$bundle" CFBundleExecutable) == "$exe" ]]
  [[ $(value "$bundle" ConnectPushCondition) == "$condition" ]]
  lipo "$bundle/$exe" -verify_arch arm64
  otool -l "$bundle/$exe" > "$work/$exe.commands"
  if grep -q LC_CODE_SIGNATURE "$work/$exe.commands"; then
    echo "Unexpected signature: $exe" >&2; exit 1
  fi
}
check_bundle "$app" net.tinyrack.unum Runner
check_bundle "$ext" net.tinyrack.unum.ConnectNotification ConnectNotification
[[ $(value "$ext" NSExtension.NSExtensionPointIdentifier) == com.apple.usernotifications.service ]]
[[ $(value "$ext" NSExtension.NSExtensionPrincipalClass) == ConnectNotification.NotificationService ]]
[[ $(value "$ext" CFBundleVersion) == "$(value "$app" CFBundleVersion)" ]]
[[ -z $(find "$app" -name '*.mobileprovision' -print -quit) ]]
python3 app/ios/ConnectNotification/Tests/check_release.py "$app" "$condition"
ipa="out/mobile/unum-$VERSION-ios-unsigned.ipa"
ditto -c -k --keepParent --norsrc "$work/Payload" "$ipa"
unzip -tq "$ipa"
unzip -Z1 "$ipa" > "$work/entries"
grep -Fx 'Payload/Runner.app/Info.plist' "$work/entries"
grep -Fx 'Payload/Runner.app/PlugIns/ConnectNotification.appex/ConnectNotification' "$work/entries"
