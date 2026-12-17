#!/usr/bin/env bash
# End-to-end smoke test against a running env-hub (no LLM needed).
#
#   HUB=http://127.0.0.1:7100 HUB_API_TOKEN=... scripts/smoke.sh
#
# Covers: sandbox create, exec, write/read, snapshot, breaking the sandbox,
# repair (rollback and rebuild keep /workspace), and a read-only node env.
set -euo pipefail

HUB=${HUB:-http://127.0.0.1:7100}
TOKEN=${HUB_API_TOKEN:?set HUB_API_TOKEN}
ENV=${ENV:-smoke-$$}
ENVD=${ENVD:-target/debug/envd}

h=(-sS -H "Authorization: Bearer $TOKEN" -H 'Content-Type: application/json')
api() { curl "${h[@]}" -X "$1" "$HUB$2" ${3:+-d "$3"}; echo; }
op() { api POST "/envs/$ENV/ops" "$1"; }
step() { printf '\n\033[1;34m== %s\033[0m\n' "$*"; }
expect() { if grep -q -- "$1" <<<"$2"; then echo "ok: $1"; else echo "FAIL: expected $1"; echo "$2"; exit 1; fi; }

cleanup() {
  api DELETE "/envs/$ENV" >/dev/null 2>&1 || true
  api DELETE "/envs/$ENV-node" >/dev/null 2>&1 || true
  [[ -n "${NODE_PID:-}" ]] && kill "$NODE_PID" 2>/dev/null || true
  rm -rf "${NODE_ROOT:-/nonexistent}"
}
trap cleanup EXIT

step "create sandbox $ENV"
r=$(api POST /envs "{\"name\":\"$ENV\",\"provider\":\"docker\"}")
expect '"state":"connected"' "$r"

step "exec"
r=$(op '{"op":"exec","cmd":"uname -a && id -un"}')
expect 'Linux' "$r"

step "write user file in /workspace"
op '{"op":"write_file","path":"/workspace/notes.txt","content":"keep me"}' >/dev/null
r=$(op '{"op":"read_file","path":"/workspace/notes.txt"}')
expect 'keep me' "$r"

step "timeout kills the process group"
r=$(op '{"op":"exec","cmd":"sleep 100 & sleep 100","timeout_sec":2}')
expect '"timed_out":true' "$r"

step "snapshot"
op '{"op":"exec","cmd":"echo installed > /opt/marker"}' >/dev/null
r=$(api POST "/envs/$ENV/snapshots" '{"label":"good"}')
expect '"good"' "$r"

step "break the sandbox: rm -rf /usr"
op '{"op":"exec","cmd":"rm -rf /usr/bin /usr/lib 2>/dev/null; true","timeout_sec":30}' >/dev/null || true
r=$(op '{"op":"exec","cmd":"ls /"}')
echo "$r" | head -c 300; echo

step "repair: rollback to snapshot (keeps /workspace)"
r=$(api POST "/envs/$ENV/repair" '{"level":"rollback"}')
expect 'rolled back' "$r"
r=$(op '{"op":"exec","cmd":"cat /opt/marker /workspace/notes.txt && ls /usr/bin | wc -l"}')
expect 'installed' "$r"
expect 'keep me' "$r"

step "repair: rebuild from base image (keeps /workspace, drops /opt/marker)"
r=$(api POST "/envs/$ENV/repair" '{"level":"rebuild"}')
expect 'rebuilt' "$r"
r=$(op '{"op":"exec","cmd":"cat /workspace/notes.txt; test -f /opt/marker && echo marker-present || echo marker-gone"}')
expect 'keep me' "$r"
expect 'marker-gone' "$r"

step "node env: read-only My Computer"
r=$(api POST /envs "{\"name\":\"$ENV-node\",\"provider\":\"node\"}")
NODE_TOKEN=$(sed -n 's/.*"pairing_token":"\([^"]*\)".*/\1/p' <<<"$r")
NODE_ROOT=$(mktemp -d)
echo "hello from my computer" > "$NODE_ROOT/readme.txt"
ENVD_HUB_URL=${HUB/http/ws} ENVD_NAME="$ENV-node" ENVD_TOKEN="$NODE_TOKEN" \
  "$ENVD" --mode read-only --root "$NODE_ROOT" >/tmp/envd-node.log 2>&1 &
NODE_PID=$!
sleep 2
r=$(api GET "/envs/$ENV-node")
expect '"mode":"read_only"' "$r"
ENV_SAVE=$ENV; ENV="$ENV-node"
r=$(op "{\"op\":\"read_file\",\"path\":\"$NODE_ROOT/readme.txt\"}")
expect 'hello from my computer' "$r"
r=$(op '{"op":"exec","cmd":"id"}')
expect 'does not allow' "$r"
r=$(op '{"op":"read_file","path":"/etc/hostname"}')
expect 'outside the allowed roots' "$r"
ENV=$ENV_SAVE

printf '\n\033[1;32mall smoke checks passed\033[0m\n'
