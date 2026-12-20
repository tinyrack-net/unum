# Windows PowerShell 5.1. Execute the actual helper with fixture files and a
# process-launch double. Never execute a downloaded installer or a real app.
$ErrorActionPreference = 'Stop'
$source = Get-Content -Raw "$PSScriptRoot/../../app/lib/src/device/update_io.dart"
$helper = [scriptblock]::Create((($source -split "const _windows = r'''", 2)[1] -split "'''", 2)[0])
$fixture = Join-Path ([IO.Path]::GetTempPath()) ("unum test " + [guid]::NewGuid())
$ini = Get-Content -Raw "$PSScriptRoot/windows.iss"
if ($ini -notmatch 'automaticupdates.*Flags: unchecked' -or $ini -notmatch 'UsePreviousTasks=yes' -or
    $ini -notmatch 'Check: not IsAppUpdate' -or $ini -notmatch 'CloseApplications=no') { throw 'Installer defaults' }
function Start-Process($FilePath, $ArgumentList, $WorkingDirectory, [switch]$Wait, [switch]$PassThru) {
  if (!$parentProcess.HasExited) { throw 'Ran before parent exit' }
  if ($Wait) {
    if ($FilePath -ne $setupPath -or $ArgumentList -notlike '*/VERYSILENT*' -or
        !$ArgumentList.Contains('/DIR="' + $installPath + '"') -or
        $ArgumentList -notlike '*/NOCLOSEAPPLICATIONS*' -or $ArgumentList -notlike '*/UNUMUPDATE=1*') {
      throw 'Wrong silent arguments'
    }
    $calls.Add('setup')
    return @{ExitCode=0}
  }
  $version = Get-Content -LiteralPath $FilePath
  $calls.Add($version)
  if ($case -eq 'rollback' -and $version -eq 'new') { throw 'Fixture launch failure' }
  $child = [pscustomobject]@{ExitCode=0}
  $child | Add-Member ScriptMethod WaitForExit { return $true }
  return $child
}
foreach ($case in 'setup','portable','rollback','mixed') {
  $calls = [Collections.Generic.List[string]]::new()
  $installPath = (New-Item -ItemType Directory -Path "$fixture/$case/Unum" -Force).FullName
  $env:UNUM_INSTALL = $installPath
  $stagePath = (New-Item -ItemType Directory -Path "$fixture/$case/stage").FullName
  $env:UNUM_STAGE = $stagePath
  Set-Content "$installPath/unum.exe" 'old'
  $env:UNUM_SETUP = $null
  if ($case -eq 'setup') {
    $setupPath = "$fixture/$case/setup.exe"
    Set-Content $setupPath 'fixture'
    $env:UNUM_SETUP = $setupPath
  } else {
    $null = New-Item -ItemType Directory -Path "$stagePath/next"
    Set-Content "$stagePath/next/unum.exe" 'new'
    if ($case -eq 'mixed') { Set-Content "$installPath/notes.txt" 'personal' }
  }
  $parentProcess = Microsoft.PowerShell.Management\Start-Process powershell.exe -WindowStyle Hidden -PassThru -ArgumentList '-NoProfile -Command Start-Sleep -Milliseconds 500'
  $env:UNUM_PARENT = $parentProcess.Id
  try { & $helper } catch {
    if ($case -eq 'mixed' -and $_.Exception.Message -eq 'Not a dedicated bundle') {
      if ((Get-Content "$installPath/notes.txt") -ne 'personal' -or $calls.Count) { throw }
    } elseif ($case -ne 'rollback' -or $_.Exception.Message -ne 'Fixture launch failure') { throw }
  }
  $expected = @{setup='setup,old'; portable='new'; rollback='new,old'; mixed=''}[$case]
  if (($calls -join ',') -ne $expected) { throw "Unexpected launches for $case" }
  if ($case -eq 'portable' -and (Get-Content "$stagePath/original/unum.exe") -ne 'old') { throw 'Backup lost' }
  Write-Host "$case passed"
}
