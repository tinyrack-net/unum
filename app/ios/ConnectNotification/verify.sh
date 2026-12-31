#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
src="${1:?Pass the local JOSESwift-3.0.0 directory}/JOSESwift/Sources"
test -d "$src"
out=$(mktemp -d "$PWD/.verify.XXXXXX")
trap 'rm -rf "$out"' EXIT
export TMPDIR="$out"
find "$src" -name '*.swift' -type f | sed 's/^/"/;s/$/"/' > "$out/sources"
compile() { xcrun swiftc -swift-version 5 -whole-module-optimization "$@"; }
lib() { compile "$@" -module-name JOSESwift -emit-library -static -emit-module-path "$out/JOSESwift.swiftmodule" -o "$out/libJOSESwift.a" @"$out/sources"; }
lib
compile -I "$out" -L "$out" -lJOSESwift ./*.swift Tests/main.swift -o "$out/tests"
"$out/tests"
export SDKROOT=$(xcrun --sdk iphoneos --show-sdk-path)
ios=(-sdk "$SDKROOT" -target arm64-apple-ios15.0 -application-extension)
lib "${ios[@]}"
compile "${ios[@]}" -I "$out" -emit-object ./*.swift -o "$out/Service.o"
compile "${ios[@]}" -Xlinker -application_extension -Xlinker -no_adhoc_codesign -Xlinker -e -Xlinker _NSExtensionMain "$out/Service.o" "$out/libJOSESwift.a" -o "$out/Service"
xcrun vtool -show-build "$out/Service"
otool -l "$out/Service" > "$out/commands"
if grep -q LC_CODE_SIGNATURE "$out/commands"; then exit 1; fi
echo 'PASS unsigned arm64 extension link'
