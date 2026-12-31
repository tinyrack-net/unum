#!/bin/sh
set -eu
cd "$(dirname "$0")"
if [ -d "$PWD/target/cargo-home" ]; then export CARGO_HOME="$PWD/target/cargo-home"; fi
export CARGO_NET_OFFLINE=true CARGO_TARGET_DIR="$PWD/target"
unset IPHONEOS_DEPLOYMENT_TARGET
cargo test --locked --offline --lib
export IPHONEOS_DEPLOYMENT_TARGET=15.0
cargo build --locked --offline --release --target aarch64-apple-ios
out=target/aarch64-apple-ios/release
sdk=$(xcrun --sdk iphoneos --show-sdk-path)
xcrun --sdk iphoneos swiftc -target arm64-apple-ios15.0 -sdk "$sdk" \
  -module-cache-path target/swift -typecheck -import-objc-header Bridge.h - <<'SWIFT'
import Security
func check(_ key: SecKey, _ p: UnsafePointer<UInt8>, _ cb: IBEmit, _ id: UInt64) {
    _ = ib_open(key,p,1,p,32,p,1,cb,nil)
    _ = ib_receive(id,p,1,cb,nil)
    _ = ib_write(id,p,1,cb,nil)
    _ = ib_close(id,cb,nil)
}
SWIFT
printf '_ib_%s\n' close issue open receive write > "$out/expected"
cd "$out"
if [ -d "$PWD/target/cargo-home" ]; then export CARGO_HOME="$PWD/target/cargo-home"; fi
xcrun --sdk iphoneos clang -target arm64-apple-ios15.0 -dynamiclib \
  -Wl,-no_adhoc_codesign,-exported_symbols_list,expected,-dead_strip \
  -Wl,-force_load,libios_byte_bridge.a -framework Security -framework CoreFoundation -o check.dylib
test "$(xcrun lipo -archs check.dylib)" = arm64
xcrun vtool -show-build check.dylib >platform.txt
cat platform.txt
grep -Eq 'platform IOS$' platform.txt
grep -Eq 'minos 15\.0$' platform.txt
xcrun nm -gjU check.dylib >symbols
sort symbols | diff -u expected -
xcrun otool -l check.dylib >commands.txt
if grep -q LC_CODE_SIGNATURE commands.txt; then exit 1; fi
echo 'arm64 iOS 15.0 unsigned, ABI OK'
