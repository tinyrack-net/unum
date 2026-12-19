#!/usr/bin/env bash
# Sign only after Gradle has finished. Never store signing credentials in the checkout.
set -euo pipefail
umask 077
: "${ANDROID_KEYSTORE_BASE64:?}" "${ANDROID_KEYSTORE_PASSWORD:?}" "${ANDROID_KEY_ALIAS:?}" "${ANDROID_KEY_PASSWORD:?}"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
tools=$(find "${ANDROID_HOME:?}/build-tools" -mindepth 1 -maxdepth 1 -type d -name '[0-9]*' | sort -V | tail -1)
source_apk=app/build/app/outputs/flutter-apk/app-github-release.apk
mkdir -p out/mobile
apk=out/mobile/unum-${VERSION:?}-android-universal.apk
if "$tools/apksigner" verify "$source_apk" >/dev/null 2>&1; then
  echo 'Expected an unsigned APK from Gradle' >&2
  exit 1
fi
"$tools/zipalign" -P 16 -f 4 "$source_apk" "$work/aligned.apk"
printf '%s' "$ANDROID_KEYSTORE_BASE64" | base64 --decode > "$work/signing.keystore"
unset ANDROID_KEYSTORE_BASE64
"$tools/apksigner" sign --ks "$work/signing.keystore" --ks-key-alias "$ANDROID_KEY_ALIAS" \
  --ks-pass env:ANDROID_KEYSTORE_PASSWORD --key-pass env:ANDROID_KEY_PASSWORD \
  --v4-signing-enabled false --out "$apk" "$work/aligned.apk"
"$tools/apksigner" verify --verbose "$apk"
"$tools/zipalign" -c -P 16 4 "$apk"
"$tools/aapt" dump badging "$apk" > "$work/badging"
grep -F "package: name='net.tinyrack.unum'" "$work/badging" | grep -F "versionName='$VERSION'"
grep -F "android.permission.REQUEST_INSTALL_PACKAGES" "$work/badging" >/dev/null
unzip -Z1 "$apk" > "$work/entries"
for abi in armeabi-v7a arm64-v8a x86_64; do
  grep -Fx "lib/$abi/libapp.so" "$work/entries"
done
