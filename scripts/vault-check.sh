#!/usr/bin/env bash
# Runs scripts/vault_check.py inside a container on the vault's internal
# network (plus the default bridge for package downloads and the echo host).
set -euo pipefail
cd "$(dirname "$0")/.."
token=$(sed -n 's/^VAULT_API_TOKEN=//p' deploy/.env)
docker rm -f agent-vault-check >/dev/null 2>&1 || true
docker create --name agent-vault-check --network bridge -v "$PWD/scripts:/s:ro" \
  -e VAULT_API_TOKEN="$token" ghcr.io/astral-sh/uv:python3.12-bookworm-slim \
  uv run -q /s/vault_check.py >/dev/null
docker network connect agent_secrets agent-vault-check
status=0
docker start -a agent-vault-check || status=$?
docker rm -f agent-vault-check >/dev/null
exit $status
