[Setup]
AppId=net.tinyrack.unum
AppName=Unum
AppVersion={#GetEnv('VERSION')}
AppPublisher=Tinyrack
DefaultDirName={localappdata}\Programs\Unum
PrivilegesRequired=lowest
ArchitecturesAllowed={#GetEnv('WIN_ARCH')}
ArchitecturesInstallIn64BitMode={#GetEnv('WIN_ARCH')}
OutputDir={#GetEnv('DIST')}
OutputBaseFilename={#GetEnv('BASENAME')}-setup
Compression=lzma2
SolidCompression=yes
UninstallDisplayIcon={app}\unum.exe
WizardStyle=modern
UsePreviousTasks=yes
CloseApplications=no
RestartApplications=no

[Tasks]
Name: "automaticupdates"; Description: "Automatically download, install and restart Unum for updates"; Flags: unchecked

[Files]
Source: "{#GetEnv('BUNDLE')}\*"; DestDir: "{app}"; Flags: ignoreversion recursesubdirs createallsubdirs

[INI]
Filename: "{app}\distribution.ini"; Section: "Unum"; Key: "Installer"; String: "github"

; In-app upgrades must not change the original first-run choice. The app's
; saved preference takes precedence over this installer seed.
Filename: "{app}\distribution.ini"; Section: "Unum"; Key: "AutomaticUpdates"; String: "1"; Tasks: automaticupdates; Check: not IsAppUpdate
Filename: "{app}\distribution.ini"; Section: "Unum"; Key: "AutomaticUpdates"; String: "0"; Tasks: not automaticupdates; Check: not IsAppUpdate

[UninstallDelete]
Type: files; Name: "{app}\distribution.ini"

[Icons]
Name: "{autoprograms}\Unum"; Filename: "{app}\unum.exe"

[Run]
Filename: "{app}\unum.exe"; Description: "Launch Unum"; Flags: nowait postinstall skipifsilent; Check: not IsAppUpdate

[Code]
function IsAppUpdate: Boolean;
begin
  Result := ExpandConstant('{param:UNUMUPDATE|0}') = '1';
end;
