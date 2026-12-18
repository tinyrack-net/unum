#!/usr/bin/env bash
# Read-only check against an existing hub. Does not provision or destroy environments.
set -euo pipefail
hub=${HUB:-http://127.0.0.1:7100}
name=${ENV_NAME:-sandbox-1}
headers=(-H "Authorization: Bearer ${HUB_API_TOKEN:?set HUB_API_TOKEN}")
curl -fsS "${headers[@]}" "$hub/envs/$name" | python3 -c 'import sys,json; e=json.load(sys.stdin); assert e["state"]=="connected", e["state"]; print(e["name"],e["state"])'
