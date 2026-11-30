#ifndef AppVersion
  #error AppVersion is required
#endif
#ifndef PayloadDir
  #error PayloadDir is required
#endif
#ifndef ReleaseDir
  #error ReleaseDir is required
#endif

[Setup]
AppId={{DF800D29-D9E9-4F63-971A-49A79D1E8731}
AppName=AutoEQ
AppVersion={#AppVersion}
AppPublisher=AutoEQ Room Correction
AppPublisherURL=https://github.com/MXSAWA/AutoEQ-RoomCorrection
DefaultDirName={localappdata}\Programs\AutoEQ
DefaultGroupName=AutoEQ
DisableProgramGroupPage=yes
UninstallDisplayIcon={app}\AutoEQ.exe
PrivilegesRequired=lowest
ArchitecturesAllowed=x64compatible
ArchitecturesInstallIn64BitMode=x64compatible
MinVersion=10.0.17763
OutputDir={#ReleaseDir}
OutputBaseFilename=AutoEQ-v{#AppVersion}-Windows-x64-Setup
SetupIconFile=..\app.ico
Compression=lzma2/normal
SolidCompression=yes
WizardStyle=modern

[Files]
Source: "{#PayloadDir}\*"; DestDir: "{app}"; Flags: recursesubdirs createallsubdirs ignoreversion

[Icons]
Name: "{group}\AutoEQ"; Filename: "{app}\AutoEQ.exe"; WorkingDir: "{app}"

[Run]
Filename: "{app}\AutoEQ.exe"; WorkingDir: "{app}"; Flags: nowait postinstall skipifsilent
