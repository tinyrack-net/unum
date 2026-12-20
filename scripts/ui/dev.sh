#!/usr/bin/env bash
# Local UI dev loop: build the Flutter web client and serve it from a local
# standalone unum-server.
#
#   scripts/ui/dev.sh build     # flutter build web (profile, source maps)
#   scripts/ui/dev.sh start     # fresh worktree-local server on a random port
#   scripts/ui/dev.sh stop
#
# Needs deploy/.env (LLM_*).
set -euo pipefail
cd "$(dirname "$0")/../.."
export PATH="$HOME/.local/share/mise/shims:$HOME/.cargo/bin:$PATH"
PORT=${UI_PORT:-0}
mkdir -p .tmp
exec 9>.tmp/ui-core.lock
flock -n 9 || exit 1
DATA=.tmp/ui-core
PIDFILE=.tmp/ui-core.pid

stop() {
  if [[ -f $PIDFILE ]]; then
    read -r pid start <"$PIDFILE" || { echo 'Unrecognized PID file; check manually'; exit 1; }
    if [[ -d /proc/$pid ]]; then
      [[ $(readlink "/proc/$pid/cwd") == "$PWD" && $(awk '{print $22}' "/proc/$pid/stat") == "$start" ]] || { echo 'PID owner changed'; exit 1; }
      kill "$pid"
      for _ in {1..50}; do [[ -d /proc/$pid ]] || break; sleep .1; done
      [[ ! -d /proc/$pid ]] || exit 1
    fi
    rm -f "$PIDFILE"
  fi
}

case "${1:-}" in
  build)
    (cd app && flutter build web --profile --source-maps --no-web-resources-cdn 2>&1 | tail -3)
    ;;
  start)
    stop
    cargo build -q -p unum-core
    rm -rf "$DATA"; mkdir -p "$DATA"
    set -a; source deploy/.env; set +a
    CORE_LISTEN=127.0.0.1:$PORT CORE_DATA_DIR=$DATA CORE_WEB_DIR=app/build/web \
      HUB_INITIAL_TOKEN= RUST_LOG=unum_server=info \
      nohup target/debug/unum-server 9>&- >.tmp/ui-core.log 2>&1 &
    pid=$!
    echo "$pid $(awk '{print $22}' "/proc/$pid/stat")" >"$PIDFILE"
    for _ in {1..50}; do
      kill -0 "$pid" || exit 1
      PORT=$(grep 'unum-server listening' .tmp/ui-core.log | grep -oE '127\.0\.0\.1:[0-9]+' | cut -d: -f2 || :)
      [[ -n $PORT ]] && curl -sf "http://127.0.0.1:$PORT/healthz" >/dev/null && break
      sleep 0.1
    done
    [[ -n $PORT ]] && curl -fsS "http://127.0.0.1:$PORT/healthz" >/dev/null || { stop; exit 1; }
    sed -n 's/.*setup code \([A-Z0-9-]*\).*/\1/p' .tmp/ui-core.log | tail -1 >.tmp/ui-core.code
    echo "core on http://127.0.0.1:$PORT setup code $(cat .tmp/ui-core.code)"
    ;;
  stop) stop ;;
  *) echo "usage: $0 build|start|stop" >&2; exit 2 ;;
esac
