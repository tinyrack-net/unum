#!/usr/bin/env bash
# Rebuild the worktree-local Compose stack without resetting either data volume.
# scripts/dev-deploy.sh [--all]   # --all also rebuilds Chromium
set -euo pipefail
cd "$(dirname "$0")/.."
[[ $# == 0 || ( $# == 1 && $1 == --all ) ]] || { echo "usage: $0 [--all]" >&2; exit 2; }

# Compose owns the three private PostgreSQL socket URLs and readiness checks.
# Never import deployment settings or share images/volumes with another checkout.
project="unum-dev-$(pwd -P | git hash-object --stdin)"
case "$(docker context inspect --format '{{.Endpoints.docker.Host}}')" in
  unix:///*|npipe:///*) ;;
  *) echo 'A local Docker context is required' >&2; exit 2 ;;
esac
[[ -z ${DOCKER_HOST:-} ]] || { echo 'Unset DOCKER_HOST for local deployment' >&2; exit 2; }
mkdir -p .tmp
empty=$(mktemp "$PWD/.tmp/dev-compose.XXXXXXXX")
trap 'rm -f -- "$empty"' EXIT
export UNUM_BIND=127.0.0.1 UNUM_PORT=7000 UNUM_IMAGE_TAG="$project" ENV_FILE="$empty"
unset COMPOSE_PROFILES BROWSER_SECCOMP_PROFILE
compose=(docker compose --env-file "$empty" -p "$project" -f deploy/compose.yaml)
if [[ ${1:-} == --all ]]; then
  "${compose[@]}" build --quiet
else
  "${compose[@]}" build --quiet core
fi
"${compose[@]}" up -d --wait
curl --noproxy 127.0.0.1 -fsS --retry 30 --retry-connrefused --retry-delay 1 http://127.0.0.1:7000/api/status >/dev/null
echo "deployed: http://localhost:7000/ (project: $project)"
