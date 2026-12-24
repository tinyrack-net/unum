#!/bin/sh
# Compatibility entry point. Allocate a stack unless called by the runner.
set -eu
cd "$(dirname "$0")/.."
if [ "${1:-}" = --reserved ]; then
  exec uv run -q scripts/external_check.py "$@"
fi
exec scripts/test.sh external "$@"
