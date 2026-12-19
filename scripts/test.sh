#!/usr/bin/env bash
# The whole verification loop, locally reproducible, no real LLM.
#
#   scripts/test.sh                 # everything
#   scripts/test.sh e2e ui-mcp      # only these suites (see SUITES below)
#   JOBS=4 scripts/test.sh          # at most 4 suites at once (default: all)
#   KEEP=1 scripts/test.sh e2e      # leave the stacks up for debugging
#
# 1. Static checks and builds run in parallel: cargo fmt/clippy/test, flutter
#    analyze/test, and the Docker images (built once, shared by all stacks).
# 2. Every suite then gets its own stack (STACK=unum-t<n>, own networks, volumes,
#    ports and Docker names) and its own fixtures: the scripted mock LLM, the
#    MCP test server and the browser test site. Suites run side by side.
#
# Logs: out/test/<suite>.log. The exit code is the number of failed steps.
set -uo pipefail
# Bash reads scripts as it runs; run from a copy so edits mid-run are safe.
if [[ -z "${TEST_ROOT:-}" ]]; then
  TEST_ROOT=$(cd "$(dirname "$0")/.." && pwd)
  copy=$(mktemp /tmp/unum-test.XXXXXX.sh) && cp "$0" "$copy"
  TEST_ROOT=$TEST_ROOT exec bash "$copy" "$@"
fi
cd "$TEST_ROOT"
# One run at a time: stacks unum-t1.. are shared names.
# The lock is held by this shell only: children close fd 9 (see run_suite),
# so a stray child cannot keep it after the run.
exec 9>/tmp/unum-test.lock
flock -n 9 || { echo "another scripts/test.sh is running"; exit 2; }
export PATH="$HOME/.cargo/bin:$PATH" PYTHONUNBUFFERED=1
OUT=out/test
rm -rf "$OUT" && mkdir -p "$OUT"
start=$(date +%s)

# name: command run with the stack's env (BASE, STACK, ports, tokens)
declare -A SUITES=(
  [e2e]='uv run -q scripts/e2e.py "$BASE" DEV-SETUP'
  [vault]='scripts/vault-check.sh'
  [browser]='scripts/browser-check.sh'
  [mcp-refresh]='uv run -q scripts/mcp_refresh_check.py'
  [ui-subagents]='uv run -q scripts/ui/subagents.py "$BASE" DEV-SETUP "$OUT"'
  [ui-instructions]='uv run -q scripts/ui/instructions.py "$BASE" DEV-SETUP "$OUT"'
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
  [desktop-linux]='UNUM_TEST_BASE="$BASE" UNUM_TEST_ROOT="$OUT/root" xvfb-run -a dbus-run-session -- app/build/linux/x64/debug/bundle/unum'
  [ui-tour-settings-extra]='uv run -q scripts/ui/tour.py "$BASE" DEV-SETUP "$OUT" --part settings-extra'
  [ui-tour-settings]='uv run -q scripts/ui/tour.py "$BASE" DEV-SETUP "$OUT" --part settings'
)
# android and desktop-windows run on the Windows host (WSL2 with Windows
# interop only); on other hosts they are skipped.
ORDER=(android desktop-windows desktop-linux ui-subagents ui-instructions ui-history ui-context ui-drop ui-files ui-models ui-flows ui-tour ui-tour-settings ui-tour-settings-extra e2e ui-flows-phone ui-requests ui-mcp ui-browser ui-projects ui-motion browser vault mcp-refresh)
if (($#)); then
  # `suite*N` runs a suite N times side by side (to find flaky checks).
  ORDER=()
  for a in "$@"; do
    name=${a%%\**}; times=1; [[ $a == *"*"* ]] && times=${a##*\*}
    for ((i = 1; i <= times; i++)); do ORDER+=("$name"); done
  done
fi
for s in "${ORDER[@]}"; do [[ -n "${SUITES[$s]:-}" ]] || { echo "unknown suite $s (${!SUITES[*]})"; exit 2; }; done
if ((! $#)) && [[ ! -x /mnt/c/Windows/System32/WindowsPowerShell/v1.0/powershell.exe ]]; then
  ORDER=("${ORDER[@]/android/}"); ORDER=("${ORDER[@]/desktop-windows/}")
  mapfile -t ORDER < <(printf '%s\n' "${ORDER[@]}" | grep -v '^$')
fi

step() { printf '\033[1;34m== %s\033[0m\n' "$*"; }
failed=()

# ---------------------------------------------------------------------------
# 1. Checks and builds in parallel.
step "checks and builds"
pids=()
run_bg() { local name=$1; shift; ( exec 9>&-; "$@" ) >"$OUT/$name.log" 2>&1 & pids+=("$!:$name"); }
run_bg query-boundary python3 scripts/check_queries.py
run_bg rust bash -c 'cargo fmt --all --check && cargo clippy --workspace --all-targets -- -D warnings && cargo test --workspace && cargo build --example module_check && cargo build -p envd && cargo build --release -p envd'
run_bg flutter bash -c 'cargo build -p unum-core && export UNUM_TEST_SERVER="$PWD/target/debug/unum-server" && cd app && dart format --output=none --set-exit-if-changed lib test && flutter analyze && flutter pub run tinyrack_ui:tinyrack_ui_check --strict && flutter test'
export HUB_INITIAL_TOKEN="$(openssl rand -hex 32)"
run_bg images docker compose -f deploy/compose.yaml build
# The desktop integration test app, built while the images build. Linux
# only here; Windows runs on the Windows host (scripts/desktop-windows.ps1).
if [[ " ${ORDER[*]} " == *" desktop-linux "* ]]; then
  run_bg desktop-build bash -c 'cargo build --release -p envd && cargo build -p unum-core && export UNUM_SERVER="$PWD/target/debug/unum-server" && cd app && flutter build linux --debug -t integration_test/desktop_test.dart'
fi
for p in "${pids[@]}"; do
  if wait "${p%%:*}"; then echo "ok   ${p#*:}"; else echo "FAIL ${p#*:} (see $OUT/${p#*:}.log)"; failed+=("${p#*:}"); fi
done
if [[ " ${failed[*]} " == *" images "* ]]; then
  echo "images did not build; stopping"; exit 1
fi

# ---------------------------------------------------------------------------
# 2. One stack per suite.
# Stack n: ports 27000 + 10n (core) .. ; networks 10.241.n.0/24.
stack_env() {
  local n=$1
  cat <<EOF
STACK=unum-t$n
NET=10.241.$n
UNUM_BIND=127.0.0.1
UNUM_PORT=$((27000 + n * 10))
MOCK_LLM_PORT=$((27002 + n * 10))
MCP_TEST_PORT=$((27003 + n * 10))
TEST_SITE_PORT=$((27004 + n * 10))
EOF
}

# Removes everything of $STACK (also what a crashed or kept run left).
clean_stack() {
  timeout 60 "$@" down -v --remove-orphans -t 2 >/dev/null 2>&1
  docker network rm "$STACK-sandbox" >/dev/null 2>&1
  return 0
}

run_suite() {
  local n=$1 suite=$2 id=$3
  export HUB_INITIAL_TOKEN="$(openssl rand -hex 32)"
  local envf="$OUT/$id.env" log="$OUT/$id.log"
  # Each stack gets its own copy of deploy/.env pointed at its mock LLM.
  stack_env "$n" >"$envf.vars"
  set -a; source "$envf.vars"; set +a
  {
    grep -vE '^(LLM_|UNUM_|HUB_PORT|STACK)' deploy/.env
    echo "LLM_BASE_URL=http://host.docker.internal:$MOCK_LLM_PORT/v1"
    echo "LLM_API_KEY=mock"
    echo "LLM_MODEL=mock-model"
    cat "$envf.vars"
  } >"$envf"
  export ENV_FILE="$PWD/$envf"
  local compose=(docker compose --env-file "$envf" -f deploy/compose.yaml -f deploy/compose.test.yaml)
  local fixtures=()
  python3 scripts/mock_llm.py --port "$MOCK_LLM_PORT" >"$OUT/$id.mock-llm.log" 2>&1 & fixtures+=($!)
  local ttl=3600; [[ $suite == mcp-refresh ]] && ttl=2
  python3 scripts/mcp_test_server.py --port "$MCP_TEST_PORT" --ask-timeout 20 --token-ttl "$ttl" \
    --public-url "http://host.docker.internal:$MCP_TEST_PORT" >"$OUT/$id.mcp.log" 2>&1 & fixtures+=($!)
  python3 scripts/browser_test_site.py --port "$TEST_SITE_PORT" >"$OUT/$id.site.log" 2>&1 & fixtures+=($!)
  export BASE="http://127.0.0.1:$UNUM_PORT"
  export MCP_TEST_URL="http://host.docker.internal:$MCP_TEST_PORT" MCP_TEST_LOCAL="http://127.0.0.1:$MCP_TEST_PORT"
  export TEST_SITE_URL="http://host.docker.internal:$TEST_SITE_PORT" TEST_SITE_LOCAL="http://127.0.0.1:$TEST_SITE_PORT"
  local OUT=$OUT/$id.out
  mkdir -p "$OUT"
  export OUT ENVD_BIN="$PWD/target/debug/envd"
  local status=0
  clean_stack "${compose[@]}"
  {
    echo "stack $STACK on $BASE"
    "${compose[@]}" up -d --wait --wait-timeout 120 core sandbox 2>&1 | tail -3
    for _ in $(seq 120); do curl -sf "$BASE/api/status" >/dev/null && break; sleep 0.5; done
    eval "${SUITES[$suite]}" || status=$?
  } >"$log" 2>&1
  [[ -z "${KEEP:-}" ]] && clean_stack "${compose[@]}"
  kill "${fixtures[@]}" 2>/dev/null
  return $status
}

step "suites: ${ORDER[*]}"
jobs_max=${JOBS:-${#ORDER[@]}}
report() {
  local id=$1 status=$2 secs=$3
  if ((status == 0)); then
    echo "ok   $id ($(grep -cE '^(ok|ok:|captured) |: \+[0-9]+: .* \[E\]|^[0-9:]+ \+[0-9]+:' "$OUT/$id.log") checks, ${secs}s)"
  else
    echo "FAIL $id (${secs}s, see $OUT/$id.log)"
    grep -E '^(FAIL|Traceback|\S*Error)' "$OUT/$id.log" | head -5 | sed 's/^/       /'
    echo "$id" >>"$OUT/.failed"
  fi
}
n=0
for suite in "${ORDER[@]}"; do
  n=$((n + 1))
  while (($(jobs -rp | wc -l) >= jobs_max)); do wait -n 2>/dev/null || true; done
  id=$suite; [[ " ${ORDER[*]} " =~ " $suite ".*" $suite " ]] && id=$suite-$n
  (
    exec 9>&-
    t0=$(date +%s)
    run_suite "$n" "$suite" "$id"
    report "$id" $? $(($(date +%s) - t0))
  ) &
done
wait
[[ -f "$OUT/.failed" ]] && mapfile -t -O "${#failed[@]}" failed <"$OUT/.failed"

echo
echo "$(( $(date +%s) - start ))s, ${#failed[@]} failed${failed:+: ${failed[*]}}"
exit ${#failed[@]}
