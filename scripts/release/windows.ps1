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
$compiler = "${env:ProgramFiles(x86)}/Inno Setup 6/ISCC.exe"
if (!(Test-Path $compiler)) { choco install innosetup --yes --no-progress }
& $compiler /Qp "$PSScriptRoot/windows.iss"
if ($LASTEXITCODE -ne 0) { throw 'Installer compilation failed' }
