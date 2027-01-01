$ErrorActionPreference = 'Stop'
Set-Location "$PSScriptRoot/.."
cargo build --locked --release -p envd
if ($LASTEXITCODE) { exit $LASTEXITCODE }
Set-Location app
flutter pub get
if ($LASTEXITCODE) { exit $LASTEXITCODE }
flutter build windows --release
$status = $LASTEXITCODE
Set-Location ..
exit $status
