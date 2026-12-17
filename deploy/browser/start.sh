#!/bin/sh
# Stateless browser for browser-hub. The profile lives in /tmp (tmpfs) and is
# gone when the container stops; sign-in state is kept in the vault instead.
# Chromium only listens on loopback, so socat exposes CDP to the browser
# network, where browser-hub is the only other member.
set -e
chromium \
  --headless=new --no-sandbox --disable-gpu --disable-dev-shm-usage \
  --no-first-run --no-default-browser-check --disable-background-networking \
  --disable-component-update --disable-sync --disable-features=Translate,OptimizationHints,MediaRouter \
  --password-store=basic --use-mock-keychain --window-size=1280,900 \
  --remote-debugging-address=127.0.0.1 --remote-debugging-port=9223 \
  --user-data-dir=/tmp/profile about:blank >/tmp/chromium.log 2>&1 &
exec socat TCP-LISTEN:9222,fork,reuseaddr TCP:127.0.0.1:9223
