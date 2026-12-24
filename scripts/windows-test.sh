#!/usr/bin/env bash
# Retained for callers of the former WSL bridge. Never reuse a caller's server.
set -eu
cd "$(dirname "$0")/.."
case "${1:-}" in
  desktop-windows) target=desktop-windows ;;
  android-test) target=android ;;
  *) echo 'Use python scripts/verify.py test desktop-windows or android' >&2; exit 2 ;;
esac
shift
exec python3 scripts/verify.py test "$target" "$@"
