#!/usr/bin/env bash
# Local UI dev loop: build the Flutter web client and serve it from a local
# standalone unum-server.
#
#   scripts/ui/dev.sh build     # flutter build web (profile, source maps)
#   scripts/ui/dev.sh start     # persistent worktree-local server on a random port
#   scripts/ui/dev.sh stop
#
# Set UI_PG_SOCKET to a dedicated local PostgreSQL 18 peer socket directory
# with the broker and core/hub/vault roles and databases already provisioned.
# Set UI_PG_PORT to its socket port. Reuse this fixture only with its data dir.
set -euo pipefail
cd "$(dirname "$0")/../.."
export PATH="$HOME/.local/share/mise/shims:$HOME/.cargo/bin:$PATH"
PORT=${UI_PORT:-0}
umask 077
mkdir -p .tmp
exec 9>.tmp/ui-core.lock
flock -n 9 || exit 1
DATA=.tmp/ui-core-pg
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
    [[ $PORT =~ ^(0|[1-9][0-9]{0,4})$ && $PORT -le 65535 ]] || { echo 'Invalid UI_PORT' >&2; exit 2; }
    socket=${UI_PG_SOCKET:?set UI_PG_SOCKET to the dedicated UI fixture directory}
    pgport=${UI_PG_PORT:?set UI_PG_PORT to the fixture port}
    [[ $socket =~ ^/[a-zA-Z0-9_./-]+$ && $pgport =~ ^[1-9][0-9]{0,4}$ &&
       $pgport -le 65535 && -S $socket/.s.PGSQL.$pgport ]] || {
      echo 'Expected a dedicated local UI PostgreSQL socket' >&2; exit 2;
    }
    [[ ! -e $PIDFILE ]] || { echo 'Run stop before starting another UI server' >&2; exit 1; }
    cargo build -q -p unum-core
    mkdir -p "$DATA"
    # No inherited deployment credentials, DB overrides, or external browser.
    pg_url() { printf 'postgres://%s@localhost:%s/%s?host=%s&sslmode=disable' "$1" "$pgport" "$1" "$socket"; }
    env -i PATH="$PATH" HOME="$PWD/$DATA" BROWSER_BACKEND=disabled \
      DATABASE_URL="$(pg_url core)" HUB_DATABASE_URL="$(pg_url hub)" VAULT_DATABASE_URL="$(pg_url vault)" \
      CORE_LISTEN=127.0.0.1:$PORT CORE_DATA_DIR=$DATA CORE_WEB_DIR=app/build/web \
      RUST_LOG=unum_server=info \
      nohup target/debug/unum-server 9>&- >.tmp/ui-core.log 2>&1 &
    pid=$!
    echo "$pid $(awk '{print $22}' "/proc/$pid/stat")" >"$PIDFILE"
    for _ in {1..50}; do
      kill -0 "$pid" || exit 1
      PORT=$(grep 'unum-server listening' .tmp/ui-core.log | grep -oE '127\.0\.0\.1:[0-9]+' | cut -d: -f2 || :)
      [[ -n $PORT ]] && curl --noproxy 127.0.0.1 -sf "http://127.0.0.1:$PORT/healthz" >/dev/null && break
      sleep 0.1
    done
    [[ -n $PORT ]] && curl --noproxy 127.0.0.1 -fsS "http://127.0.0.1:$PORT/healthz" >/dev/null || { stop; exit 1; }
    sed -n 's/.*setup code \([A-Z0-9-]*\).*/\1/p' .tmp/ui-core.log | tail -1 >.tmp/ui-core.code
    echo "core on http://127.0.0.1:$PORT (first-run code, if needed: .tmp/ui-core.code)"
    ;;
  stop) stop ;;
  *) echo "usage: $0 build|start|stop" >&2; exit 2 ;;
esac
