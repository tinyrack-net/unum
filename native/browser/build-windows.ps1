# Supply the local .tar.xz and a server directory without a browser/ child.
param(
  [Parameter(Mandatory, Position=0)][string]$Archive,
  [Parameter(Mandatory, Position=1)][string]$ServerDirectory
)
$ErrorActionPreference = 'Stop'
foreach ($path in $Archive, $ServerDirectory) {
  if ($path -notmatch '^(?:[A-Za-z]:[\\/]|\\\\)') { throw "Expected absolute path: $path" }
}
$output = Join-Path $ServerDirectory 'browser'
if (Test-Path -LiteralPath $output) { throw "Already exists: $output" }

switch ([Environment]::GetEnvironmentVariable('PROCESSOR_ARCHITECTURE', 'Machine')) {
  'AMD64' { $platform = 'windows-amd64'; $arch = 'x64'; $tools = 'x86.x64' }
  'ARM64' { $platform = 'windows-arm64'; $arch = 'ARM64'; $tools = 'ARM64' }
  default { throw 'Expected native Windows x64 or ARM64' }
}
$vswhere = "${env:ProgramFiles(x86)}\Microsoft Visual Studio\Installer\vswhere.exe"
$instance = & $vswhere -products '*' -version '[17.0,19.0)' -latest `
  -requires "Microsoft.VisualStudio.Component.VC.Tools.$tools" -format json | ConvertFrom-Json
if (!$instance) { throw "Visual Studio 2022 or 2026 with $arch C++ tools required" }
$vs = $instance.installationPath
$generator = switch (([version]$instance.installationVersion).Major) {
  17 { 'Visual Studio 17 2022' }
  18 { 'Visual Studio 18 2026' }
  default { throw 'Unsupported Visual Studio version' }
}

$work = Join-Path $env:TEMP ('unum-cef-build-' + [guid]::NewGuid().ToString('N').Substring(0,12))
New-Item -ItemType Directory -Path $work | Out-Null
Write-Host "CEF SDK and build logs: $work"
Push-Location -LiteralPath $work
try {
  Copy-Item -LiteralPath $Archive -Destination minimal.tar.xz
  python "$PSScriptRoot\sdk.py" $platform --verify minimal.tar.xz | Out-Null
  if ($LASTEXITCODE) { throw "Invalid $platform Minimal archive" }
  tar -xf minimal.tar.xz --strip-components 1
  if ($LASTEXITCODE) { throw 'Extraction failed' }
  $lock = Get-Content -Raw -LiteralPath "$PSScriptRoot\cef.lock.json" | ConvertFrom-Json
  $hashes = $lock.platforms.$platform.release_sha256
  foreach ($file in 'bootstrap.exe', 'libcef.dll') {
    if ((Get-FileHash -LiteralPath "Release\$file" -Algorithm SHA256).Hash -ne $hashes.$file) {
      throw "CEF binary hash mismatch: $file"
    }
  }
  cmake -S . -B b -G $generator -A $arch "-DCMAKE_GENERATOR_INSTANCE=$vs" `
    -DUSE_SANDBOX=ON -DUSE_ATL=OFF > configure.log
  if ($LASTEXITCODE) { throw 'Configure failed' }
  cmake --build b --config Release --target libcef_dll_wrapper --parallel 12 > build.log
  if ($LASTEXITCODE) { throw 'Wrapper build failed' }
  & "$PSScriptRoot\build-win.cmd" $vs $arch
  if ($LASTEXITCODE) { throw 'Host build failed' }
  python "$PSScriptRoot\pack-locales.py" Resources/locales
  if ($LASTEXITCODE) { throw 'CEF locale selection failed' }
  New-Item -Type Directory -Path $output | Out-Null
  Copy-Item Release/* $output -Exclude *.lib,bootstrapc.exe
  Copy-Item Resources/* $output -Recurse
  Copy-Item LICENSE.txt,CREDITS.html,unum_browser.dll $output
  Write-Host "Built $output\bootstrap.exe --module=unum_browser"
} finally { Pop-Location }
