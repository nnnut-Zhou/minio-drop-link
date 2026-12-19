#ifndef Payload
  #error Payload directory was not passed
#endif
#ifndef ReleaseVersion
  #error ReleaseVersion was not passed
#endif
#ifndef OutDir
  #error OutDir was not passed
#endif
[Setup]
AppId={{E084215C-7B2B-4681-9D43-EA36D19456F1}
AppName=MinioDropLink
AppVersion={#ReleaseVersion}
AppPublisher=MinioDropLink
AppPublisherURL=https://github.com/nnnut-Zhou/minio-drop-link
DefaultDirName={localappdata}\Programs\MinioDropLink
DefaultGroupName=MinioDropLink
DisableDirPage=yes
DisableProgramGroupPage=yes
UsePreviousAppDir=no
PrivilegesRequired=lowest
ArchitecturesAllowed=x64compatible
ArchitecturesInstallIn64BitMode=x64compatible
OutputDir={#OutDir}
OutputBaseFilename=MinioDropLink-v{#ReleaseVersion}-windows-x64-setup
SetupIconFile={#AppIcon}
UninstallDisplayIcon={app}\MinioDropLink.exe
AppMutex=Local\MinioDropLinkInstallBlock
CloseApplications=no
RestartApplications=no
Compression=lzma2
SolidCompression=yes
WizardStyle=modern

[Files]
Source: "{#Payload}\*"; DestDir: "{app}"; Flags: ignoreversion

[Icons]
Name: "{userprograms}\MinioDropLink"; Filename: "{app}\MinioDropLink.exe"; WorkingDir: "{app}"

[Registry]
Root: HKCU; Subkey: "Software\MinioDropLink"; ValueType: string; ValueName: "InstalledExe"; ValueData: "{app}\MinioDropLink.exe"; Flags: uninsdeletevalue

[Code]
procedure CurUninstallStepChanged(CurUninstallStep: TUninstallStep);
var
  Existing, Expected: String;
begin
  if CurUninstallStep = usUninstall then begin
    Expected := '"' + ExpandConstant('{app}\MinioDropLink.exe') + '" --startup';
    if RegQueryStringValue(HKCU, 'Software\Microsoft\Windows\CurrentVersion\Run', 'MinioDropLink', Existing)
       and (CompareText(Existing, Expected) = 0) then begin
      RegDeleteValue(HKCU, 'Software\Microsoft\Windows\CurrentVersion\Run', 'MinioDropLink');
    end;
  end;
end;
