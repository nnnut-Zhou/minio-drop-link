[CmdletBinding()]
param(
    [Parameter(Mandatory=$true)][string]$Installer,
    [Parameter(Mandatory=$true)][string]$PortableZip,
    [Parameter(Mandatory=$true)][string]$GateProbeInstaller,
    [string]$LegacyInstaller
)
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
if ($env:OS -ne 'Windows_NT' -or $env:GITHUB_ACTIONS -ne 'true' -or
    $env:RUNNER_ENVIRONMENT -ne 'github-hosted' -or !$env:RUNNER_TEMP) {
    throw 'This installs and removes software, and must only run in a clean disposable GitHub Actions Windows account.'
}
Add-Type -AssemblyName System.Security
$appName = 'MinioDropLink'
$directory = Join-Path $env:LOCALAPPDATA 'Programs\MinioDropLink'
$app = Join-Path $directory 'MinioDropLink.exe'
$settingsDir = Join-Path $env:LOCALAPPDATA 'MinioDropLink'
$state = Join-Path $settingsDir 'templates.dat'
$runKey = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Run'
$markerKey = 'HKCU:\Software\MinioDropLink'
$explorerSubkey = 'Software\Classes\*\shell\MinioDropLink.Upload'
$explorerPath = 'HKCU:\' + $explorerSubkey
$explorerCommandSubkey = $explorerSubkey + '\command'
$expectedExplorerOwner = '{E084215C-7B2B-4681-9D43-EA36D19456F1}'
$expectedExplorerName = ([char]0x7528).ToString() + ' MinioDropLink ' + [char]0x4E0A + [char]0x4F20
$expectedExplorerCommand = '"' + $app + '" --explorer-upload -- "%1"'
$expectedExplorerIcon = '"' + $app + '",0'
$uninstallSubkey = 'Software\Microsoft\Windows\CurrentVersion\Uninstall'
$expectedKeyId = '{E084215C-7B2B-4681-9D43-EA36D19456F1}_is1'
$startMenu = [Environment]::GetFolderPath('Programs')
$desktopRoot = [Environment]::GetFolderPath('DesktopDirectory')
if (!$desktopRoot -or ![IO.Path]::IsPathRooted($desktopRoot)) { throw 'This fixture requires a user desktop directory.' }
$desktopShortcut = Join-Path $desktopRoot 'MinioDropLink.lnk'
$correctCommand = '"' + $app + '" --startup'
$legacyHash = 'd6ff4efcc633b14ac14175d13756b728916dbff838b2d0bcf00266b01d0829bb'
$temp = Join-Path $env:RUNNER_TEMP ('mdl-real-upgrade-' + [Guid]::NewGuid().ToString('N'))
$installFlags = @('/VERYSILENT','/SUPPRESSMSGBOXES','/SP-','/NORESTART')
$uninstallFlags = @('/VERYSILENT','/SUPPRESSMSGBOXES','/NORESTART')
$installer = (Resolve-Path -LiteralPath $Installer).Path
$portable = (Resolve-Path -LiteralPath $PortableZip).Path
$probe = (Resolve-Path -LiteralPath $GateProbeInstaller).Path
if ([IO.Path]::GetFileName($probe) -ne 'MinioDropLink-WebView2Gate-QA-DO-NOT-DISTRIBUTE.exe') {
    throw 'Pass the separately compiled CI-only negative-test installer.'
}

function Read-RegistryValue([string]$Key,[string]$Value) {
    $item = Get-ItemProperty -LiteralPath $Key -Name $Value -ErrorAction SilentlyContinue
    if ($null -ne $item) {
        $p = $item.PSObject.Properties[$Value]
        if ($null -ne $p) { return $p.Value }
    }
    return $null
}
function Read-ExplorerValue([string]$Subkey,[string]$Name) {
    $key = [Microsoft.Win32.Registry]::CurrentUser.OpenSubKey($Subkey)
    if ($null -eq $key) { return $null }
    try {
        return $key.GetValue($Name,$null,[Microsoft.Win32.RegistryValueOptions]::DoNotExpandEnvironmentNames)
    } finally { $key.Dispose() }
}
function Assert-ExplorerRegistration {
    if ((Read-ExplorerValue $explorerSubkey 'MinioDropLinkOwner') -cne $expectedExplorerOwner -or
        (Read-ExplorerValue $explorerSubkey 'MUIVerb') -cne $expectedExplorerName -or
        (Read-ExplorerValue $explorerSubkey 'Icon') -cne $expectedExplorerIcon -or
        (Read-ExplorerValue $explorerSubkey 'MultiSelectModel') -cne 'Document' -or
        (Read-ExplorerValue $explorerCommandSubkey '') -cne $expectedExplorerCommand) {
        throw 'Per-user Explorer registration did not contain the exact owner, Chinese label, icon, selection model and quoted command.'
    }
}
function Assert-NoExplorerRegistration {
    if (Test-Path -LiteralPath $explorerPath) { throw 'Unexpected current-user MinioDropLink Explorer registration.' }
}
function Run-Setup([string]$Executable,[string[]]$Flags,[int]$Timeout = 90) {
    $proc = Start-Process -FilePath $Executable -ArgumentList $Flags -PassThru
    try {
        if (!$proc.WaitForExit($Timeout * 1000)) {
            Stop-Process -Id $proc.Id -Force -ErrorAction SilentlyContinue
            throw "$([IO.Path]::GetFileName($Executable)) did not finish in $Timeout seconds."
        }
        return $proc.ExitCode
    } finally { $proc.Dispose() }
}
function Assert-OK([string]$Executable,[string[]]$Flags,[int]$Timeout=90) {
    $code = Run-Setup $Executable $Flags $Timeout
    if ($code -ne 0) { throw "$([IO.Path]::GetFileName($Executable)) returned $code." }
}
Add-Type -TypeDefinition @'
using System;
using System.Text;
using System.Runtime.InteropServices;
public static class MdlUpgradeVisibleWindow {
    private delegate bool EnumCallback(IntPtr window, IntPtr state);
    [DllImport("user32.dll")] private static extern bool EnumWindows(EnumCallback callback, IntPtr state);
    [DllImport("user32.dll")] private static extern bool IsWindowVisible(IntPtr window);
    [DllImport("user32.dll")] private static extern uint GetWindowThreadProcessId(IntPtr window,out uint pid);
    [DllImport("user32.dll", CharSet=CharSet.Unicode)] private static extern int GetWindowText(IntPtr window,StringBuilder text,int max);
    [StructLayout(LayoutKind.Sequential)] private struct Rect { internal int L,T,R,B; }
    [DllImport("user32.dll")] private static extern bool GetWindowRect(IntPtr window,out Rect rect);
    public static int Count(int targetPid) {
        int count=0;
        EnumWindows(delegate(IntPtr h,IntPtr unused) {
            uint pid; Rect bounds;
            GetWindowThreadProcessId(h,out pid);
            if(pid!=(uint)targetPid||!IsWindowVisible(h)||!GetWindowRect(h,out bounds)
               ||bounds.R-bounds.L<50||bounds.B-bounds.T<40)return true;
            var title=new StringBuilder(160);
            GetWindowText(h,title,title.Capacity);
            if(String.Equals(title.ToString(),"MinioDropLink",StringComparison.Ordinal))count++;
            return true;
        },IntPtr.Zero);
        return count;
    }
}

public static class MdlUnicodeShortcut {
    private static readonly Guid ShellLinkClass = new Guid("00021401-0000-0000-C000-000000000046");
    [ComImport, InterfaceType(ComInterfaceType.InterfaceIsIUnknown),
     Guid("000214F9-0000-0000-C000-000000000046")]
    private interface IShellLinkW {
        [PreserveSig] int GetPath([Out, MarshalAs(UnmanagedType.LPWStr)] StringBuilder file,
            int max, IntPtr findData, uint flags);
        // Keep the SDK vtable order. These intermediate members are not called.
        [PreserveSig] int GetIDList(out IntPtr pidl);
        [PreserveSig] int SetIDList(IntPtr pidl);
        [PreserveSig] int GetDescription([Out, MarshalAs(UnmanagedType.LPWStr)] StringBuilder description, int max);
        [PreserveSig] int SetDescription([MarshalAs(UnmanagedType.LPWStr)] string description);
        [PreserveSig] int GetWorkingDirectory([Out, MarshalAs(UnmanagedType.LPWStr)] StringBuilder directory, int max);
        [PreserveSig] int SetWorkingDirectory([MarshalAs(UnmanagedType.LPWStr)] string directory);
        [PreserveSig] int GetArguments([Out, MarshalAs(UnmanagedType.LPWStr)] StringBuilder arguments, int max);
    }
    public sealed class Fields {
        public int TargetResult, WorkResult, ArgsResult;
        public string Target, Work, Args;
    }
    public static Fields Read(string filename) {
        object com = Activator.CreateInstance(Type.GetTypeFromCLSID(ShellLinkClass, true));
        try {
            // Read without Resolve, invoking the target, updating, or saving the link.
            ((System.Runtime.InteropServices.ComTypes.IPersistFile)com).Load(filename, 0);
            var link = (IShellLinkW)com;
            var target = new StringBuilder(32768);
            var work = new StringBuilder(32768);
            var args = new StringBuilder(32768);
            var answer = new Fields();
            answer.TargetResult = link.GetPath(target, target.Capacity, IntPtr.Zero, 0);
            answer.WorkResult = link.GetWorkingDirectory(work, work.Capacity);
            answer.ArgsResult = link.GetArguments(args, args.Capacity);
            answer.Target = target.ToString();
            answer.Work = work.ToString();
            answer.Args = args.ToString();
            return answer;
        } finally { Marshal.FinalReleaseComObject(com); }
    }
}
'@
function Wait-ActualWebView($Process) {
    $diag = Join-Path $env:RUNNER_TEMP 'mdl-tray-restore-qa.log'
    $win = 0
    $children = 0
    try {
        for($i=0;$i -lt 40;$i++) {
            if ($Process.HasExited) { throw "The restored app exited ($($Process.ExitCode)) before opening WebView2." }
            $win = [MdlUpgradeVisibleWindow]::Count($Process.Id)
            $children = @(Get-CimInstance Win32_Process -Filter "ParentProcessId=$($Process.Id) AND Name='msedgewebview2.exe'").Count
            if ($win -eq 1 -and $children -gt 0) { return }
            Start-Sleep -Milliseconds 350
        }
        throw "The tray resume path did not open one actual application window with a WebView2 child (windows=$win; children=$children)."
    } finally {
        if (Test-Path -LiteralPath $diag) {
            'Tray restore probe: ' + ((Get-Content -LiteralPath $diag) -join ', ')
            Remove-Item -LiteralPath $diag -Force
        }
    }
}
function Hash([string]$File) {
    (Get-FileHash -LiteralPath $File -Algorithm SHA256).Hash.ToLowerInvariant()
}
function Verify-Sidecar([string]$File) {
    $sum = (Get-Content -LiteralPath ($File+'.sha256') -Raw).Trim()
    if ($sum -ne "$(Hash $File)  $([IO.Path]::GetFileName($File))") {
        throw "Checksum mismatch for $([IO.Path]::GetFileName($File))."
    }
}
function Start-MenuLinks {
    Get-ChildItem -LiteralPath $startMenu -File -Filter 'MinioDropLink.lnk' -Recurse
}
function Canonical-LinkPath([string]$Value, [switch]$Folder) {
    if ([string]::IsNullOrEmpty($Value)) { return $null }
    # Accept only a full drive path, never resolve relative fields against the
    # test's current working directory. Preserve all Unicode characters.
    $expanded = [Environment]::ExpandEnvironmentVariables($Value)
    if ($expanded -notmatch '^[a-zA-Z]:\\') { return $null }
    try {
        $full = [IO.Path]::GetFullPath($expanded)
        if ($Folder) { return $full.TrimEnd('\') }
        return $full
    } catch { return $null }
}
function Assert-UnicodeShortcut([string]$Link,[string]$Kind) {
    $fields = [MdlUnicodeShortcut]::Read($Link)
    $target = Canonical-LinkPath $fields.Target
    $work = Canonical-LinkPath $fields.Work -Folder
    $targetMatch = $fields.TargetResult -eq 0 -and $target -and
        [string]::Equals($target,(Canonical-LinkPath $app),[StringComparison]::OrdinalIgnoreCase)
    $workMatch = $fields.WorkResult -eq 0 -and $work -and
        [string]::Equals($work,(Canonical-LinkPath $directory -Folder),[StringComparison]::OrdinalIgnoreCase)
    $emptyArgs = $fields.ArgsResult -ge 0 -and [string]::IsNullOrEmpty($fields.Args)
    # Diagnostics contain only booleans, HRESULTs, and code-unit lengths, no paths.
    Write-Host (('{0} shortcut, direct IShellLinkW: targetMatch={1} workdirMatch={2} emptyArgs={3} ' +
        'hr={4:X8}/{5:X8}/{6:X8} lengths={7}/{8}') -f $Kind,$targetMatch,$workMatch,$emptyArgs,
        $fields.TargetResult,$fields.WorkResult,$fields.ArgsResult,$fields.Target.Length,$fields.Work.Length)
    if (!$targetMatch -or !$workMatch -or !$emptyArgs) {
        throw "$Kind .lnk did not contain the expected exact executable, working directory and no arguments."
    }
}
function Assert-StartToastIdentity {
    # Read only this package's known per-user Start link; do not query the
    # user's other shortcuts, enable notification settings, or send a toast here.
    $link='MinioDropLink.lnk'
    $shell=$null; $folder=$null; $entry=$null
    try {
        $shell=New-Object -ComObject Shell.Application
        $folder=$shell.Namespace($startMenu)
        $entry=$folder.ParseName($link)
        $actual=[string]$entry.ExtendedProperty('System.AppUserModel.ID')
        if ($actual -cne 'com.nnnut-zhou.minio-drop-link') {
            throw 'The installed Start link does not identify the native notification sender.'
        }
        Write-Host 'PASS: packaged Start link exposes the exact Windows notification sender identity.'
        if (!$env:MDL_DIRECT_IDENTITY_PROBE) { throw 'The independent direct-read identity test is required.' }
        $stat=@(& $env:MDL_DIRECT_IDENTITY_PROBE | ForEach-Object { $_ })
        $stat | Write-Host
        if ($LASTEXITCODE -ne 0 -or 'install_registration=consistent' -cnotin $stat -or
            'aumid_user_class=present' -cnotin $stat -or 'shortcut_aumid=match' -cnotin $stat) {
            throw 'Direct Shell Link property store or per-user notification identity failed after a real overlay.'
        }
        Write-Host 'PASS: independent direct .lnk IPropertyStore and per-user application identity matched after overlay.'
    } finally {
        foreach ($obj in @($entry,$folder,$shell)) {
            if ($null -ne $obj -and [Runtime.InteropServices.Marshal]::IsComObject($obj)) {
                $null=[Runtime.InteropServices.Marshal]::ReleaseComObject($obj)
            }
        }
    }
}
function Assert-NoDesktopShortcut {
    if ((Test-Path -LiteralPath $desktopShortcut) -or
        (Read-RegistryValue $markerKey 'DesktopShortcutFile') -or
        (Read-RegistryValue $markerKey 'DesktopShortcutSha256')) {
        throw 'A desktop shortcut or its ownership record exists without opt-in.'
    }
}
function Assert-OwnDesktopShortcut {
    if (!(Test-Path -LiteralPath $desktopShortcut -PathType Leaf) -or
        (Read-RegistryValue $markerKey 'DesktopShortcutFile') -ine $desktopShortcut -or
        (Read-RegistryValue $markerKey 'DesktopShortcutSha256') -ine (Hash $desktopShortcut)) {
        throw 'The selected desktop shortcut is missing or was not marked as owned.'
    }
    Assert-UnicodeShortcut $desktopShortcut 'Desktop'
}
function Seed-UnownedDesktopShortcut {
    if ((Test-Path -LiteralPath $desktopShortcut) -or !(Test-Path -LiteralPath $desktopRoot -PathType Container)) {
        throw 'The test requires a clean synthetic user desktop.'
    }
    $shell = New-Object -ComObject WScript.Shell
    try {
        $shortcut = $shell.CreateShortcut($desktopShortcut)
        try {
            $shortcut.TargetPath = Join-Path $env:SystemRoot 'System32\notepad.exe'
            $shortcut.WorkingDirectory = $desktopRoot
            $shortcut.Description = 'Disposable unrelated shortcut that setup must preserve'
            $shortcut.Save()
        } finally { $null = [Runtime.InteropServices.Marshal]::ReleaseComObject($shortcut) }
    } finally { $null = [Runtime.InteropServices.Marshal]::ReleaseComObject($shell) }
    return Hash $desktopShortcut
}
function Uninstall-Entries {
    # HKCU\Software is shared between WOW64 logical views. Read its physical key
    # once; check an explicitly written HKCU WOW6432Node as a distinct location.
    # HKLM\Software is redirected, so its two views are distinct and both count.
    $locations = @(
        [pscustomobject]@{ Hive='CurrentUser'; View='Registry64'; Label='HKCU shared'; Subkey=$uninstallSubkey }
        [pscustomobject]@{ Hive='CurrentUser'; View='Registry64'; Label='HKCU explicit WOW6432Node'; Subkey='Software\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall' }
        [pscustomobject]@{ Hive='LocalMachine'; View='Registry64'; Label='HKLM Registry64'; Subkey=$uninstallSubkey }
        [pscustomobject]@{ Hive='LocalMachine'; View='Registry32'; Label='HKLM Registry32'; Subkey=$uninstallSubkey }
    )
    foreach ($scope in $locations) {
        $base = [Microsoft.Win32.RegistryKey]::OpenBaseKey([Microsoft.Win32.RegistryHive]$scope.Hive,[Microsoft.Win32.RegistryView]$scope.View)
        try {
            $root = $base.OpenSubKey($scope.Subkey)
            if ($null -eq $root) { continue }
            try {
                foreach ($id in $root.GetSubKeyNames()) {
                    $entry = $root.OpenSubKey($id)
                    if ($null -eq $entry) { continue }
                    try {
                        $display = [string]$entry.GetValue('DisplayName')
                        $installLocation = [string]$entry.GetValue('InstallLocation')
                        # Inno defaults to AppVerName (e.g. "MinioDropLink 0.4.0"),
                        # not AppName. Count any other registration of this product;
                        # an extra NSIS/MSI or wrong-view entry must remain visible.
                        if ($id -ine $expectedKeyId -and
                            $display -notmatch '^Minio[ -]?Drop[ -]?Link(?:$|[\s(])' -and
                            $installLocation.TrimEnd('\') -ine $directory) { continue }
                        [pscustomobject]@{
                            Id=$id; Location=$scope.Label; Version=[string]$entry.GetValue('DisplayVersion')
                            Command=[string]$entry.GetValue('UninstallString')
                        }
                    } finally { $entry.Dispose() }
                }
            } finally { $root.Dispose() }
        } finally { $base.Dispose() }
    }
}
function Registry-Diagnostic([string]$Phase,[object[]]$Entries) {
    # Say exactly which candidate key/view was found without logging user paths
    # or any registry values other than the candidate's numeric product version.
    $parts = foreach ($entry in $Entries) {
        $id = ($entry.Id -replace '[^a-zA-Z0-9{}_.-]','?')
        if ($id.Length -gt 80) { $id = $id.Substring(0,80) }
        $version = if ($entry.Version -match '^[0-9.]{1,20}$') { $entry.Version } else { '<not-numeric>' }
        "$($entry.Location):$id@$version"
    }
    Write-Host ("Uninstall registry [" + $Phase + "]: count=" + $Entries.Count + "; " + ($parts -join '; '))
}
function Assert-Identity([string]$RunCommand,[string]$Phase) {
    $entries = @(Uninstall-Entries)
    Registry-Diagnostic $Phase $entries
    if ((Read-RegistryValue $markerKey 'InstalledExe') -ne $app) {
        throw 'Installation marker does not point to the exact expected executable path.'
    }
    if ([string](Read-RegistryValue $runKey $appName) -cne $RunCommand) {
        throw 'Setup did not preserve the original Run preference and exactly quoted command.'
    }
    if ($entries.Count -ne 1 -or $entries[0].Id -ne $expectedKeyId -or $entries[0].Location -ne 'HKCU shared') {
        throw "Expected exactly the original current-user Inno uninstall entry at phase: $Phase."
    }
    $links = @(Start-MenuLinks)
    if ($links.Count -ne 1) { throw 'Expected exactly one current-user Start menu entry.' }
    Assert-UnicodeShortcut $links[0].FullName 'Start menu'
}
function Current-TestUninstaller {
    $entries = @(Uninstall-Entries)
    if ($entries.Count -ne 1 -or $entries[0].Id -ne $expectedKeyId -or $entries[0].Location -ne 'HKCU shared') {
        throw 'Refusing to run an uninstaller from anything other than the exact verified app identity.'
    }
    if (!($entries[0].Command -match '^"([^"]+)"\s*$')) { throw 'Unexpected installed UninstallString syntax.' }
    $exe = [IO.Path]::GetFullPath($Matches[1])
    $homeDirectory = [IO.Path]::GetFullPath($directory)
    if (!([IO.Path]::GetDirectoryName($exe)).Equals($homeDirectory,[StringComparison]::OrdinalIgnoreCase) -or
        ([IO.Path]::GetFileName($exe)) -notmatch '^unins[0-9]+\.exe$' -or
        !(Test-Path -LiteralPath $exe -PathType Leaf)) {
        throw 'The current registry entry does not have an Inno executable directly inside the test installation.'
    }
    Write-Host ("Uninstall from verified registry identity via " + [IO.Path]::GetFileName($exe))
    return $exe
}
function Stop-TestApp($Proc) {
    if ($null -eq $Proc) { return }
    try {
        if (!$Proc.HasExited) {
            Stop-Process -Id $Proc.Id -Force -ErrorAction SilentlyContinue
            if (!$Proc.WaitForExit(8000)) { throw 'Test application did not stop.' }
        }
    } finally { $Proc.Dispose() }
}
function Wait-MainWindow($Proc) {
    for ($i=0; $i -lt 65; $i++) {
        $Proc.Refresh()
        if ($Proc.HasExited) { throw "Real test app exited before its main window ($($Proc.ExitCode))." }
        if ($Proc.MainWindowHandle -ne 0) { return }
        Start-Sleep -Milliseconds 200
    }
    throw 'Real test app did not display its main window.'
}

# Generated, non-secret data in the original v0.4.0 DPAPI envelope. Construct
# non-ASCII text through code points so Windows PowerShell's source decoding is safe.
$firstName = ([char]0x5347).ToString() + [char]0x7EA7 + [char]0x6D4B + [char]0x8BD5 + [char]0x4E00
$secondName = ([char]0x79FB).ToString() + [char]0x884C + [char]0x6D4B + [char]0x8BD5 + [char]0x4E8C
function Write-FakeSettings {
    if (Test-Path -LiteralPath $state) { throw 'Do not overwrite an existing template file in this test.' }
    $null = New-Item -ItemType Directory -Force -Path $settingsDir
    $fixture = @{
        Version = 1; SelectedTemplate = $secondName; CloseBehavior = 2; Theme = 2
        Templates = @(
            @{ Name = $firstName; Profile = @{Upload='https://minio-probe.example.invalid:9000';Download='https://files-probe.example.invalid';Bucket='first-probe';Access='probe-access-1';Secret='probe-secret-1';Prefix='probe-one'} }
            @{ Name = $secondName; Profile = @{Upload='https://minio-probe.example.invalid:9000';Download='https://files-probe.example.invalid';Bucket='second-probe';Access='probe-access-2';Secret='probe-secret-2';Prefix='probe-two'} }
        )
    }
    $clear = [Text.Encoding]::UTF8.GetBytes(($fixture | ConvertTo-Json -Depth 6 -Compress))
    try {
        [byte[]]$blob = [Security.Cryptography.ProtectedData]::Protect($clear,$null,[Security.Cryptography.DataProtectionScope]::CurrentUser)
        [IO.File]::WriteAllBytes($state,$blob)
    } finally { [Array]::Clear($clear,0,$clear.Length) }
    Hash $state
}

Verify-Sidecar $installer
Verify-Sidecar $portable
Assert-NoExplorerRegistration
Assert-NoDesktopShortcut
if ((Test-Path -LiteralPath $directory) -or (Test-Path -LiteralPath $settingsDir) -or (Test-Path -LiteralPath $markerKey) -or
    (Read-RegistryValue $runKey $appName) -or @(Uninstall-Entries).Count -or @(Start-MenuLinks).Count) {
    throw 'Unsafe to run: this test requires a completely clean disposable Windows user.'
}
$null = New-Item -ItemType Directory -Path $temp
$process = $null
$savedQa = $env:MINIODROPLINK_UPGRADE_QA
try {
    if (!$LegacyInstaller) {
        $LegacyInstaller = Join-Path $temp 'MinioDropLink-v0.4.0-windows-x64-setup.exe'
        Invoke-WebRequest -UseBasicParsing -Uri 'https://github.com/nnnut-Zhou/minio-drop-link/releases/download/v0.4.0/MinioDropLink-v0.4.0-windows-x64-setup.exe' -OutFile $LegacyInstaller
    }
    $legacy = (Resolve-Path -LiteralPath $LegacyInstaller).Path
    if ((Hash $legacy) -ne $legacyHash) { throw 'Historic v0.4.0 setup does not match its published pinned SHA-256.' }
    $expand = Join-Path $temp 'portable'
    Expand-Archive -LiteralPath $portable -DestinationPath $expand
    $expectedExe = Hash (Join-Path $expand 'MinioDropLink.exe')
    $expectedMc = Hash (Join-Path $expand 'mc.exe')

    foreach ($startupEnabled in @($true,$false)) {
        Assert-OK $legacy $installFlags
        $oldHash = Hash $app
        $oldVersion = [Diagnostics.FileVersionInfo]::GetVersionInfo($app)
        if ($oldHash -eq $expectedExe -or $oldVersion.FileMajorPart -ne 0 -or
            $oldVersion.FileMinorPart -ne 4 -or $oldVersion.FileBuildPart -ne 0) {
            throw 'The pre-upgrade binary was not the historical v0.4.0 installed application.'
        }
        $profileHash = Write-FakeSettings
        $runCommand = ''
        if ($startupEnabled) {
            $runCommand = $correctCommand
            if (!(Test-Path -LiteralPath $runKey)) { $null = New-Item -Path $runKey }
            $null = New-ItemProperty -LiteralPath $runKey -PropertyType String -Name $appName -Value $runCommand -Force
        }
        Assert-Identity $runCommand "historic baseline; startup=$startupEnabled"
        Assert-NoExplorerRegistration
        if ($startupEnabled) {
            $process = Start-Process -FilePath $app -WorkingDirectory $directory -PassThru
            Wait-MainWindow $process
            if ((Run-Setup $installer $installFlags 35) -eq 0) { throw 'Setup incorrectly installed over a running v0.4.0 instance.' }
            $process.Refresh()
            if ($process.HasExited -or (Hash $app) -ne $oldHash -or (Hash $state) -ne $profileHash) {
                throw 'Refused upgrade stopped or changed the running v0.4.0 application.'
            }
            Assert-Identity $runCommand 'after running-instance refusal'
            Stop-TestApp $process
            $process = $null
            $newTarget = Join-Path $temp 'forbidden move destination'
            $moveLog = Join-Path $temp 'refused-path-change.log'
            $moveFlags = $installFlags + ('/DIR="' + $newTarget + '"') + ('/LOG="' + $moveLog + '"')
            if ((Run-Setup $installer $moveFlags 35) -ne 7 -or
                !(Test-Path -LiteralPath $moveLog -PathType Leaf) -or
                !(Select-String -LiteralPath $moveLog -SimpleMatch 'refusing to write a second installed executable path' -Quiet) -or
                (Test-Path -LiteralPath (Join-Path $newTarget 'MinioDropLink.exe')) -or
                (Hash $app) -ne $oldHash -or (Hash $state) -ne $profileHash) {
                throw 'Upgrade to a second install path was not safely refused.'
            }
            Assert-Identity $runCommand 'after attempted move refusal'

            $log = Join-Path $temp 'webview2-probe.log'
            $probeCode = Run-Setup $probe ($installFlags + ('/LOG="' + $log + '"')) 35
            if ($probeCode -ne 7 -or !(Test-Path -LiteralPath $log) -or
                !(Select-String -LiteralPath $log -SimpleMatch 'WebView2 preflight stopped Setup before application changes.' -Quiet) -or
                (Hash $app) -ne $oldHash -or (Hash $state) -ne $profileHash) {
                throw 'Forced missing-runtime preflight did not leave the old binary and encrypted templates intact.'
            }
            Assert-Identity $runCommand 'after missing-runtime refusal'
            Assert-NoExplorerRegistration
            # Actually boot the intact historic application after the refused upgrade.
            $process = Start-Process -FilePath $app -WorkingDirectory $directory -PassThru
            Wait-MainWindow $process
            Stop-TestApp $process
            $process = $null
            'PASS: running-app check refuses upgrade; simulated missing WebView2 refuses before writes; historic v0.4.0 still runs.'
        }

        # This is an overlay install, not an uninstall/reinstall.
        Assert-OK $installer $installFlags
        Assert-Identity $runCommand "after overlay; startup=$startupEnabled"
        Assert-StartToastIdentity
        Assert-ExplorerRegistration
        Assert-NoDesktopShortcut
        if ((Hash $app) -ne $expectedExe -or (Hash (Join-Path $directory 'mc.exe')) -ne $expectedMc -or
            (Hash $state) -ne $profileHash) { throw 'Overlay produced an unexpected executable, mc, or changed the DPAPI file.' }
        $env:MINIODROPLINK_UPGRADE_QA = '1'
        try { Assert-OK $app @('--upgrade-self-test') 15 } finally { $env:MINIODROPLINK_UPGRADE_QA = $savedQa }
        if ((Hash $state) -ne $profileHash) { throw 'Loading historic templates rewrote the DPAPI file.' }
        'PASS: overlaid executable and pinned mc match the new package; two old DPAPI templates decrypted without changing their file.'
        if ($startupEnabled) {
            $env:MINIODROPLINK_UPGRADE_QA = '1'
            try {
                $startupCode = Run-Setup $app @('--startup-self-test') 12
                if ($startupCode -ne 0) { throw "Startup preflight failed ($startupCode; 72=install path/marker, 73=Run value, 74=WebView2 runtime)." }
            } finally { $env:MINIODROPLINK_UPGRADE_QA = $savedQa }
            $process = Start-Process -FilePath $app -ArgumentList '--startup' -WorkingDirectory $directory -PassThru
            Start-Sleep -Seconds 3
            $process.Refresh()
            if ($process.HasExited) { throw "Simulated login exited rather than starting the tray host ($($process.ExitCode))." }
            $visibleWindows = [MdlUpgradeVisibleWindow]::Count($process.Id)
            "Quiet login diagnostic: visible application windows=$visibleWindows; helper HWND reported by .NET=$($process.MainWindowHandle -ne 0)."
            if ($visibleWindows -ne 0) { throw 'Simulated login opened a visible MinioDropLink application window.' }
            $webview = @(Get-CimInstance Win32_Process -Filter "ParentProcessId=$($process.Id) AND Name='msedgewebview2.exe'")
            if ($webview.Count) { throw 'Quiet login must not create a WebView2 process before opening the tray.' }
            Assert-OK $app @('--startup') 8
            "PASS: simulated login is tray-only (private Bytes=$($process.PrivateMemorySize64)), creates no WebView2 child, and rejects a duplicate instance."
            Stop-TestApp $process
            $process = $null
            $env:MINIODROPLINK_UPGRADE_QA = '1'
            try {
                $process = Start-Process -FilePath $app -ArgumentList '--startup-restore-self-test' -WorkingDirectory $directory -PassThru
                Wait-ActualWebView $process
                "PASS: the same tray restore path opened one actual WebView2 window; the QA event substitutes only for the Explorer click."
            } finally { $env:MINIODROPLINK_UPGRADE_QA = $savedQa }
        } else {
            $process = Start-Process -FilePath $app -WorkingDirectory $directory -PassThru
            Wait-MainWindow $process
        }
        Stop-TestApp $process
        $process = $null
        Assert-Identity $runCommand "before uninstall; startup=$startupEnabled"
        Assert-OK (Current-TestUninstaller) $uninstallFlags
        Assert-NoExplorerRegistration
        Assert-NoDesktopShortcut
        $remainingEntries = @(Uninstall-Entries)
        Registry-Diagnostic "after uninstall; startup=$startupEnabled" $remainingEntries
        if ((Test-Path -LiteralPath $app) -or (Read-RegistryValue $markerKey 'InstalledExe') -or
            (Read-RegistryValue $runKey $appName) -or $remainingEntries.Count -or @(Start-MenuLinks).Count -or
            (Hash $state) -ne $profileHash) {
            throw 'Uninstall did not clean its entry/shortcut/Run value or failed to preserve the DPAPI state.'
        }
        Remove-Item -LiteralPath $state -Force
        "PASS: released v0.4.0 => Tauri overlay, exact install path and one entry, two DPAPI templates and preferences, startup=$startupEnabled; uninstall preserved settings."
    }
    'PASS: both overlays registered the exact Explorer verb; both uninstalls removed the unchanged verb.'

    # Exercise an existing registration customized between install and reinstall.
    # The owner marker alone must not grant permission to reset or remove it.
    $foreignDeskHash = Seed-UnownedDesktopShortcut
    $desktopFlags = $installFlags + '/TASKS=desktopicon'
    Assert-OK $installer $desktopFlags
    Assert-ExplorerRegistration
    $differentCommand = '"C:\synthetic fixture\another.exe" "%1"'
    $customized = [Microsoft.Win32.Registry]::CurrentUser.OpenSubKey($explorerCommandSubkey,$true)
    try {
        $customized.SetValue('', $differentCommand, [Microsoft.Win32.RegistryValueKind]::String)
        $customized.SetValue('FixtureOwnedValue', 'preserve', [Microsoft.Win32.RegistryValueKind]::String)
    } finally { $customized.Dispose() }
    try {
        Assert-OK $installer $desktopFlags
        if ((Read-ExplorerValue $explorerCommandSubkey '') -cne $differentCommand -or
            (Read-ExplorerValue $explorerCommandSubkey 'FixtureOwnedValue') -cne 'preserve' -or
            (Hash $desktopShortcut) -cne $foreignDeskHash -or
            (Read-RegistryValue $markerKey 'DesktopShortcutFile')) {
            throw 'Reinstall clobbered a customized Explorer association.'
        }
        Assert-OK (Current-TestUninstaller) $uninstallFlags
        if ((Read-ExplorerValue $explorerCommandSubkey '') -cne $differentCommand -or
            (Read-ExplorerValue $explorerCommandSubkey 'FixtureOwnedValue') -cne 'preserve' -or
            (Read-ExplorerValue $explorerSubkey 'MinioDropLinkOwner') -cne $expectedExplorerOwner -or
            (Hash $desktopShortcut) -cne $foreignDeskHash) {
            throw 'Uninstall clobbered a customized Explorer association.'
        }
    } finally {
        # Initial registry absence and this exact synthetic sentinel prove fixture ownership.
        if ((Read-ExplorerValue $explorerCommandSubkey 'FixtureOwnedValue') -ceq 'preserve') {
            Remove-Item -LiteralPath $explorerPath -Recurse -Force
        }
        if ((Test-Path -LiteralPath $desktopShortcut -PathType Leaf) -and (Hash $desktopShortcut) -ceq $foreignDeskHash) {
            Remove-Item -LiteralPath $desktopShortcut -Force
        }
    }
    'PASS: reinstall/uninstall preserved the customized Explorer entry and a foreign same-name desktop shortcut.'

    # Fresh custom path, not an in-app move. Retain this exact path on overlay
    # and preserve the opt-in across that overlay's wizard/task defaults.
    $standardApp = $app
    $wideName = (-join [char[]]@(0x6d4b,0x8bd5)) + ' install folder'
    $directory = Join-Path $temp $wideName
    $app = Join-Path $directory 'MinioDropLink.exe'
    $correctCommand = '"' + $app + '" --startup'
    $expectedExplorerCommand = '"' + $app + '" --explorer-upload -- "%1"'
    $expectedExplorerIcon = '"' + $app + '",0'
    $chosenDirectory = '/DIR="' + $directory + '"'
    Assert-OK $installer ($installFlags + $chosenDirectory)
    Assert-Identity '' 'fresh custom Unicode and space path without desktop opt-in'
    Assert-ExplorerRegistration
    Assert-NoDesktopShortcut
    if ((Test-Path -LiteralPath $standardApp) -or (Hash $app) -ne $expectedExe) {
        throw 'Fresh custom install created a second default-path app or used incorrect bytes.'
    }
    Assert-OK $installer $desktopFlags
    Assert-Identity '' 'same custom path with desktop opt-in'
    Assert-ExplorerRegistration
    Assert-OwnDesktopShortcut
    $ownedDeskHash = Hash $desktopShortcut
    if (!(Test-Path -LiteralPath $runKey)) { $null = New-Item -Path $runKey }
    $null = New-ItemProperty -LiteralPath $runKey -PropertyType String -Name $appName -Value $correctCommand -Force
    $env:MINIODROPLINK_UPGRADE_QA = '1'
    try {
        $startupCode = Run-Setup $app @('--startup-self-test') 12
        if ($startupCode -ne 0) { throw "Custom-path installed startup identity failed (code $startupCode)." }
    } finally { $env:MINIODROPLINK_UPGRADE_QA = $savedQa }
    Assert-OK $installer $installFlags
    Assert-Identity $correctCommand 'custom path and previously opted-in shortcut retained'
    Assert-ExplorerRegistration
    Assert-OwnDesktopShortcut
    if ((Hash $desktopShortcut) -cne $ownedDeskHash) { throw 'Same-path overlay rewrote its unchanged desktop link.' }
    Assert-OK $installer ($installFlags + '/MERGETASKS=!desktopicon')
    Assert-Identity $correctCommand 'custom path with explicit desktop opt-out'
    Assert-NoDesktopShortcut
    Assert-OK $installer $desktopFlags
    Assert-OwnDesktopShortcut
    Assert-OK (Current-TestUninstaller) $uninstallFlags
    Assert-NoDesktopShortcut
    Assert-NoExplorerRegistration
    if ((Test-Path -LiteralPath $app) -or (Test-Path -LiteralPath $standardApp) -or
        (Read-RegistryValue $markerKey 'InstalledExe') -or (Read-RegistryValue $runKey $appName) -or
        @(Uninstall-Entries).Count -or @(Start-MenuLinks).Count) {
        throw 'Custom installation uninstall left the app, Run command or duplicate registration.'
    }
    'PASS: fresh custom Unicode/space path, default unchecked, desktop opt-in and persisted selection, exact same-path overlay and installed startup recognition, then removal of owned registration and desktop shortcut.'
} finally {
    $env:MINIODROPLINK_UPGRADE_QA = $savedQa
    if ($process) { Stop-TestApp $process }
    if (Test-Path -LiteralPath $temp) { Remove-Item -LiteralPath $temp -Recurse -Force }
}
