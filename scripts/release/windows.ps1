param([ValidateSet('amd64','arm64')][string]$Arch)
$ErrorActionPreference = 'Stop'
$cpu = if ($Arch -eq 'amd64') { 'x64' } else { 'arm64' }
$env:WIN_ARCH = if ($cpu -eq 'x64') { 'x64compatible' } else { 'arm64' }
$env:BUNDLE = (Resolve-Path "app/build/windows/$cpu/runner/Release").Path
$env:DIST = (New-Item -Force -ItemType Directory 'out/desktop').FullName
$env:BASENAME = "unum-$env:VERSION-windows-$Arch"
if (!(Test-Path "$env:BUNDLE/unum.exe")) { throw 'Unum executable missing' }
python native/browser/bundle.py "windows-$Arch" $env:BUNDLE
if ($LASTEXITCODE) { throw 'CEF packaging failed' }
python "$PSScriptRoot/desktop.py" verify "windows-$Arch" $env:BUNDLE
if ($LASTEXITCODE) { throw 'Invalid desktop bundle' }
# The updater runs outside the installation directory. Statically link the CRT.
& "$PSScriptRoot/test_windows_update.ps1"
$target = if ($Arch -eq 'amd64') { 'x86_64-pc-windows-msvc' } else { 'aarch64-pc-windows-msvc' }
& rustc --edition 2024 --target $target -C target-feature=+crt-static -O native/windows_updater.rs -o "$env:BUNDLE/unum-updater.exe"
if ($LASTEXITCODE) { throw 'Updater build failed' }
# Include the matching Visual C++ runtime for machines without Visual Studio.
$vs = & "${env:ProgramFiles(x86)}/Microsoft Visual Studio/Installer/vswhere.exe" -latest -products '*' -property installationPath
$crt = Get-ChildItem "$vs/VC/Redist/MSVC/*/$cpu/Microsoft.VC*.CRT" -Directory | Sort-Object FullName -Descending | Select-Object -First 1
if (!$crt) { throw "Visual C++ runtime not found for $cpu" }
Copy-Item "$($crt.FullName)/*.dll" $env:BUNDLE -Force
if ($Arch -eq 'arm64') {
  # Load the packaged plugin (including its EGL/GLES imports) on the native runner.
  Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
public static class MediaCheck {
  [DllImport("libmpv-2.dll")] public static extern IntPtr mpv_create();
  [DllImport("libmpv-2.dll")] public static extern int mpv_initialize(IntPtr handle);
  [DllImport("libmpv-2.dll")] public static extern void mpv_terminate_destroy(IntPtr handle);
}
'@
  $env:PATH = "$env:BUNDLE;$env:PATH"
  $plugin = [System.Runtime.InteropServices.NativeLibrary]::Load("$env:BUNDLE/media_kit_video_plugin.dll")
  $player = [MediaCheck]::mpv_create()
  if ($player -eq [IntPtr]::Zero) { throw 'mpv_create failed' }
  try {
    if ([MediaCheck]::mpv_initialize($player) -lt 0) { throw 'mpv_initialize failed' }
  } finally {
    [MediaCheck]::mpv_terminate_destroy($player)
    [System.Runtime.InteropServices.NativeLibrary]::Free($plugin)
  }
}
Set-Content -Path "$env:BUNDLE/portable.txt" -Value 'GitHub portable distribution'
Compress-Archive -Path "$env:BUNDLE/*" -DestinationPath "$env:DIST/$env:BASENAME.zip" -Force
Remove-Item "$env:BUNDLE/portable.txt"
# Only snapshot files owned by this version, never user data in a shared folder.
$manifest = Join-Path $env:BUNDLE 'unum-files.txt'
$files = Get-ChildItem -LiteralPath $env:BUNDLE -File -Recurse |
  Where-Object { $_.FullName -ne $manifest } |
  ForEach-Object { $_.FullName.Substring($env:BUNDLE.Length + 1) }
[IO.File]::WriteAllLines($manifest, [string[]]$files, [Text.UTF8Encoding]::new($false))
$compiler = "${env:ProgramFiles(x86)}/Inno Setup 6/ISCC.exe"
if (!(Test-Path $compiler)) { choco install innosetup --yes --no-progress }
& $compiler /Qp "$PSScriptRoot/windows.iss"
if ($LASTEXITCODE -ne 0) { throw 'Installer compilation failed' }
