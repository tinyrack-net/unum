# Phone integration test on the dedicated emulator (unum_test). Run from
# scripts/android-test.sh (WSL) or directly on Windows:
#
#   powershell -File scripts\android-test.ps1 -Port 17010
#
# The emulator reaches the test stack at 10.0.2.2:<Port>.
param([Parameter(Mandatory)][int]$Port)
$ErrorActionPreference = 'Continue'
function Need($what) { if ($LASTEXITCODE -ne 0) { "FAIL $what"; exit 1 } }

$sdk = "$env:LOCALAPPDATA\Android\Sdk"
$adb = "$sdk\platform-tools\adb.exe"

# Never fall back to adb's default device, even when one device is attached.
$env:ANDROID_SERIAL = 'emulator-5580'
function Booted { (& $adb shell getprop sys.boot_completed 2>$null) -match '1' }

# The dedicated emulator; started once and left running between runs.
$serial = & $adb devices | Where-Object { $_ -match '^emulator-\d+\s+device' } | ForEach-Object {
  $id = ($_ -split '\s+')[0]
  if ((& $adb -s $id emu avd name | Select-Object -First 1) -eq 'unum_test') { $id }
}
if ($serial) { $env:ANDROID_SERIAL = @($serial)[0] } else {
  Start-Process "$sdk\emulator\emulator.exe" -ArgumentList '-avd', 'unum_test', '-port', '5580', '-no-snapshot-save', '-no-boot-anim' -WindowStyle Minimized
  for ($i = 0; $i -lt 180 -and -not (Booted); $i++) { Start-Sleep 1 }
}
if (-not (Booted)) { 'FAIL the emulator did not boot or is not authorized:'; & $adb devices; exit 1 }
if ((& $adb emu avd name | Select-Object -First 1) -ne 'unum_test') { 'FAIL wrong AVD'; exit 1 }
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

Set-Location (Split-Path $PSScriptRoot -Parent)
Set-Location app
flutter pub get 2>&1 | Out-Null
cmd /c "flutter build apk --flavor play --debug --target-platform android-x64 -t integration_test/android_test.dart --dart-define=UNUM_TEST_BASE=http://10.0.2.2:$Port 2>&1" | Select -Last 25
Need 'apk build'
& $adb install -r -g build\app\outputs\flutter-apk\app-play-debug.apk | Out-Null; Need 'install'
& $adb logcat -c
& $adb shell am force-stop net.tinyrack.unum | Out-Null
& $adb shell am start -n net.tinyrack.unum/.MainActivity | Out-Null

# The emulator's GNSS reports a fix only while it receives them.
$feed = Start-Job { param($adb) while ($true) { & $adb emu geo fix 126.978 37.5665 | Out-Null; Start-Sleep -Milliseconds 500 } } -ArgumentList $adb
$log = @()
for ($i = 0; $i -lt 120; $i++) {
  # UIAutomator toggles accessibility while dumping the view hierarchy.
  # Do not start it during layout tests: their semantics handles must stay stable.
  if ($i % 3 -eq 0 -and ($log -match 'resource sync:')) {
    # Avoid opening a UIAutomator accessibility session while Flutter is
    # finishing the test if Android is not showing a system prompt.
    $focused = & $adb shell dumpsys window | Select-String 'mCurrentFocus='
    if ($focused -match 'permissioncontroller|com.google.android.gms') { Accept-SystemPrompt }
  }
  $log = & $adb logcat -d -s flutter:I
  if (!$captured -and ($log -match 'native pod round trip')) {
    $captured = $true
    if ((& $adb shell dumpsys window | Select-String 'mCurrentFocus=.*net.tinyrack.unum')) {
      $capture = New-Object System.Diagnostics.Process
      $capture.StartInfo.FileName = $adb
      $capture.StartInfo.Arguments = "-s $env:ANDROID_SERIAL exec-out screencap -p"
      $capture.StartInfo.UseShellExecute = $false
      $capture.StartInfo.RedirectStandardOutput = $true
      if ($capture.Start()) {
        $image = [IO.File]::Create("$PSScriptRoot\..\pod-android.png")
        try { $capture.StandardOutput.BaseStream.CopyTo($image) } finally { $image.Dispose() }
        $capture.WaitForExit()
      }
      $capture.Dispose()
    }
  }
  if ($log -match 'All tests passed|Some tests failed') { break }
  Start-Sleep 1
}
Stop-Job $feed; Remove-Job $feed -Force
$log | Select-String -Pattern 'All tests passed|Some tests failed|Expected|Actual|SemanticsHandle|reason|Exception|finder|native pod|Native Pod|resource sync|package:unum_app|integration_test.*dart' | % { $_.Line }
& $adb shell am force-stop net.tinyrack.unum | Out-Null
if ($log -match 'All tests passed') { 'ok   android test'; exit 0 }
if (-not ($log -match 'tests failed')) { 'FAIL android test: no result within 120 s' }
'FAIL android test'
exit 1
