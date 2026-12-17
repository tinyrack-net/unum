#!/usr/bin/env bash
# Runs scripts/desktop-windows.ps1 on the Windows host (WSL2 only). The
# Windows checkout is moved to this commit (push first).
#
#   scripts/test.sh desktop-windows
set -euo pipefail
BASE=$1
head=$(git rev-parse HEAD)
ps=/mnt/c/Windows/System32/WindowsPowerShell/v1.0/powershell.exe
cd /mnt/c
timeout 600 "$ps" -NoProfile -NonInteractive -ExecutionPolicy Bypass -Command \
  "cd \$env:USERPROFILE\\Workspaces\\tinyrack\\agent; git fetch -q origin 2>&1 | Out-Null; git checkout -q --detach $head 2>&1 | Out-Null; & \"\$env:USERPROFILE\\Workspaces\\tinyrack\\agent\\scripts\\desktop-windows.ps1\" -Commit $head -Base $BASE"
