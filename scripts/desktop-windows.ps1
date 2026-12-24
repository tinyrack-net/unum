# Desktop integration test, natively on Windows. Run from
# scripts/desktop-windows.sh (WSL) or directly:
#
#   powershell -File scripts\desktop-windows.ps1 -Base http://127.0.0.1:17010
param([Parameter(Mandatory)][string]$Base)
$ErrorActionPreference = 'Continue'
function Need($what) { if ($LASTEXITCODE -ne 0) { "FAIL $what"; exit 1 } }
Set-Location (Split-Path $PSScriptRoot -Parent)
cmd /c 'cargo build --release -p envd 2>&1' | Select -Last 1 | Out-Null; Need 'envd build'
cmd /c 'cargo build -p unum-core 2>&1' | Select -Last 1 | Out-Null; Need 'server build'
$env:UNUM_SERVER = (Resolve-Path target/debug/unum-server.exe).Path
Set-Location app
flutter pub get 2>&1 | Out-Null
cmd /c 'flutter build windows --debug -t integration_test/desktop_test.dart 2>&1' | Select -Last 18; Need 'app build'
$env:UNUM_TEST_BASE = $Base
$env:UNUM_TEST_ROOT = "$PWD\build\desktop-test-root"
$log = "$PWD\build\desktop-test.log"
$p = Start-Process -FilePath build\windows\x64\runner\Debug\unum.exe -PassThru -NoNewWindow -RedirectStandardOutput $log
if (-not $p.WaitForExit(120000)) { $p.Kill(); 'FAIL desktop test: no result within 120 s'; exit 1 }
Get-Content $log | Select-String -Pattern '^(ok|FAIL)|Expected|Actual|reason|Exception|integration_test.*dart|package:unum_app|finder|Native Pod|Bad state|windows turns' | % { $_.Line }
if (-not (Select-String -Path $log -Pattern '^ok   desktop test' -Quiet)) { 'FAIL desktop test: missing success marker'; exit 1 }
exit $p.ExitCode
