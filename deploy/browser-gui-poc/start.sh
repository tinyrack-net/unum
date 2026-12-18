#!/bin/sh
set -eu
# Refuse to start if the runtime cannot support Chromium's namespace sandbox.
unshare -Ur true || { echo 'Chromium requires user namespaces.' >&2; exit 1; }
exec chromium --user-data-dir=/tmp/preview-profile --no-first-run \
  --no-default-browser-check --start-maximized file:///opt/preview/index.html
