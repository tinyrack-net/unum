#!/bin/sh
set -eu
[ "$PLATFORM_NAME" = iphoneos ] || exit 0
cd "$SRCROOT/UnumConnectTLS"
if [ -d "$PWD/target/cargo-home" ]; then export CARGO_HOME="$PWD/target/cargo-home"; fi
export PATH="$HOME/.cargo/bin:/usr/bin:/bin:$PATH" CARGO_TARGET_DIR="$TARGET_TEMP_DIR/connect-tls"
# Xcode exports the iPhone SDK, but Cargo build scripts run on macOS.
# Let rustc and cc select the SDK independently for host and device.
unset SDKROOT CC CXX
export SDKROOT="$(xcrun --sdk macosx --show-sdk-path)"
export IPHONEOS_DEPLOYMENT_TARGET=15.0 CARGO_NET_OFFLINE=true
cargo build --offline --locked --release --target aarch64-apple-ios
