#!/usr/bin/env bash
# Legacy entry point: no arguments historically requested a full regression.
set -eu
cd "$(dirname "$0")/.."
if (( $# == 0 )); then set -- --full; fi
exec python3 scripts/verify.py test --with-docker "$@"
