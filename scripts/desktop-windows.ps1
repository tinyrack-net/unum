# Desktop integration test, natively on Windows. Run from
# scripts/desktop-windows.sh (WSL) or directly:
#
#   powershell -File scripts\desktop-windows.ps1 -Commit <sha> -Base http://127.0.0.1:17010
param([Parameter(Mandatory)][string]$Commit, [Parameter(Mandatory)][string]$Base)
$ErrorActionPreference = 'Continue'
function Need($what) { if ($LASTEXITCODE -ne 0) { "FAIL $what"; exit 1 } }
Set-Location "$env:USERPROFILE\Workspaces\tinyrack\unum"
git fetch -q origin 2>&1 | Out-Null
git checkout -q --detach $Commit 2>&1 | Out-Null
if ((git rev-parse HEAD) -ne $Commit) { "FAIL windows checkout is not at $Commit (push first)"; exit 1 }
cmd /c 'cargo build --release -p envd 2>&1' | Select -Last 1 | Out-Null; Need 'envd build'
cmd /c 'cargo build -p unum-core 2>&1' | Select -Last 1 | Out-Null; Need 'server build'
$env:UNUM_SERVER = (Resolve-Path target/debug/unum-server.exe).Path
Set-Location app
flutter pub get 2>&1 | Out-Null
cmd /c 'flutter build windows --debug -t integration_test/desktop_test.dart 2>&1' | Select -Last 2 | Out-Null; Need 'app build'
$env:UNUM_TEST_BASE = $Base
$env:UNUM_TEST_ROOT = "$env:TEMP\unum-desktop-test"
$log = "$env:TEMP\unum-desktop-test-$PID.log"
$p = Start-Process -FilePath build\windows\x64\runner\Debug\unum.exe -PassThru -NoNewWindow -RedirectStandardOutput $log
if (-not $p.WaitForExit(120000)) { $p.Kill(); 'FAIL desktop test: no result within 120 s'; exit 1 }
Get-Content $log | Select-String -Pattern '^(ok|FAIL)|Expected|Actual|reason|Exception' | % { $_.Line }
if (-not (Select-String -Path $log -Pattern '^ok   desktop test' -Quiet)) { 'FAIL desktop test: missing success marker'; exit 1 }
exit $p.ExitCode
