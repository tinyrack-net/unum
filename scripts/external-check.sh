#!/usr/bin/env bash
# Disposable PostgreSQL + Moto S3. Run after building the Compose images.
set -euo pipefail
cd "$(dirname "$0")/.."
# Reserve the last test subnet for this standalone stack.
export STACK="unum-external-check-$$" NET=10.241.255 UNUM_BIND=127.0.0.1 UNUM_PORT=0 HUB_PORT=0
export POSTGRES_PASSWORD=unum DATABASE_URL=postgres://unum:unum@postgres/unum
export HUB_DATABASE_URL=postgres://unum:unum@postgres/hub VAULT_DATABASE_URL=postgres://unum:unum@postgres/vault
export CORE_FILES_S3_BUCKET=test AWS_REGION=us-east-1 AWS_ALLOW_HTTP=true
export AWS_ACCESS_KEY_ID=test AWS_SECRET_ACCESS_KEY=test
export HUB_INITIAL_TOKEN="$(openssl rand -hex 32)"
export HUB_API_TOKEN="$(openssl rand -hex 24)" VAULT_API_TOKEN="$(openssl rand -hex 24)"
export BROWSER_HUB_TOKEN="$(openssl rand -hex 24)" VAULT_BROWSER_TOKEN="$(openssl rand -hex 24)"
tmp=$(mktemp -d)
export VAULT_KEY_PATH="$tmp/key"
compose=(docker compose --env-file /dev/null -f deploy/compose.yaml -f deploy/compose.test.yaml -f deploy/compose.external.yaml -f "$tmp/test.yaml" --profile postgres)
cleanup() {
  "${compose[@]}" down -t 1 -v >/dev/null 2>&1 || true
  kill "$server" 2>/dev/null || true
  rm -rf "$tmp"
}
# Bind a random port. Moto is test-only and contains no production data.
uv venv -q "$tmp/venv"
uv pip install -q --python "$tmp/venv/bin/python" 'moto[server]==5.2.7'
S3_IGNORE_SUBDOMAIN_BUCKETNAME=true "$tmp/venv/bin/python" -u -c 'from moto.server import create_backend_app
from werkzeug.serving import make_server
s=make_server("0.0.0.0",0,create_backend_app("s3"),threaded=True)
print(s.server_port,flush=True)
s.serve_forever()' >"$tmp/port" 2>"$tmp/moto.log" & server=$!
trap cleanup EXIT
for _ in {1..50}; do test -s "$tmp/port" && break; sleep .1; done
test -s "$tmp/port" || { tail "$tmp/moto.log"; exit 1; }
port=$(head -1 "$tmp/port")
export AWS_ENDPOINT="http://host.docker.internal:$port"
curl --max-time 3 -fsS -X PUT "http://127.0.0.1:$port/test" >/dev/null
printf 'services:\n  core:\n    environment:\n      CORE_SETUP_CODE: TEST-ONLY\n' >"$tmp/test.yaml"
openssl rand 32 >"$VAULT_KEY_PATH"
chmod 444 "$VAULT_KEY_PATH"
"${compose[@]}" up -d --wait postgres sandbox
start() {
  "${compose[@]}" up -d --timeout 1 --no-deps --force-recreate core vault env-hub browser-hub browser
  hub=http://$("${compose[@]}" port env-hub 7100)
  core=http://$("${compose[@]}" port core 7000)
  for url in "$core/api/status" "$hub/healthz"; do
    for _ in {1..40}; do curl -fs "$url" >/dev/null && break; sleep .1; done
    curl -fsS "$url" >/dev/null
  done
  for service in core vault browser-hub env-hub; do
    docker inspect "$("${compose[@]}" ps -q "$service")" | python3 -c 'import json,sys
c=json.load(sys.stdin)[0]
assert c["HostConfig"]["ReadonlyRootfs"] and c["State"]["Running"] and not c["RestartCount"]
assert not any(m["Type"] == "volume" for m in c["Mounts"])'
  done
}
start
auth=(-H "Authorization: Bearer $HUB_API_TOKEN")
curl -fsS "${auth[@]}" --json '{"name":"desktop","provider":"node"}' "$hub/envs" >/dev/null
curl -fsS "${auth[@]}" -X DELETE "$hub/envs/sandbox-1"
token=$(curl -fsS --json '{"setup_code":"TEST-ONLY","password":"00000000","device_name":"test","llm":{"base_url":"https://invalid.example/v1","model":"test"}}' "$core/api/setup" | python3 -c 'import sys,json;print(json.load(sys.stdin)["token"])')
user=(-H "Authorization: Bearer $token")
curl -fsS "${user[@]}" -X PUT --data-binary 'round-trip' "$core/api/files/probe.txt"
pg() { "${compose[@]}" exec -T postgres psql -U unum -d unum -At -v ON_ERROR_STOP=1 -c "$1"; }
pg "INSERT INTO conversations(id,title,created_at,updated_at,history,items,running) VALUES ('00000000-0000-4000-8000-000000000000','test',1,1,'[]','[]',1)"
# Restore the three databases into new databases; retain the external bucket and key.
"${compose[@]}" stop -t 1 core vault env-hub browser-hub
for db in unum hub vault; do
  pg "CREATE DATABASE restored_$db"
  "${compose[@]}" exec -T postgres pg_dump -U unum "$db" | "${compose[@]}" exec -T postgres psql -U unum -v ON_ERROR_STOP=1 -d "restored_$db" >/dev/null
done
export DATABASE_URL=postgres://unum:unum@postgres/restored_unum HUB_DATABASE_URL=postgres://unum:unum@postgres/restored_hub VAULT_DATABASE_URL=postgres://unum:unum@postgres/restored_vault
start
curl -fsS "${auth[@]}" "$hub/envs/desktop" | python3 -c 'import json,sys; assert json.load(sys.stdin)["name"] == "desktop"'
test "$(curl -s -o /dev/null -w '%{http_code}' "${auth[@]}" "$hub/envs/sandbox-1")" = 404
test -n "$("${compose[@]}" ps -q sandbox)"
test "$(curl -fsS "${user[@]}" "$core/api/files/probe.txt")" = round-trip
"${compose[@]}" exec -T postgres psql -U unum -d restored_unum -Atc 'SELECT running,items FROM conversations' | grep -q '^0|.*Server restarted'
echo 'PostgreSQL restore, interrupted turn, S3 round trip and persistent unlink passed.'
