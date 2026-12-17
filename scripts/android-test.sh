#!/usr/bin/env bash
# Runs the phone integration test on the dedicated Windows emulator
# (agent_test), natively on the Windows host (WSL2 only). The Windows checkout
# is moved to this commit (push first).
#
#   scripts/test.sh android
set -euo pipefail
BASE=$1   # as WSL sees it, e.g. http://127.0.0.1:17010
port=${BASE##*:}
ps=/mnt/c/Windows/System32/WindowsPowerShell/v1.0/powershell.exe
# Never wait forever on Windows: a stuck emulator fails the suite.
ps="timeout 600 $ps"
head=$(git rev-parse HEAD)
cd /mnt/c
$ps -NoProfile -NonInteractive -Command "
  \$ErrorActionPreference = 'Continue'
  function Need(\$what) { if (\$LASTEXITCODE -ne 0) { Write-Output \"FAIL \$what\"; exit 1 } }
  \$sdk = \"\$env:LOCALAPPDATA\\Android\\Sdk\"
  \$adb = \"\$sdk\\platform-tools\\adb.exe\"
  # The dedicated emulator; started once and left running between runs.
  \$running = & \$adb devices | Select-String 'emulator-' 
  if (-not \$running) {
    Start-Process \"\$sdk\\emulator\\emulator.exe\" -ArgumentList '-avd','agent_test','-no-snapshot-save','-no-boot-anim','-gpu','auto' -WindowStyle Minimized
    for (\$i = 0; \$i -lt 180; \$i++) { if ((& \$adb shell getprop sys.boot_completed 2>\$null) -match '1') { break }; Start-Sleep 1 }
  }
  if (-not ((& \$adb shell getprop sys.boot_completed 2>\$null) -match '1')) {
    Write-Output 'FAIL the emulator did not boot or is not authorized (adb devices):'; & \$adb devices; exit 1
  }
  & \$adb shell settings put secure location_mode 3 | Out-Null
  & \$adb emu geo fix 126.978 37.5665 | Out-Null
  cd \$env:USERPROFILE\\Workspaces\\tinyrack\\agent
  git fetch -q origin 2>&1 | Out-Null
  git checkout -q --detach $head 2>&1 | Out-Null
  if ((git rev-parse HEAD) -ne '$head') { Write-Output 'FAIL windows checkout is not at $head (push first)'; exit 1 }
  cd app
  flutter pub get 2>&1 | Out-Null
  # The emulator reaches this host at 10.0.2.2; Windows forwards it to WSL.
  # Location permission is granted up front (no system dialog to tap).
  cmd /c 'flutter build apk --debug --target-platform android-x64 -t integration_test/android_test.dart --dart-define=AGENT_TEST_BASE=http://10.0.2.2:$port 2>&1' | Select -Last 1 | Out-Null; Need 'apk build'
  & \$adb install -r -g build\\app\\outputs\\flutter-apk\\app-debug.apk | Out-Null; Need 'install'
  & \$adb shell pm grant net.tinyrack.agent_app android.permission.ACCESS_FINE_LOCATION | Out-Null
  & \$adb shell pm grant net.tinyrack.agent_app android.permission.ACCESS_COARSE_LOCATION | Out-Null
  & \$adb logcat -c
  & \$adb shell am start -W -n net.tinyrack.agent_app/.MainActivity | Out-Null
  # The emulator's GNSS reports a fix only while it receives them: send one
  # every half second in the background while the test runs.
  \$feed = Start-Job { param(\$adb) while (\$true) { & \$adb emu geo fix 126.978 37.5665 | Out-Null; Start-Sleep -Milliseconds 500 } } -ArgumentList \$adb
  for (\$i = 0; \$i -lt 120; \$i++) {
    # System prompts the emulator may show once (Google location accuracy):
    # accept them; they are the OS, not the app under test.
    if (\$i % 3 -eq 0) {
      \$xml = (& \$adb exec-out uiautomator dump /dev/tty) -join ''
      \$m = [regex]::Match(\$xml, 'text="(Turn on|Agree)"[^>]*bounds="\[(\d+),(\d+)\]\[(\d+),(\d+)\]"')
      if (\$m.Success) { & \$adb shell input tap ((([int]\$m.Groups[2].Value) + [int]\$m.Groups[4].Value) / 2) ((([int]\$m.Groups[3].Value) + [int]\$m.Groups[5].Value) / 2) }
    }
    \$log = & \$adb logcat -d -s flutter:I
    if (\$log -match 'All tests passed|Some tests failed|tests failed') { break }
    Start-Sleep 1
  }
  Stop-Job \$feed; Remove-Job \$feed -Force
  \$log | Select-String -Pattern 'All tests passed|Some tests failed|Expected|Actual|reason|Exception' | % { \$_.Line }
  & \$adb shell am force-stop net.tinyrack.agent_app | Out-Null
  if (\$log -match 'All tests passed') { 'ok   android test'; exit 0 } else { 'FAIL android test'; exit 1 }
"
