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
exit $LASTEXITCODE
