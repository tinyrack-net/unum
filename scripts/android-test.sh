#!/usr/bin/env bash
# Runs scripts/android-test.ps1 on the Windows host (WSL2 only): the phone
# integration test on the dedicated agent_test emulator. The Windows checkout
# is moved to this commit (push first).
#
#   scripts/test.sh android
set -euo pipefail
BASE=$1   # as WSL sees it, e.g. http://127.0.0.1:17010
head=$(git rev-parse HEAD)
ps=/mnt/c/Windows/System32/WindowsPowerShell/v1.0/powershell.exe
cd /mnt/c
# Never wait forever on Windows: a stuck emulator fails the suite.
timeout 600 "$ps" -NoProfile -NonInteractive -ExecutionPolicy Bypass -Command \
  "cd \$env:USERPROFILE\\Workspaces\\tinyrack\\agent; git fetch -q origin 2>&1 | Out-Null; git checkout -q --detach $head 2>&1 | Out-Null; & \"\$env:USERPROFILE\\Workspaces\\tinyrack\\agent\\scripts\\android-test.ps1\" -Commit $head -Port ${BASE##*:}"
