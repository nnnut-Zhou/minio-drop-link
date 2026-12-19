# Verify real packaged-app argv / single-instance relay / background queue on Windows.
# This complements, not replaces, the separate real Windows Shell dispatch fixture.
# The packaged executable uses a synthetic sibling mc that never opens the network.
[CmdletBinding()]
param([Parameter(Mandatory=$true)][string]$PortableZip)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
if ($env:OS -ne 'Windows_NT' -or $env:GITHUB_ACTIONS -ne 'true' -or
    $env:RUNNER_ENVIRONMENT -ne 'github-hosted' -or $env:RUNNER_TEMP -notmatch '^[A-Za-z]:\\' -or
    $PSVersionTable.PSEdition -ne 'Desktop' -or
    [Threading.Thread]::CurrentThread.GetApartmentState() -ne [Threading.ApartmentState]::STA) {
    throw 'Run only on a disposable GitHub-hosted Windows runner in STA Windows PowerShell.'
}
if (@(Get-Process -Name MinioDropLink -ErrorAction SilentlyContinue).Count -ne 0) {
    throw 'A preexisting running app cannot safely share the synthetic file receiver.'
}
$runnerRoot = Get-Item -LiteralPath ([IO.Path]::GetFullPath($env:RUNNER_TEMP))
if (!$runnerRoot.PSIsContainer -or ($runnerRoot.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
    throw 'RUNNER_TEMP must be a real runner directory.'
}
$zip = (Resolve-Path -LiteralPath $PortableZip).ProviderPath
$zipHash = (Get-FileHash -LiteralPath $zip -Algorithm SHA256).Hash.ToLowerInvariant()
$checksumLine = (Get-Content -LiteralPath ($zip + '.sha256') -Raw).Trim()
if ($checksumLine -cne ($zipHash + '  ' + [IO.Path]::GetFileName($zip))) {
    throw 'The portable package did not match its checksum sidecar.'
}
Add-Type -AssemblyName System.Security
Add-Type -AssemblyName System.Windows.Forms
Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
using System.Text;
public static class MdlExplorerAppQaWindow {
    private delegate bool EnumCallback(IntPtr window, IntPtr data);
    [DllImport("user32.dll")] private static extern bool EnumWindows(EnumCallback callback, IntPtr data);
    [DllImport("user32.dll")] private static extern uint GetWindowThreadProcessId(IntPtr window, out uint pid);
    [DllImport("user32.dll")] private static extern bool IsWindowVisible(IntPtr window);
    [DllImport("user32.dll", CharSet=CharSet.Unicode)] private static extern int GetWindowText(IntPtr window, StringBuilder text, int cap);
    [DllImport("user32.dll")] private static extern int GetWindowLongW(IntPtr window, int index);
    [DllImport("user32.dll", SetLastError=true)] private static extern bool PostMessageW(IntPtr window, uint message, IntPtr wparam, IntPtr lparam);
    [DllImport("user32.dll")] public static extern uint GetClipboardSequenceNumber();
    public static IntPtr FindVisible(int expectedPid) {
        IntPtr found = IntPtr.Zero;
        EnumWindows(delegate(IntPtr h, IntPtr unused) {
            uint pid;
            GetWindowThreadProcessId(h, out pid);
            if (pid != (uint)expectedPid || !IsWindowVisible(h)) return true;
            var title = new StringBuilder(100);
            GetWindowText(h, title, title.Capacity);
            if (!String.Equals(title.ToString(), "MinioDropLink", StringComparison.Ordinal)) return true;
            found = h;
            return false;
        }, IntPtr.Zero);
        return found;
    }
    public static bool IsTopmost(IntPtr window) { return (GetWindowLongW(window, -20) & 0x8) != 0; }
    public static bool RequestClose(IntPtr window) { return PostMessageW(window, 0x0010, IntPtr.Zero, IntPtr.Zero); }
}
'@
$utf8 = [Text.UTF8Encoding]::new($false,$true)
$run = Join-Path $runnerRoot.FullName ('mdl-explorer-app-qa-' + [Guid]::NewGuid().ToString('N'))
$appData = Join-Path $run 'LocalAppData'
$profileDir = Join-Path $appData 'MinioDropLink'
$dataDir = Join-Path $run 'sample files'
$historyDir = Join-Path $profileDir 'history-v1'
$templateFile = Join-Path $profileDir 'templates.dat'
$packageDir = Join-Path $run 'unpacked only'
$exe = Join-Path $packageDir 'MinioDropLink.exe'
$trace = Join-Path $appData 'mdl-explorer-app-trace.txt'
$processes = @()
$ownsRun = $false
$ownsClipboard = $false
$priorClipboard = $null

function Start-OwnedApp([string]$Arguments) {
    $info = [Diagnostics.ProcessStartInfo]::new()
    $info.FileName = $exe
    $info.Arguments = $Arguments
    $info.WorkingDirectory = $packageDir
    $info.UseShellExecute = $false
    $info.EnvironmentVariables['LOCALAPPDATA'] = $appData
    $info.EnvironmentVariables['WEBVIEW2_USER_DATA_FOLDER'] = Join-Path $run 'webview-data'
    foreach ($name in @('MINIODROPLINK_UPGRADE_QA','WEBVIEW2_ADDITIONAL_BROWSER_ARGUMENTS')) {
        $info.EnvironmentVariables.Remove($name)
    }
    return [Diagnostics.Process]::Start($info)
}
function Remove-OwnedApp($proc) {
    if ($null -eq $proc) { return }
    $proc.Refresh()
    if (!$proc.HasExited) {
        $proc.Kill()
        if (!$proc.WaitForExit(6000)) { throw 'Synthetic app process did not stop.' }
    }
}
function Wait-MainWindow($proc) {
    for ($i=0; $i -lt 100; $i++) {
        if ($proc.HasExited) { throw 'Packaged app exited before showing the main window.' }
        $window = [MdlExplorerAppQaWindow]::FindVisible($proc.Id)
        if ($window -ne [IntPtr]::Zero) {
            # Wait for the real WebView process so close tests exercise the full app.
            $browser = @(Get-CimInstance Win32_Process -Filter "ParentProcessId=$($proc.Id) AND Name='msedgewebview2.exe'")
            if ($browser.Count -gt 0) { return $window }
        }
        Start-Sleep -Milliseconds 175
    }
    throw 'The packaged app did not display its real window and WebView2.'
}
function Wait-Hidden($proc) {
    for ($i=0; $i -lt 60; $i++) {
        if ($proc.HasExited) { throw 'Close exited rather than entering background.' }
        if ([MdlExplorerAppQaWindow]::FindVisible($proc.Id) -eq [IntPtr]::Zero) { return }
        Start-Sleep -Milliseconds 100
    }
    throw 'The app did not hide through its normal background-close handler.'
}
function Assert-OneOwner($proc) {
    $owners = @(Get-Process -Name MinioDropLink -ErrorAction SilentlyContinue)
    if ($owners.Count -ne 1 -or $owners[0].Id -ne $proc.Id -or $proc.HasExited) {
        throw 'Explorer delivery did not preserve the same single app process.'
    }
}
function Read-Trace {
    if ([IO.File]::Exists($trace)) {
        return [IO.File]::ReadAllLines($trace,$utf8)
    }
}
function History-Files {
    if (Test-Path -LiteralPath $historyDir) {
        Get-ChildItem -LiteralPath $historyDir -File -Filter '*.dat'
    }
}
function Assert-ClipboardUntouched([string]$Expected,[uint32]$Sequence) {
    if ([MdlExplorerAppQaWindow]::GetClipboardSequenceNumber() -ne $Sequence -or
        [Windows.Forms.Clipboard]::GetText() -cne $Expected) {
        throw 'The original foreground clipboard was changed by a background transfer.'
    }
}
function New-SyntheticProfile([string]$letter) {
    return @{
        Upload="https://upload-${letter}.example.invalid"; Download="https://download-${letter}.example.invalid"
        Access="fixture-${letter}-access"; Secret="fixture-${letter}-secret"
        Bucket="fixture-${letter}"; Prefix="queue-${letter}"; Expiry=$null
    }
}
function Write-FakeSettings {
    $idA = '11111111111111111111111111111111'
    $idB = '22222222222222222222222222222222'
    $fixture = @{
        Version=1; SelectedTemplate='Current B'; ExplorerDefaultTemplateId=$idA
        CloseBehavior=2; Theme=1; AlwaysOnTop=$true
        Templates=@(
            @{Name='Explorer A';TemplateId=$idA;Profile=(New-SyntheticProfile 'a')}
            @{Name='Current B';TemplateId=$idB;Profile=(New-SyntheticProfile 'b')}
        )
    }
    $clear = $utf8.GetBytes(($fixture | ConvertTo-Json -Depth 7 -Compress))
    try {
        $protected = [Security.Cryptography.ProtectedData]::Protect($clear,$null,[Security.Cryptography.DataProtectionScope]::CurrentUser)
        [IO.File]::WriteAllBytes($templateFile,$protected)
    } finally { [Array]::Clear($clear,0,$clear.Length) }
}
function Assert-History([hashtable]$Targets) {
    $files = @(History-Files)
    if ($files.Count -ne 2) { throw 'Exactly two encrypted files must exist in completed-link history.' }
    $seen = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    foreach ($file in $files) {
        if ($file.Name -cnotmatch '^[a-f0-9]{32}\.dat$' -or $file.Length -gt 131072) {
            throw 'Unexpected protected history format.'
        }
        $encrypted = [IO.File]::ReadAllBytes($file.FullName)
        $raw = [Text.Encoding]::UTF8.GetString($encrypted)
        if ($raw.Contains('MinioDropLinkCompletedLink') -or $raw.Contains('download-a.example.invalid') -or
            $raw.Contains('X-Amz-Signature')) { throw 'A completed link was written to plaintext history.' }
        $plain = [Security.Cryptography.ProtectedData]::Unprotect($encrypted,$null,[Security.Cryptography.DataProtectionScope]::CurrentUser)
        try {
            $row = $utf8.GetString($plain) | ConvertFrom-Json
            $f = $row.link.fileName
            $linkUri = [Uri]$row.link.url
            if ($row.document -cne 'MinioDropLinkCompletedLink' -or $row.version -ne 1 -or
                $row.link.id -cne [IO.Path]::GetFileNameWithoutExtension($file.Name) -or
                !$seen.Add($f) -or !$Targets.ContainsKey($f) -or $row.link.target.objectKey -cne $Targets[$f] -or
                $row.link.templateName -cne 'Explorer A' -or $row.link.target.bucket -cne 'fixture-a' -or
                $row.link.target.prefix -cne 'queue-a' -or $row.link.target.upload -cne 'https://upload-a.example.invalid' -or
                $row.link.target.download -cne 'https://download-a.example.invalid' -or
                $linkUri.Scheme -cne 'https' -or $linkUri.Host -cne 'download-a.example.invalid' -or
                [Uri]::UnescapeDataString($linkUri.AbsolutePath) -cne ('/fixture-a/' + $Targets[$f])) {
                throw 'Decrypted history did not match the exact synthetic Explorer template and object.'
            }
        } finally { [Array]::Clear($plain,0,$plain.Length) }
    }
}

try {
    $null = New-Item -ItemType Directory -Path $run
    $ownsRun = $true
    $null = New-Item -ItemType Directory -Path $appData, $profileDir, $dataDir
    Expand-Archive -LiteralPath $zip -DestinationPath $packageDir
    $mc = Join-Path $packageDir 'mc.exe'
    if (!(Test-Path -LiteralPath $exe -PathType Leaf) -or !(Test-Path -LiteralPath $mc -PathType Leaf)) {
        throw 'The portable package did not contain the expected app and sibling client.'
    }
    $officialMc = (Get-FileHash -LiteralPath $mc -Algorithm SHA256).Hash
    Remove-Item -LiteralPath $mc -Force
    Add-Type -OutputAssembly $mc -OutputType ConsoleApplication -TypeDefinition @'
using System;
using System.Globalization;
using System.IO;
using System.Text;
using System.Text.RegularExpressions;
using System.Threading;
public static class MdlExplorerAppQaFakeMc {
    private const string UploadAlias = "MC_HOST_dlin";
    private const string SignAlias = "MC_HOST_dlout";
    private static string E(string key) { return Environment.GetEnvironmentVariable(key); }
    private static void Trace(string path, string step, string filename, string obj) {
        File.AppendAllText(path, step + "|" + filename + "|" + obj + "\n", new UTF8Encoding(false));
    }
    public static int Main(string[] args) {
        // No networking libraries or external commands. Only operates on the disposable fixture.
        string home = E("LOCALAPPDATA");
        if (String.IsNullOrEmpty(home) || Path.GetFileName(home) != "LocalAppData" ||
            !Path.GetFileName(Path.GetDirectoryName(home)).StartsWith("mdl-explorer-app-qa-", StringComparison.Ordinal)) return 2;
        var sessionRoot = Path.Combine(home, "MinioDropLink", "sessions-tauri");
        if (args.Length < 7 || args[0] != "--config-dir" || args[2] != "--no-color" || args[3] != "--disable-pager" ||
            !String.Equals(Path.GetDirectoryName(args[1]), sessionRoot, StringComparison.OrdinalIgnoreCase) ||
            !Directory.Exists(args[1]) || E("MC_UPDATE") != "off" || E("MINIO_UPDATE") != "off" || E("NO_PROXY") != "*") return 3;
        bool upload = args[4] == "cp";
        if (upload) {
            if (args.Length != 7 || !String.Equals(Path.GetDirectoryName(args[5]),
                    Path.Combine(Path.GetDirectoryName(home), "sample files"), StringComparison.OrdinalIgnoreCase) ||
                !File.Exists(args[5]) || E(SignAlias) != null ||
                E(UploadAlias) != "https://fixture-a-access:fixture-a-secret@upload-a.example.invalid") return 4;
        } else {
            // The default duration leaves --expire absent; assert exact fixed argv.
            if (args.Length != 8 || args[4] != "--json" || args[5] != "share" || args[6] != "download" || E(UploadAlias) != null ||
                E(SignAlias) != "https://fixture-a-access:fixture-a-secret@download-a.example.invalid") return 5;
        }
        string target = args[args.Length - 1];
        string alias = upload ? "dlin/" : "dlout/";
        if (!target.StartsWith(alias, StringComparison.Ordinal)) return 6;
        string obj = target.Substring(alias.Length);
        if (!Regex.IsMatch(obj, @"^fixture-a/queue-a/[a-f0-9]{32}/[^/]+$")) return 7;
        string filename = obj.Substring(obj.LastIndexOf('/') + 1);
        if (upload && !String.Equals(filename, Path.GetFileName(args[5]), StringComparison.Ordinal)) return 8;
        string trace = Path.Combine(home, "mdl-explorer-app-trace.txt");
        // Output is ASCII (including the encoded URL); do not change the code page
        // of the process's redirected pipe. Unicode trace uses explicit UTF-8.
        if (upload) {
            Trace(trace, "cp-start", filename, obj);
            Console.Write("\rfixture : 256.00 KiB / 1.00 MiB [=> ] 25.00% 2.00 MiB/s 1s\r");
            Console.Out.Flush();
            Thread.Sleep(650);
            Trace(trace, "cp-end", filename, obj);
            return 0;
        }
        Trace(trace, "sign-start", filename, obj);
        Thread.Sleep(260);
        string path = String.Join("/", Array.ConvertAll(obj.Split('/'), Uri.EscapeDataString));
        string date = DateTime.UtcNow.ToString("yyyyMMdd'T'HHmmss'Z'", CultureInfo.InvariantCulture);
        string url = "https://download-a.example.invalid/" + path + "?X-Amz-Algorithm=AWS4-HMAC-SHA256" +
            "&X-Amz-Date=" + date + "&X-Amz-Expires=604800&X-Amz-Credential=synthetic%2Fonly" +
            "&X-Amz-SignedHeaders=host&X-Amz-Signature=" + new String('a',64);
        Trace(trace, "sign-end", filename, obj);
        Console.WriteLine("{\"status\":\"success\",\"share\":\"" + url + "\"}");
        return 0;
    }
}
'@
    if ((Get-FileHash -LiteralPath $mc -Algorithm SHA256).Hash -ceq $officialMc) {
        throw 'The process test must not launch the real client.'
    }
    Write-FakeSettings
    $templateHash = (Get-FileHash -LiteralPath $templateFile -Algorithm SHA256).Hash
    $han = -join [char[]]@(0x822A,0x62CD)
    $names = @("CI ${han} one.txt","CI ${han} two +#.txt")
    $paths = @($names | ForEach-Object { Join-Path $dataDir $_ })
    foreach ($file in $paths) { [IO.File]::WriteAllText($file,'synthetic upload', $utf8) }

    $owner = Start-OwnedApp ''
    $processes += $owner
    $window = Wait-MainWindow $owner
    if (![MdlExplorerAppQaWindow]::IsTopmost($window)) { throw 'Saved AlwaysOnTop was not applied by the real window.' }
    if (![MdlExplorerAppQaWindow]::RequestClose($window)) { throw 'Could not send the normal Windows close request.' }
    Wait-Hidden $owner
    Assert-OneOwner $owner
    $priorClipboard = [Windows.Forms.Clipboard]::GetDataObject()
    $sentinel = 'mdl-explorer-foreground-sentinel-' + [Guid]::NewGuid().ToString('N')
    [Windows.Forms.Clipboard]::SetText($sentinel)
    $ownsClipboard = $true
    $sequence = [MdlExplorerAppQaWindow]::GetClipboardSequenceNumber()

    $relay1 = Start-OwnedApp ('--explorer-upload -- "' + $paths[0] + '"')
    $processes += $relay1
    $relay2 = Start-OwnedApp ('--explorer-upload -- "' + $paths[1] + '"')
    $processes += $relay2
    foreach ($relay in @($relay1,$relay2)) {
        if (!$relay.WaitForExit(10000) -or $relay.ExitCode -ne 0) { throw 'An Explorer delivery did not return from single-instance relay.' }
    }
    Assert-OneOwner $owner
    $clock = [Diagnostics.Stopwatch]::StartNew()
    do {
        if ($owner.HasExited -or [MdlExplorerAppQaWindow]::FindVisible($owner.Id) -ne [IntPtr]::Zero) {
            throw 'Background Explorer upload exited or raised the main window.'
        }
        if (@(History-Files).Count -ge 2) { break }
        Start-Sleep -Milliseconds 140
    } while ($clock.Elapsed.TotalSeconds -lt 24)
    Start-Sleep -Milliseconds 450
    Assert-OneOwner $owner
    if ([MdlExplorerAppQaWindow]::FindVisible($owner.Id) -ne [IntPtr]::Zero) { throw 'Completed background upload raised the main window.' }
    Assert-ClipboardUntouched $sentinel $sequence

    $lines = @(Read-Trace)
    if ($lines.Count -ne 8) { throw "Expected eight exact serialized upload/sign trace stages; got $($lines.Count)." }
    $stages = @('cp-start','cp-end','sign-start','sign-end')
    $keys = @{}
    for ($i = 0; $i -lt 2; $i++) {
        $first = $lines[4 * $i].Split('|')
        if ($first.Count -ne 3) { throw 'Malformed synthetic transfer trace.' }
        $name = $first[1]
        $object = $first[2]
        if ($names -cnotcontains $name -or $keys.ContainsKey($name) -or
            !$object.EndsWith('/' + $name,[StringComparison]::Ordinal) -or $object -cnotmatch '^fixture-a/queue-a/[a-f0-9]{32}/') {
            throw 'An original Unicode filename did not use the exact upload template and unique object key.'
        }
        $keys[$name] = $object.Substring('fixture-a/'.Length)
        for ($step=0; $step -lt 4; $step++) {
            if ($lines[4*$i+$step] -cne ($stages[$step] + '|' + $name + '|' + $object)) {
                throw 'Transfers overlapped or a signing target differed from the uploaded object.'
            }
        }
    }
    Assert-History $keys
    if ((Get-FileHash -LiteralPath $templateFile -Algorithm SHA256).Hash -cne $templateHash) {
        throw 'Background delivery rewrote the selected or default template.'
    }
    Remove-OwnedApp $owner
    $reopened = Start-OwnedApp ''
    $processes += $reopened
    $nextWindow = Wait-MainWindow $reopened
    if (![MdlExplorerAppQaWindow]::IsTopmost($nextWindow)) { throw 'AlwaysOnTop did not persist on clean app reopen.' }
    Start-Sleep -Milliseconds 350
    if (@(Read-Trace).Count -ne 8) { throw 'Reopening unexpectedly uploaded a file again.' }
    Assert-History $keys
    Assert-ClipboardUntouched $sentinel $sequence
    if ((Get-FileHash -LiteralPath $zip -Algorithm SHA256).Hash.ToLowerInvariant() -cne $zipHash) {
        throw 'The original package was modified by the fixture.'
    }
    'PASS: packaged Windows app kept one hidden owner; two exact Unicode paths uploaded and signed serially using Explorer A; two DPAPI records, unchanged clipboard, and topmost on reopen.'
} finally {
    try {
        foreach ($proc in $processes) {
            try { Remove-OwnedApp $proc } finally { $proc.Dispose() }
        }
    } finally {
        try {
            if ($ownsClipboard) {
                if ($null -eq $priorClipboard) { [Windows.Forms.Clipboard]::Clear() }
                else { [Windows.Forms.Clipboard]::SetDataObject($priorClipboard,$true) }
            }
        } finally {
            if ($ownsRun) { Remove-Item -LiteralPath $run -Recurse -Force }
        }
    }
}
