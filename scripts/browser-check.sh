#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
export TEST_CDP="http://$(docker inspect "${STACK:?}-browser-1" --format '{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}'):9222"
uv run -q scripts/browser_check.py
