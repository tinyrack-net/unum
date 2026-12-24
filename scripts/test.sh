#!/usr/bin/env bash
# No arguments: full regression. Named suites: only their prerequisites.
set -uo pipefail
# Bash otherwise reads subsequent commands from a file being edited mid-run.
if [[ $0 != unum-suite-snapshot ]]; then
  cd "$(dirname "$0")/.." || exit 1
  exec bash -c "$(<scripts/test.sh)" unum-suite-snapshot "$@"
fi
source scripts/stack.sh
source scripts/toolchain.sh
export PYTHONUNBUFFERED=1
# name: command run with the stack's env (BASE, STACK, ports, tokens)
declare -A SUITES=(
  [external]='scripts/external-check.sh --reserved'
  [e2e]='uv run -q scripts/e2e.py "$BASE" DEV-SETUP'
  [queue]='uv run -q scripts/queue_check.py "$BASE" DEV-SETUP'
  [vault]='scripts/vault-check.sh'
  [browser]='scripts/browser-check.sh'
  [mcp-refresh]='uv run -q scripts/mcp_refresh_check.py'
  [ui-subagents]='uv run -q scripts/ui/subagents.py "$BASE" DEV-SETUP "$OUT"'
  [ui-instructions]='uv run -q scripts/ui/instructions.py "$BASE" DEV-SETUP "$OUT"'
  [ui-turns]='uv run -q scripts/ui/turns.py "$BASE" DEV-SETUP "$OUT"'
  [ui-history]='uv run -q scripts/ui/history.py "$BASE" DEV-SETUP "$OUT"'
  [ui-drop]='uv run -q scripts/ui/chat_drop.py "$BASE" DEV-SETUP "$OUT"'
  [ui-files]='uv run -q scripts/ui/file_viewer.py "$BASE" "$OUT"'
  [ui-context]='uv run -q scripts/ui/context.py "$BASE" DEV-SETUP "$OUT"'
  [ui-models]='uv run -q scripts/ui/chat_models.py "$BASE" "$OUT/ui-models.out"'
  [ui-flows]='uv run -q scripts/ui/flows.py "$BASE" DEV-SETUP 00000000 desktop'
  [ui-flows-phone]='uv run -q scripts/ui/flows.py "$BASE" DEV-SETUP 00000000 phone'
  [ui-requests]='uv run -q scripts/ui/requests.py "$BASE" "$OUT"'
  [ui-mcp]='uv run -q scripts/ui/mcp.py "$BASE" "$OUT"'
  [ui-motion]='uv run -q scripts/ui/motion.py "$BASE" "$OUT/ui-motion.out"'
  [ui-projects]='uv run -q scripts/ui/projects.py "$BASE" "$OUT"'
  [ui-browser]='uv run -q scripts/ui/browser.py "$BASE" "$OUT"'
  [ui-tour]='uv run -q scripts/ui/tour.py "$BASE" DEV-SETUP "$OUT" --chat --part setup'
  [android]='scripts/android-test.sh "$BASE"'
  [desktop-windows]='scripts/desktop-windows.sh "$BASE"'
  [desktop-linux]='UNUM_TEST_BASE="$BASE" UNUM_TEST_ROOT="$OUT/root" xvfb-run -a dbus-run-session -- env GDK_BACKEND=x11 UNUM_TEST_POD_XVFB="${CAPTURE_POD:-0}" app/build/linux/x64/debug/bundle/unum'
  [ui-tour-settings-extra]='uv run -q scripts/ui/tour.py "$BASE" DEV-SETUP "$OUT" --part settings-extra'
  [ui-tour-settings]='uv run -q scripts/ui/tour.py "$BASE" DEV-SETUP "$OUT" --part settings'
)
# android and desktop-windows run on the Windows host (WSL2 with Windows
# interop only); on other hosts they are skipped.
ORDER=(android desktop-windows desktop-linux ui-subagents ui-instructions ui-turns ui-history ui-context ui-drop ui-files ui-models ui-flows ui-tour ui-tour-settings ui-tour-settings-extra e2e queue ui-flows-phone ui-requests ui-mcp ui-browser ui-projects ui-motion browser vault mcp-refresh)

full=1
if (($#)); then
  full=0; ORDER=()
  for a; do
    [[ $a =~ ^([a-z0-9-]+)(\*([1-9][0-9]*))?$ ]] || exit 2
    name=${BASH_REMATCH[1]}; times=${BASH_REMATCH[3]:-1}
    [[ -n ${SUITES[$name]:-} ]] || { echo "unknown suite $name"; exit 2; }
    for ((i=0;i<times;i++)); do ORDER+=("$name"); done
  done
elif [[ ! -x /mnt/c/Windows/System32/WindowsPowerShell/v1.0/powershell.exe ]]; then
  ORDER=("${ORDER[@]:2}")
fi
[[ ${JOBS:-1} =~ ^[1-9][0-9]*$ ]] || exit 2
umask 077
wt=$(pwd -P | sha256sum | cut -c1-12)
run=$(openssl rand -hex 8) || exit 1
OUT=out/runs/$run
mkdir -p out/runs && mkdir "$OUT" || exit 1
exec 9>"$OUT/active"; flock 9
export UNUM_IMAGE_TAG="verify-$wt-$run" ENV_FILE=/dev/null
export DATABASE_URL= HUB_DATABASE_URL= VAULT_DATABASE_URL=
unset COMPOSE_PROJECT_NAME LLM_BASE_URL LLM_MODEL LLM_API_KEY
export STACK="unum-$wt-$run"
echo "$wt" >"$OUT/owner"
echo "Artifacts: $OUT"
start=$SECONDS
step() { echo "== $*"; }
failed=()
pids=()
run_bg() {
  local name=$1; shift
  ( t=$SECONDS; "$@"; status=$?; echo "$name $((SECONDS-t)) $status" >>"$OUT/timings"; exit "$status" ) >"$OUT/$name.log" 2>&1 &
  pids+=("$!:$name")
}
cleanup() {
  [[ -z ${KEEP:-} ]] || return 0
  # Dropping our tags does not evict shared BuildKit layers.
  for image in server browser; do docker image rm "unum-$image:$UNUM_IMAGE_TAG" >/dev/null 2>&1 || :; done
}
trap cleanup EXIT
step 'prerequisites'
if ((full)); then
  run_bg query-boundary python3 scripts/check_queries.py
  run_bg rust bash -c 'cargo fmt --all --check && cargo clippy --workspace --all-targets -- -D warnings && cargo test --workspace && cargo build --example module_check && cargo build -p envd && cargo build --release -p envd'
  run_bg flutter bash -c 'cargo build -p unum-core && export UNUM_TEST_SERVER="$PWD/target/debug/unum-server" && cd app && dart format --output=none --set-exit-if-changed lib test && flutter analyze && cd .. && scripts/ui-check --strict && cd app && flutter test'
else
  if [[ " ${ORDER[*]} " =~ " "(e2e|ui-projects|ui-tour|ui-subagents|ui-context|ui-requests)" " ]]; then
    run_bg envd cargo build -p envd
  fi
  # Both Python clients launch this local fixture, not the Compose server.
  if [[ " ${ORDER[*]} " =~ " "(browser|vault)" " ]]; then
    run_bg module-check cargo build -p unum-core --example module_check
  fi
fi
# Only the Playwright suites load the web client; the others skip its ~100 s release build.
web_args=()
[[ " ${ORDER[*]} " == *' ui-'* ]] || web_args=(--build-arg WEB_STAGE=no-web)
run_bg images docker compose --env-file /dev/null -f deploy/compose.yaml build "${web_args[@]}"
if [[ " ${ORDER[*]} " == *" desktop-linux "* ]]; then
  run_bg desktop-build bash -c 'cargo build --release -p envd && cargo build -p unum-core && export UNUM_SERVER="$PWD/target/debug/unum-server" && cd app && flutter build linux --debug -t integration_test/desktop_test.dart'
fi

for p in "${pids[@]}"; do
  if wait "${p%%:*}"; then echo "ok   ${p#*:}"; else echo "FAIL ${p#*:} ($OUT/${p#*:}.log)"; failed+=("${p#*:}"); fi
done
((${#failed[@]} == 0)) || exit 1

fixture() {
  local var=$1 script=$2 file="$OUT/$id.$2.port"; shift 2
  : >"$file"
  python3 "scripts/$script.py" --port 0 "$@" >"$file" 2>"$OUT/$id.$script.log" &
  fixtures+=("$!")
  for _ in {1..100}; do
    if read -r "$var" <"$file" 2>/dev/null && [[ ${!var} =~ ^[0-9]+$ ]]; then export "$var"; return; fi
    kill -0 "$!" || return 1
    sleep .03
  done
  echo "fixture failed: $script" >&2; return 1
}
finish_suite() {
  if [[ -z ${KEEP:-} ]]; then
    docker rm -f "$STACK-envd" >/dev/null 2>&1 || :
    timeout 45 "${compose[@]}" down -v -t 2 >>"$log" 2>&1 || { echo "cleanup failed: $STACK"; echo "$id-cleanup" >>"$root/.failed"; }
  fi
  if ((${#fixtures[@]})); then kill "${fixtures[@]}" 2>/dev/null || :; wait || :; fi
}
run_suite() {
  suite=$1; id=$2; root=$OUT; log=$OUT/$id.log
  export STACK="unum-$wt-$run-$n" UNUM_BIND=127.0.0.1 UNUM_PORT=0
  reserve_network
  echo "$STACK $NET" >"$OUT/$id.stack"
  if [[ $suite == external ]]; then eval "${SUITES[$suite]}" >"$log" 2>&1; return; fi
  fixtures=()
  export ENV_FILE="$PWD/$OUT/$id.env"
  compose=(docker compose -p "$STACK" --env-file /dev/null -f deploy/compose.yaml -f deploy/compose.test.yaml)
  # Exercise the desktop fallback without a configured server browser.
  if [[ $suite == desktop-linux || $suite == desktop-windows ]]; then
    printf 'services:\n  core:\n    environment:\n      BROWSER_BACKEND: disabled\n      BROWSER_CDP_URL: ""\n' >"$OUT/$id.no-cdp.yaml"
    compose+=(-f "$OUT/$id.no-cdp.yaml")
  fi
  trap finish_suite EXIT
  ttl=3600; [[ $suite == mcp-refresh ]] && ttl=2
  fixture MOCK_LLM_PORT mock_llm
  fixture MCP_TEST_PORT mcp_test_server --ask-timeout 20 --token-ttl "$ttl"
  fixture TEST_SITE_PORT browser_test_site
  printf 'CORE_SETUP_CODE=DEV-SETUP\nLLM_API_KEY=mock\nLLM_MODEL=mock-model\nLLM_BASE_URL=http://host.docker.internal:%s/v1\n' "$MOCK_LLM_PORT" >"$ENV_FILE"
  export MCP_TEST_URL="http://host.docker.internal:$MCP_TEST_PORT" MCP_TEST_LOCAL="http://127.0.0.1:$MCP_TEST_PORT"
  export TEST_SITE_URL="http://host.docker.internal:$TEST_SITE_PORT" TEST_SITE_LOCAL="http://127.0.0.1:$TEST_SITE_PORT"
  export OUT=$root/$id.out ENVD_BIN="$PWD/target/debug/envd"
  mkdir -p "$OUT"
  {
    "${compose[@]}" up --no-build -d --wait --wait-timeout 60 core
    address=$("${compose[@]}" port core 7000)
    export BASE="http://$address"
    echo "stack $STACK on $BASE"
    # The published port may reset a connection before the app is ready.
    # Retry only this read-only readiness probe, never the test actions.
    curl -fsS --retry 8 --retry-delay 1 --retry-all-errors --max-time 2 "$BASE/api/status" >/dev/null
    eval "${SUITES[$suite]}"
  } >"$log" 2>&1
}
step "suites: ${ORDER[*]}"
jobs_max=${JOBS:-${#ORDER[@]}}
report() {
  local id=$1 status=$2 secs=$3
  echo "$id $secs $status" >>"$OUT/timings"
  if ((status == 0)); then
    local checks
    checks=$(grep -cE '^(ok|ok:|captured) |^[0-9:]+ \+[0-9]+:' "$OUT/$id.log")
    if ((checks)); then echo "ok   $id ($checks checks, ${secs}s)"; else echo "ok   $id (${secs}s)"; fi
  else
    echo "FAIL $id (${secs}s, see $OUT/$id.log)"
    grep -E '^(FAIL|Traceback|\S*Error)' "$OUT/$id.log" | head -5 | sed 's/^/       /'
    echo "$id" >>"$OUT/.failed"
  fi
}
declare -A counts=()
for suite in "${ORDER[@]}"; do counts[$suite]=$(( ${counts[$suite]:-0} + 1 )); done
n=0
for suite in "${ORDER[@]}"; do
  n=$((n + 1))
  while (($(jobs -rp | wc -l) >= jobs_max)); do wait -n 2>/dev/null || true; done
  id=$suite; ((counts[$suite] > 1)) && id=$suite-$n
  (
    t0=$(date +%s)
    ( set -e; run_suite "$suite" "$id" )
    report "$id" $? $(($(date +%s) - t0))
  ) &
done
wait
[[ -f "$OUT/.failed" ]] && mapfile -t -O "${#failed[@]}" failed <"$OUT/.failed"

echo
echo "$((SECONDS - start))s, ${#failed[@]} failed${failed:+: ${failed[*]}}"
exit ${#failed[@]}
