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
  ExplorerVerbKey = 'Software\Classes\*\shell\MinioDropLink.Upload';
  ExplorerCommandKey = 'Software\Classes\*\shell\MinioDropLink.Upload\command';
  ExplorerOwnerValue = 'MinioDropLinkOwner';
  ExplorerOwner = '{E084215C-7B2B-4681-9D43-EA36D19456F1}';
  ExplorerCaption = '用 MinioDropLink 上传';
  ExplorerModel = 'Document';
  ShellAssociationChanged = $08000000;
  ShellIdList = 0;

{ Inno Setup 6's setup and uninstaller process is 32-bit even in x64 install mode.
  The optional PIDL arguments to this notification are always null. }
procedure NotifyShell(EventId: LongInt; Flags, Item1, Item2: LongWord);
  external 'SHChangeNotify@shell32.dll stdcall';

function ExplorerExecutable: String;
begin
  Result := '"' + ExpandConstant('{app}\MinioDropLink.exe') + '"';
end;

function ExplorerCommand: String;
begin
  { Explorer substitutes one file for %1. Do not pass through cmd.exe. }
  Result := ExplorerExecutable + ' --explorer-upload -- "%1"';
end;

function RegistryHasString(const Key, Name, Expected: String): Boolean;
var
  Existing: String;
begin
  Result := RegQueryStringValue(HKCU, Key, Name, Existing) and (Existing = Expected);
end;

procedure DeleteExactString(const Key, Name, Expected: String);
begin
  if RegistryHasString(Key, Name, Expected) then
    RegDeleteValue(HKCU, Key, Name);
end;

procedure RemoveRegisteredExplorerValues;
begin
  { Caller has checked ownership. Never delete recursively or remove a foreign value. }
  DeleteExactString(ExplorerCommandKey, '', ExplorerCommand);
  RegDeleteKeyIfEmpty(HKCU, ExplorerCommandKey);
  DeleteExactString(ExplorerVerbKey, 'MUIVerb', ExplorerCaption);
  DeleteExactString(ExplorerVerbKey, 'Icon', ExplorerExecutable + ',0');
  DeleteExactString(ExplorerVerbKey, 'MultiSelectModel', ExplorerModel);
  DeleteExactString(ExplorerVerbKey, ExplorerOwnerValue, ExplorerOwner);
  RegDeleteKeyIfEmpty(HKCU, ExplorerVerbKey);
  NotifyShell(ShellAssociationChanged, ShellIdList, 0, 0);
end;

procedure RegisterExplorerVerb;
var
  Wrote: Boolean;
begin
  { A same-path update needs no rewrite. Never shadow a same-name machine key or
    overwrite any previous per-user verb, including one customized after setup. }
  if RegKeyExists(HKCU, ExplorerVerbKey) or RegKeyExists(HKLM64, ExplorerVerbKey)
     or RegKeyExists(HKLM32, ExplorerVerbKey) then begin
    Log('MinioDropLink: preserving existing Explorer verb registration.');
    exit;
  end;
  Wrote := RegWriteStringValue(HKCU, ExplorerVerbKey, ExplorerOwnerValue, ExplorerOwner);
  if Wrote then Wrote := RegWriteStringValue(HKCU, ExplorerVerbKey, 'MUIVerb', ExplorerCaption);
  if Wrote then Wrote := RegWriteStringValue(HKCU, ExplorerVerbKey, 'Icon', ExplorerExecutable + ',0');
  if Wrote then Wrote := RegWriteStringValue(HKCU, ExplorerVerbKey, 'MultiSelectModel', ExplorerModel);
  if Wrote then Wrote := RegWriteStringValue(HKCU, ExplorerCommandKey, '', ExplorerCommand);
  if not Wrote then begin
    if RegistryHasString(ExplorerVerbKey, ExplorerOwnerValue, ExplorerOwner) then
      RemoveRegisteredExplorerValues;
    Log('MinioDropLink: Explorer integration could not be registered.');
    exit;
  end;
  NotifyShell(ShellAssociationChanged, ShellIdList, 0, 0);
end;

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

procedure CurStepChanged(CurStep: TSetupStep);
begin
  if CurStep = ssPostInstall then RegisterExplorerVerb;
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
    if RegistryHasString(ExplorerVerbKey, ExplorerOwnerValue, ExplorerOwner) and
       RegistryHasString(ExplorerCommandKey, '', ExplorerCommand) then
      RemoveRegisteredExplorerValues;
  end;
end;
