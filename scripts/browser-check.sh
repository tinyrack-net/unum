#!/usr/bin/env bash
# Runs scripts/browser_check.py next to core: on the internal `browsing` and
# `secrets` networks plus a normal one to reach the test site on the host
# (scripts/browser_test_site.py on :8810).
set -euo pipefail
cd "$(dirname "$0")/.."
set -a; source "${ENV_FILE:-deploy/.env}"; set +a
stack=${STACK:-agent}
name=$stack-browser-check
docker rm -f "$name" >/dev/null 2>&1 || true
docker create --name "$name" --network ${stack}_vault-egress --add-host host.docker.internal:host-gateway \
  -e BROWSER_HUB_TOKEN -e VAULT_API_TOKEN -e TEST_SITE_URL -v "$PWD/scripts:/s:ro" \
  ghcr.io/astral-sh/uv:python3.12-bookworm-slim uv run -q /s/browser_check.py >/dev/null
docker network connect ${stack}_browsing "$name"
docker network connect ${stack}_secrets "$name"
trap 'docker rm -f "$name" >/dev/null 2>&1' EXIT
docker start -a "$name"
