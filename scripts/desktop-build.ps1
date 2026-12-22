$ErrorActionPreference = 'Stop'
Set-Location "$PSScriptRoot/.."
cargo build --locked --release -p unum-core -p envd
if ($LASTEXITCODE) { exit $LASTEXITCODE }
Set-Location app
flutter pub get
if ($LASTEXITCODE) { exit $LASTEXITCODE }
flutter build web --release --no-web-resources-cdn
if ($LASTEXITCODE) { exit $LASTEXITCODE }
flutter build windows --release
if ($LASTEXITCODE) { exit $LASTEXITCODE }
Set-Location ..
$cpu = if ([Environment]::GetEnvironmentVariable('PROCESSOR_ARCHITECTURE', 'Machine') -eq 'ARM64') { 'arm64' } else { 'x64' }
python native/browser/bundle.py native "app/build/windows/$cpu/runner/Release"
exit $LASTEXITCODE
