#!/bin/sh
# Stateless browser for browser-hub. The profile lives in /tmp (tmpfs) and is
# never reused after a restart; sign-in state is kept in the vault instead.
# Chromium only listens on loopback, so socat exposes CDP to the browser
# network, where browser-hub is the only other member.
set -eu
# Kubernetes retains emptyDir across container restarts. Let Xvfb select a
# free display rather than attaching to a stale display or unlinking its lock.
umask 077
work=$(mktemp -d /tmp/unum-browser.XXXXXXXX)
Xvfb -displayfd 3 -screen 0 1280x1000x24 -nolisten tcp -noreset 3>"$work/display" &
xpid=$!
for i in $(seq 1 100); do
  kill -0 "$xpid"
  if [ -s "$work/display" ]; then
    display=$(cat "$work/display")
    case "$display" in ''|*[!0-9]*) exit 1;; esac
    export DISPLAY=":$display"
    xdpyinfo >/dev/null 2>&1 && break
  fi
  sleep .05
done
: "${DISPLAY:?Xvfb did not become ready}"
xdpyinfo >/dev/null
socat TCP-LISTEN:9222,fork,reuseaddr TCP:127.0.0.1:9223 &
exec chromium \
  --disable-gpu --disable-dev-shm-usage \
  --no-first-run --no-default-browser-check --disable-background-networking \
  --disable-component-update --disable-sync --disable-features=Translate,OptimizationHints,MediaRouter \
  --password-store=basic --use-mock-keychain --window-size=1280,900 \
  --remote-debugging-address=127.0.0.1 --remote-debugging-port=9223 \
  --user-data-dir="$work/profile" about:blank
