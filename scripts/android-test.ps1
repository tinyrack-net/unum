# Phone integration test on the dedicated emulator (unum_test). Run from
# scripts/android-test.sh (WSL) or directly on Windows:
#
#   powershell -File scripts\android-test.ps1 -Commit <sha> -Port 17010
#
# The emulator reaches the test stack at 10.0.2.2:<Port>.
param([Parameter(Mandatory)][string]$Commit, [Parameter(Mandatory)][int]$Port)
$ErrorActionPreference = 'Continue'
function Need($what) { if ($LASTEXITCODE -ne 0) { "FAIL $what"; exit 1 } }

$sdk = "$env:LOCALAPPDATA\Android\Sdk"
$adb = "$sdk\platform-tools\adb.exe"

function Booted { (& $adb shell getprop sys.boot_completed 2>$null) -match '1' }

# The dedicated emulator; started once and left running between runs.
if (-not (& $adb devices | Select-String 'emulator-')) {
  Start-Process "$sdk\emulator\emulator.exe" -ArgumentList '-avd', 'unum_test', '-no-snapshot-save', '-no-boot-anim' -WindowStyle Minimized
  for ($i = 0; $i -lt 180 -and -not (Booted); $i++) { Start-Sleep 1 }
}
if (-not (Booted)) { 'FAIL the emulator did not boot or is not authorized:'; & $adb devices; exit 1 }
& $adb shell cmd location set-location-enabled true | Out-Null

# Taps a system prompt button if one is on screen (one-time OS dialogs such
# as Google's location accuracy; they are the OS, not the app under test).
function Accept-SystemPrompt {
  $xml = (& $adb exec-out uiautomator dump /dev/tty) -join ''
  $m = [regex]::Match($xml, 'text="(Turn on|Agree)"[^>]*bounds="\[(\d+),(\d+)\]\[(\d+),(\d+)\]"')
  if ($m.Success) {
    $x = ([int]$m.Groups[2].Value + [int]$m.Groups[4].Value) / 2
    $y = ([int]$m.Groups[3].Value + [int]$m.Groups[5].Value) / 2
    & $adb shell input tap $x $y
  }
}

Set-Location "$env:USERPROFILE\Workspaces\tinyrack\unum"
git fetch -q origin 2>&1 | Out-Null
git checkout -q --detach $Commit 2>&1 | Out-Null
if ((git rev-parse HEAD) -ne $Commit) { "FAIL windows checkout is not at $Commit (push first)"; exit 1 }
Set-Location app
flutter pub get 2>&1 | Out-Null
cmd /c "flutter build apk --flavor play --debug --target-platform android-x64 -t integration_test/android_test.dart --dart-define=UNUM_TEST_BASE=http://10.0.2.2:$Port 2>&1" | Select -Last 1 | Out-Null
Need 'apk build'
& $adb install -r -g build\app\outputs\flutter-apk\app-play-debug.apk | Out-Null; Need 'install'
& $adb logcat -c
& $adb shell am force-stop net.tinyrack.unum | Out-Null
& $adb shell am start -n net.tinyrack.unum/.MainActivity | Out-Null

# The emulator's GNSS reports a fix only while it receives them.
$feed = Start-Job { param($adb) while ($true) { & $adb emu geo fix 126.978 37.5665 | Out-Null; Start-Sleep -Milliseconds 500 } } -ArgumentList $adb
$log = @()
for ($i = 0; $i -lt 120; $i++) {
  if ($i % 3 -eq 0) { Accept-SystemPrompt }
  $log = & $adb logcat -d -s flutter:I
  if ($log -match 'All tests passed|Some tests failed') { break }
  Start-Sleep 1
}
Stop-Job $feed; Remove-Job $feed -Force
$log | Select-String -Pattern 'All tests passed|Some tests failed|Expected|Actual|reason|Exception|finder' | % { $_.Line }
& $adb shell am force-stop net.tinyrack.unum | Out-Null
if ($log -match 'All tests passed') { 'ok   android test'; exit 0 }
if (-not ($log -match 'tests failed')) { 'FAIL android test: no result within 120 s' }
'FAIL android test'
exit 1
