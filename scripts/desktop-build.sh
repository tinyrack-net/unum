#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
cargo build --locked --release -p unum-core -p envd
cd app
flutter pub get
flutter build web --release --no-web-resources-cdn
flutter build linux --release
cd ..
case $(uname -m) in x86_64) arch=x64 ;; aarch64|arm64) arch=arm64 ;; *) exit 2 ;; esac
python3 native/browser/bundle.py native "app/build/linux/$arch/release/bundle"
