#!/usr/bin/env bash
# Read-only check against a configured server.
set -euo pipefail
curl -fsS -H "Authorization: Bearer ${UNUM_TOKEN:?set UNUM_TOKEN}" "${BASE:-http://127.0.0.1:7000}/api/envs" |
  python3 -c 'import sys,json; e=next(e for e in json.load(sys.stdin) if e["name"]==sys.argv[1]); assert e["state"]=="connected", e["state"]; print(e["name"],e["state"])' "${ENV_NAME:?set ENV_NAME to a paired environment}"
