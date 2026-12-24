# Run the actual updater with a disposable parent, application and installer.
$ErrorActionPreference = 'Stop'
$ini = Get-Content -Raw "$PSScriptRoot/windows.iss"
if ($ini -notmatch 'automaticupdates.*Flags: unchecked' -or $ini -notmatch 'UsePreviousTasks=yes' -or
    $ini -notmatch 'Check: not IsAppUpdate' -or $ini -notmatch 'CloseApplications=no' -or
    $ini -notmatch 'Launch Unum.*Flags: nowait postinstall skipifsilent; Check: not IsAppUpdate') { throw 'Installer defaults' }
python "$PSScriptRoot/windows_update_fixture.py"
if ($LASTEXITCODE) { throw 'Windows updater integration failed' }
