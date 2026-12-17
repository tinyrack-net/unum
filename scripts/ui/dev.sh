#!/usr/bin/env bash
# Local UI dev loop: build the Flutter web client and serve it from a local
# agent-core that talks to the env-hub of the compose stack.
#
#   scripts/ui/dev.sh build     # flutter build web (profile, source maps)
#   scripts/ui/dev.sh start     # (re)start core on :7002 with a fresh data dir
#   scripts/ui/dev.sh stop
#
# Needs deploy/.env (HUB_API_TOKEN, LLM_*) and the compose env-hub on :7100.
set -euo pipefail
cd "$(dirname "$0")/../.."
export PATH="$HOME/.local/share/mise/shims:$HOME/.cargo/bin:$PATH"
PORT=${UI_PORT:-7002}
DATA=.tmp/ui-core
PIDFILE=.tmp/ui-core.pid

stop() {
  if [[ -f $PIDFILE ]]; then kill "$(cat $PIDFILE)" 2>/dev/null || true; rm -f $PIDFILE; fi
}

case "${1:-}" in
  build)
    (cd app && flutter build web --profile --source-maps --no-web-resources-cdn 2>&1 | tail -3)
    ;;
  start)
    stop
    cargo build -q -p agent-core
    rm -rf "$DATA"; mkdir -p "$DATA"
    set -a; source deploy/.env; set +a
    CORE_LISTEN=127.0.0.1:$PORT CORE_DATA_DIR=$DATA CORE_WEB_DIR=app/build/web \
      HUB_URL=http://127.0.0.1:7100 RUST_LOG=agent_core=info \
      nohup target/debug/agent-core >.tmp/ui-core.log 2>&1 &
    echo $! >$PIDFILE
    for _ in $(seq 50); do curl -sf "http://127.0.0.1:$PORT/healthz" >/dev/null && break; sleep 0.1; done
    sed -n 's/.*setup code \([A-Z0-9-]*\).*/\1/p' .tmp/ui-core.log | tail -1 >.tmp/ui-core.code
    echo "core on http://127.0.0.1:$PORT setup code $(cat .tmp/ui-core.code)"
    ;;
  stop) stop ;;
  *) echo "usage: $0 build|start|stop" >&2; exit 2 ;;
esac
