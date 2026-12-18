#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
cargo build --locked --release -p unum-core -p envd
cd app
flutter pub get
flutter build web --release --no-web-resources-cdn
flutter build linux --release
