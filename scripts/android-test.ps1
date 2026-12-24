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
  if (@(& "$sdk\emulator\emulator.exe" -list-avds) -cnotcontains 'unum_test') {
    'FAIL dedicated Android AVD unum_test is not registered; no fallback device allowed'
    exit 1
  }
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
# API 36 may present the full-screen Gboard handwriting tutorial in place
# of the docked IME. Only the dedicated AVD is used; restore its preference.
$handwriting = (& $adb shell settings get secure stylus_handwriting_enabled).Trim()
if ($handwriting -notin 'null','0','1') { 'FAIL unknown AVD handwriting preference'; exit 1 }
try {
  & $adb shell settings put secure stylus_handwriting_enabled 0
  Need 'select docked IME'
& $adb shell am start -n net.tinyrack.unum/.MainActivity | Out-Null

# The emulator's GNSS reports a fix only while it receives them.
$feed = Start-Job { param($adb,$serial) while ($true) { & $adb -s $serial emu geo fix 126.978 37.5665 | Out-Null; Start-Sleep -Milliseconds 500 } } -ArgumentList $adb,$env:ANDROID_SERIAL
$screens = Join-Path (Split-Path $PSScriptRoot -Parent) ("android-" + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $screens -ErrorAction Stop | Out-Null
function Save-Screen($name) {
  if ((& $adb shell dumpsys window | Select-String 'mCurrentFocus=.*net\.tinyrack\.unum/')) {
    $capture = New-Object System.Diagnostics.Process
    $capture.StartInfo.FileName = $adb
    $capture.StartInfo.Arguments = "-s $env:ANDROID_SERIAL exec-out screencap -p"
    $capture.StartInfo.UseShellExecute = $false
    $capture.StartInfo.RedirectStandardOutput = $true
    if ($capture.Start()) {
      $path = if ($name -eq 'pod-android') { "$PSScriptRoot\..\$name.png" } else { "$screens\$name.png" }
      $image = [IO.File]::Create($path)
      try { $capture.StandardOutput.BaseStream.CopyTo($image) } finally { $image.Dispose() }
      $capture.WaitForExit()
      if ($capture.ExitCode -eq 0 -and (Get-Item $path).Length -gt 0) { "android screenshot: $path" }
    }
    $capture.Dispose()
  }
}
$shots = @{'pod-android' = 'native pod round trip'; 'files-page' = 'android collections: continued'; 'files-selected' = 'android collections: selected'}
foreach ($state in 'foreground','queue','agents','keyboard','stopped') {
  $shots["pills-$state"] = "android pills: $state"
}
foreach ($state in "initial","sent","other","returned","history","newchat","fling") { $shots["turn-$state"] = "android turns: $state" }
$captured = @{}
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
  $log = & $adb -s $env:ANDROID_SERIAL logcat -d -s flutter:I
  foreach ($name in $shots.Keys) {
    if (!$captured[$name] -and ($log -match $shots[$name])) {
      Save-Screen $name
      $captured[$name] = $true
    }
  }
  if ($log -match 'All tests passed|Some tests failed') { break }
  Start-Sleep 1
}
Stop-Job $feed; Remove-Job $feed -Force
$log | Select-String -Pattern 'All tests passed|Some tests failed|android turns|android collections|android pills|Expected|Actual|SemanticsHandle|reason|Exception|finder|native pod|Native Pod|resource sync|package:unum_app|integration_test.*dart' | % { $_.Line }
& $adb shell am force-stop net.tinyrack.unum | Out-Null
} finally {
  if ($handwriting -eq 'null') {
    & $adb shell settings delete secure stylus_handwriting_enabled | Out-Null
  } else {
    & $adb shell settings put secure stylus_handwriting_enabled $handwriting
  }
  if ((& $adb shell settings get secure stylus_handwriting_enabled).Trim() -ne $handwriting) {
    throw 'AVD handwriting preference was not restored'
  }
}
if ($log -match 'All tests passed') { 'ok   android test'; exit 0 }
if (-not ($log -match 'tests failed')) { 'FAIL android test: no result within 120 s' }
'FAIL android test'
exit 1
