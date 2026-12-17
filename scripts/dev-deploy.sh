#!/usr/bin/env bash
# Rebuild and redeploy the local stack on http://localhost:7000 with fresh data.
#
#   scripts/dev-deploy.sh            # core only (web client + API)
#   scripts/dev-deploy.sh --all      # also env-hub and the sandbox image
#   DB=postgres scripts/dev-deploy.sh  # use the compose Postgres instead of SQLite
#
# The server comes up unconfigured with the fixed setup code from
# CORE_SETUP_CODE in deploy/.env (default DEV-SETUP), and the printed URL
# pre-fills it together with the dev admin password (DEV_PASSWORD, default
# 00000000).
set -euo pipefail
cd "$(dirname "$0")/.."
compose=(docker compose -f deploy/compose.yaml)
if [[ "${DB:-sqlite}" == "postgres" ]]; then
  compose+=(--profile postgres)
  export DATABASE_URL=postgres://agent:agent@postgres/agent
  export VAULT_DATABASE_URL=postgres://agent:agent@postgres/vault
fi

grep -q '^CORE_SETUP_CODE=' deploy/.env || echo 'CORE_SETUP_CODE=DEV-SETUP' >>deploy/.env
for t in BROWSER_HUB_TOKEN HUB_BROWSER_TOKEN VAULT_BROWSER_TOKEN; do
  grep -q "^$t=" deploy/.env || echo "$t=$(openssl rand -hex 24)" >>deploy/.env
done
grep -q '^HUB_BROWSER_EXTRA_HOSTS=' deploy/.env || echo 'HUB_BROWSER_EXTRA_HOSTS=host.docker.internal:host-gateway' >>deploy/.env
code=$(sed -n 's/^CORE_SETUP_CODE=//p' deploy/.env)
# Admin password pre-filled by the printed URL (client-side only).
password=${DEV_PASSWORD:-00000000}

if [[ "${1:-}" == "--all" ]]; then
  "${compose[@]}" --profile build build 2>&1 | grep -E 'ERROR|error:' || true
else
  "${compose[@]}" build core vault browser-hub 2>&1 | grep -E 'ERROR|error:' || true
fi

# Fresh data: drop sandboxes and both data volumes.
for c in $(docker ps -aq --filter label=agent.env); do docker rm -f "$c" >/dev/null; done
for c in $(docker ps -aq --filter label=agent.browser); do docker rm -f "$c" >/dev/null; done
"${compose[@]}" down >/dev/null 2>&1
docker compose -f deploy/compose.yaml --profile postgres down >/dev/null 2>&1
docker volume rm agent_core-data agent_env-hub-data agent_vault-data agent_postgres-data >/dev/null 2>&1 || true
if [[ "${DB:-sqlite}" == "postgres" ]]; then
  "${compose[@]}" up -d --wait postgres >/dev/null 2>&1
fi
"${compose[@]}" up -d >/dev/null 2>&1

for _ in $(seq 60); do
  curl -sf http://127.0.0.1:7000/api/status >/dev/null && break
  sleep 0.5
done
curl -sf http://127.0.0.1:7000/api/status >/dev/null || { "${compose[@]}" logs core | tail -20; exit 1; }
echo "deployed: http://localhost:7000/?setup_code=$code&password=$password"
