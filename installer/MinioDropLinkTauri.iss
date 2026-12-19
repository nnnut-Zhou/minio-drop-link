#ifndef Payload
  #error Payload directory was not passed
#endif
#ifndef ReleaseVersion
  #error ReleaseVersion was not passed
#endif
#ifndef OutDir
  #error OutDir was not passed
#endif
#ifndef AppIcon
  #error Setup icon was not passed
#endif

[Setup]
; Preserve the v0.4.0 Inno identity and install mode: this keeps its uninstall log,
; shortcut, existing Run command and installed executable path on an overlay update.
AppId={{E084215C-7B2B-4681-9D43-EA36D19456F1}
AppName=MinioDropLink
AppVersion={#ReleaseVersion}
AppPublisher=MinioDropLink
AppPublisherURL=https://github.com/nnnut-Zhou/minio-drop-link
AppUpdatesURL=https://github.com/nnnut-Zhou/minio-drop-link/releases
DefaultDirName={localappdata}\Programs\MinioDropLink
DefaultGroupName=MinioDropLink
DisableDirPage=yes
DisableProgramGroupPage=yes
UsePreviousAppDir=yes
PrivilegesRequired=lowest
ArchitecturesAllowed=x64compatible
ArchitecturesInstallIn64BitMode=x64compatible
OutputDir={#OutDir}
#ifdef CiVerifyRuntimeGate
OutputBaseFilename=MinioDropLink-WebView2Gate-QA-DO-NOT-DISTRIBUTE
#else
OutputBaseFilename=MinioDropLink-v{#ReleaseVersion}-windows-x64-setup
#endif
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
const
  RuntimeKey = 'Software\Microsoft\EdgeUpdate\Clients\{F3017226-FE2A-4295-8BDF-00C3A9A7E4C5}';
  RunKey = 'Software\Microsoft\Windows\CurrentVersion\Run';

function LooksLikeRuntimeVersion(Value: String): Boolean;
var
  I, Dots, Digits: Integer;
  NonZero: Boolean;
begin
  Result := False;
  Dots := 0;
  Digits := 0;
  NonZero := False;
  for I := 1 to Length(Value) do begin
    if Value[I] = '.' then begin
      if Digits = 0 then exit;
      Dots := Dots + 1;
      Digits := 0;
    end else begin
      if (Value[I] < '0') or (Value[I] > '9') then exit;
      if Value[I] <> '0' then NonZero := True;
      Digits := Digits + 1;
    end;
  end;
  Result := (Dots = 3) and (Digits > 0) and NonZero;
end;

function HasWebView2Runtime: Boolean;
var
  Version: String;
begin
#ifdef CiVerifyRuntimeGate
  { Only the separate negative-probe installer uses this build definition. }
  Result := False;
#else
  Result :=
    (RegQueryStringValue(HKLM32, RuntimeKey, 'pv', Version) and LooksLikeRuntimeVersion(Version)) or
    (RegQueryStringValue(HKCU, RuntimeKey, 'pv', Version) and LooksLikeRuntimeVersion(Version));
#endif
end;

function PrepareToInstall(var NeedsRestart: Boolean): String;
var
  Existing: String;
begin
  Result := '';
  { This check executes before Setup writes any application files or its HKCU marker. }
  if not HasWebView2Runtime then begin
    Log('MinioDropLink: WebView2 preflight stopped Setup before application changes.');
    Result := 'Microsoft Edge WebView2 Runtime is required. The existing app and settings were not changed.' + #13#10
      + 'Install the official Evergreen Standalone Installer (x64), then run this setup again:' + #13#10
      + 'https://developer.microsoft.com/microsoft-edge/webview2/#download-section';
    exit;
  end;
  if RegQueryStringValue(HKCU, 'Software\MinioDropLink', 'InstalledExe', Existing)
     and (Existing <> '')
     and (CompareText(Existing, ExpandConstant('{app}\MinioDropLink.exe')) <> 0) then begin
    Log('MinioDropLink: refusing to write a second installed executable path.');
    Result := 'Setup cannot safely overwrite the existing installation at a different path. The existing app and settings were not changed.';
  end;
end;

procedure CurUninstallStepChanged(CurUninstallStep: TUninstallStep);
var
  Existing, Expected: String;
begin
  if CurUninstallStep = usUninstall then begin
    Expected := '"' + ExpandConstant('{app}\MinioDropLink.exe') + '" --startup';
    if RegQueryStringValue(HKCU, RunKey, 'MinioDropLink', Existing)
       and (CompareText(Existing, Expected) = 0) then
      RegDeleteValue(HKCU, RunKey, 'MinioDropLink');
  end;
end;
