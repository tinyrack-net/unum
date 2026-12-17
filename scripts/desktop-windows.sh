#!/usr/bin/env bash
# Runs the desktop integration test natively on the Windows host (WSL2 only):
# pushes nothing; the Windows checkout must be at the same commit (the
# script checks), builds there and runs the bundle against BASE.
#
#   scripts/test.sh desktop-windows
set -euo pipefail
BASE=$1
ps=/mnt/c/Windows/System32/WindowsPowerShell/v1.0/powershell.exe
[[ -x $ps ]] || { echo "not on WSL with Windows interop"; exit 1; }
head=$(git rev-parse HEAD)
cd /mnt/c
"$ps" -NoProfile -NonInteractive -Command "
  \$ErrorActionPreference = 'Continue'
  function Need(\$what) { if (\$LASTEXITCODE -ne 0) { Write-Output \"FAIL \$what\"; exit 1 } }
  cd \$env:USERPROFILE\\Workspaces\\tinyrack\\agent
  git fetch -q origin 2>&1 | Out-Null
  git checkout -q --detach $head 2>&1 | Out-Null
  if ((git rev-parse HEAD) -ne '$head') { Write-Output 'FAIL windows checkout is not at $head (push first)'; exit 1 }
  cmd /c 'cargo build --release -p envd 2>&1' | Select -Last 1 | Out-Null; Need 'envd build'
  cd app
  flutter pub get 2>&1 | Out-Null
  cmd /c 'flutter build windows --debug -t integration_test/desktop_test.dart 2>&1' | Select -Last 2 | Out-Null; Need 'app build'
  \$env:AGENT_TEST_BASE = '$BASE'
  \$env:AGENT_TEST_ROOT = \"\$env:TEMP\\agent-desktop-test\"
  \$p = Start-Process -FilePath build\\windows\\x64\\runner\\Debug\\agent.exe -PassThru -Wait -NoNewWindow -RedirectStandardOutput \"\$env:TEMP\\agent-desktop-test-$$.log\"
  Get-Content \"\$env:TEMP\\agent-desktop-test-$$.log\" | Select-String -Pattern '^(ok|FAIL)|Expected|Actual|reason|Exception' | % { \$_.Line }
  exit \$p.ExitCode
"
