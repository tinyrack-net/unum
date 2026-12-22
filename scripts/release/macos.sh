#!/usr/bin/env bash
# Developer ID distribution only. Run on an ephemeral macOS runner.
set -euo pipefail
umask 077
work=$(mktemp -d)
keychain=$work/signing.keychain-db
cleanup() {
  security delete-keychain "$keychain" >/dev/null 2>&1 || true
  rm -rf "$work"
}
trap cleanup EXIT
mkdir -p out/desktop "$work/volume"
app=$work/volume/Unum.app
ditto app/build/macos/Build/Products/Release/Unum.app "$app"
[[ $(lipo -archs "$app/Contents/MacOS/Unum") == arm64 ]]
install -m755 "$UNUM_ENVD" "$app/Contents/MacOS/envd"
install -m755 "$UNUM_SERVER" "$app/Contents/MacOS/unum-server"
ditto app/build/web "$app/Contents/Resources/web"
python3 native/browser/bundle.py darwin-arm64 "$app/Contents"
python3 scripts/release/desktop.py verify darwin-arm64 "$app/Contents"
ln -s /Applications "$work/volume/Applications"
password=$(openssl rand -hex 32)
security create-keychain -p "$password" "$keychain"
security unlock-keychain -p "$password" "$keychain"
security list-keychains -d user -s "$keychain" "$HOME/Library/Keychains/login.keychain-db"
printf '%s' "$APPLE_CERTIFICATE" | base64 -D > "$work/id.p12"
security import "$work/id.p12" -k "$keychain" -P "$APPLE_CERTIFICATE_PASSWORD" -T /usr/bin/codesign >/dev/null
security set-key-partition-list -S apple-tool:,apple:,codesign: -s -k "$password" "$keychain" >/dev/null
sign() {
  codesign --force --options runtime --timestamp --keychain "$keychain" --sign "$APPLE_DEVELOPER_ID" "$1"
}
# Sign nested code inside-out; never apply app entitlements to the daemon.
while IFS= read -r -d '' file; do
  if file -b "$file" | grep -q 'Mach-O'; then sign "$file"; fi
done < <(find "$app/Contents/Frameworks" -type f -print0)
while IFS= read -r -d '' framework; do
  sign "$framework"
done < <(find "$app/Contents/Frameworks" -depth -type d -name '*.framework' -print0)
bash native/browser/sign-macos "$app/Contents/Helpers/Unum Browser.app" "$keychain" "$APPLE_DEVELOPER_ID"
sign "$app/Contents/MacOS/envd"
sign "$app/Contents/MacOS/unum-server"
sign "$app"
codesign --verify --deep --strict "$app"
dmg=out/desktop/unum-$VERSION-darwin-arm64.dmg
hdiutil create -volname Unum -srcfolder "$work/volume" -format UDZO "$dmg"
sign "$dmg"
key=$work/AuthKey.p8
printf '%s' "$APPLE_NOTARY_KEY_P8_BASE64" | base64 -D > "$key"
xcrun notarytool submit "$dmg" --key "$key" --key-id "$APPLE_NOTARY_KEY_ID" --issuer "$APPLE_NOTARY_ISSUER_ID" --wait --timeout 20m --output-format json > "$work/notary.json"
jq -e '.status == "Accepted"' "$work/notary.json"
xcrun stapler staple "$dmg"
xcrun stapler validate "$dmg"
hdiutil verify "$dmg"
