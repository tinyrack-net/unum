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

[Files]
Source: "{#GetEnv('BUNDLE')}\*"; DestDir: "{app}"; Flags: ignoreversion recursesubdirs createallsubdirs

[INI]
Filename: "{app}\distribution.ini"; Section: "Unum"; Key: "Installer"; String: "github"

[UninstallDelete]
Type: files; Name: "{app}\distribution.ini"

[Icons]
Name: "{autoprograms}\Unum"; Filename: "{app}\unum.exe"
