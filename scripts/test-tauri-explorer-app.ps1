# Verify real packaged-app argv / single-instance relay / background queue on Windows.
# This complements, not replaces, the separate real Windows Shell dispatch fixture.
# The genuine pinned mc may connect only to non-accepting loopback TLS fixtures.
# A separate negative case proves a modified sibling is never executed.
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
    [DllImport("shell32.dll", CharSet=CharSet.Unicode, ExactSpelling=true)]
    private static extern IntPtr CommandLineToArgvW(string commandLine, out int count);
    [DllImport("kernel32.dll")] private static extern IntPtr LocalFree(IntPtr value);
    public static string[] Argv(string commandLine) {
        int count;
        IntPtr result = CommandLineToArgvW(commandLine, out count);
        if (result == IntPtr.Zero) return new string[0];
        try {
            if (count < 1 || count > 16) return new string[0];
            var args = new string[count];
            for (int i=0; i<count; i++) args[i]=Marshal.PtrToStringUni(Marshal.ReadIntPtr(result,i*IntPtr.Size));
            return args;
        } finally { LocalFree(result); }
    }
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
$fakeMarker = Join-Path $run 'modified-mc-executed.txt'
$expectedMc = 'c8db13ebeda31497f354c0e950809db0ae9b2a2a69b8afee68c128c37300c157'
$targetA = $null
$targetB = $null
$signer = $null
$clearTarget = $null
$processes = @()
$ownsRun = $false
$ownsClipboard = $false
$priorClipboard = $null

function Start-OwnedApp([string]$Arguments,[string]$Application=$exe,[string]$ViewDirectory=(Join-Path $run 'webview-data'),[string]$AppDataDirectory=$appData) {
    $info = [Diagnostics.ProcessStartInfo]::new()
    $info.FileName = $Application
    $info.Arguments = $Arguments
    $info.WorkingDirectory = [IO.Path]::GetDirectoryName($Application)
    $info.UseShellExecute = $false
    $info.EnvironmentVariables['LOCALAPPDATA'] = $AppDataDirectory
    $info.EnvironmentVariables['WEBVIEW2_USER_DATA_FOLDER'] = $ViewDirectory
    foreach ($name in @('MINIODROPLINK_UPGRADE_QA','WEBVIEW2_ADDITIONAL_BROWSER_ARGUMENTS')) {
        $info.EnvironmentVariables.Remove($name)
    }
    return [Diagnostics.Process]::Start($info)
}
function Clear-OwnedRun {
    # Closing the app can precede Windows releasing executable mappings. Do not
    # turn a successful product check into a FileInUse failure or wait forever.
    for ($attempt=0; $attempt -lt 10; $attempt++) {
        if (!(Test-Path -LiteralPath $run)) { return }
        try {
            Remove-Item -LiteralPath $run -Recurse -Force -ErrorAction Stop
            return
        } catch [IO.IOException],[UnauthorizedAccessException] {
            Start-Sleep -Milliseconds 500
        }
    }
    Write-Warning 'A Windows mapping outlived the bounded cleanup wait. This runner owns the synthetic directory and will discard it.'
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
function New-SyntheticProfile([string]$letter,[int]$port,[int]$signPort,[switch]$ClearUpload) {
    $transport = if ($ClearUpload) { 'http' } else { 'https' }
    return @{
        Upload="${transport}://127.0.0.1:$port"; Download="https://127.0.0.1:$signPort"
        Access="fixture-${letter}-access"; Secret="fixture-${letter}-secret"
        Bucket="fixture-${letter}"; Prefix="queue-${letter}"; Expiry=$null
    }
}
function Write-FakeSettings([int]$aPort,[int]$bPort,[int]$signPort,[string]$ProfileFile=$templateFile,[switch]$ClearUpload) {
    $idA = '11111111111111111111111111111111'
    $idB = '22222222222222222222222222222222'
    $fixture = @{
        Version=1; SelectedTemplate='Current B'; ExplorerDefaultTemplateId=$idA
        CloseBehavior=2; Theme=1; AlwaysOnTop=$true
        Templates=@(
            @{Name='Explorer A';TemplateId=$idA;Profile=(New-SyntheticProfile 'a' $aPort $signPort -ClearUpload:$ClearUpload)}
            @{Name='Current B';TemplateId=$idB;Profile=(New-SyntheticProfile 'b' $bPort $signPort)}
        )
    }
    $clear = $utf8.GetBytes(($fixture | ConvertTo-Json -Depth 7 -Compress))
    try {
        $protected = [Security.Cryptography.ProtectedData]::Protect($clear,$null,[Security.Cryptography.DataProtectionScope]::CurrentUser)
        [IO.File]::WriteAllBytes($ProfileFile,$protected)
    } finally { [Array]::Clear($clear,0,$clear.Length) }
}
function New-LoopbackListener {
    $listener = [Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback,0)
    $listener.Start(12)
    return $listener
}
function Get-UploadObservation($owner,[string]$Sidecar,[string[]]$ExpectedPaths) {
    # One worker at a time, inspected only while its own loopback handshake is held.
    # Do not print command lines, full paths, URLs or environment variables.
    $rows = @(Get-CimInstance Win32_Process -Filter "ParentProcessId=$($owner.Id) AND Name='mc.exe'")
    if ($rows.Count -ne 1 -or $rows[0].ExecutablePath -ine $Sidecar -or !$rows[0].CommandLine) {
        throw "The controlled loopback client did not have exactly one genuine child; count=$($rows.Count)."
    }
    $row = $rows[0]
    $argv = [MdlExplorerAppQaWindow]::Argv($row.CommandLine)
    if ($argv.Count -ne 8 -or $argv[0] -ine $Sidecar -or $argv[1] -cne '--config-dir' -or
        $argv[3] -cne '--no-color' -or $argv[4] -cne '--disable-pager' -or $argv[5] -cne 'cp' -or
        $ExpectedPaths -cnotcontains $argv[6] -or
        $argv[7] -cnotmatch '^dlin/fixture-a/queue-a/[a-f0-9]{32}/[^/]+$' -or
        !$argv[7].EndsWith('/' + [IO.Path]::GetFileName($argv[6]),[StringComparison]::Ordinal)) {
        throw 'Pinned client argv did not carry an exact synthetic file and template-A destination.'
    }
    return [pscustomobject]@{Pid=[uint32]$row.ProcessId; File=$argv[6]}
}
function Observe-TlsAttempt($listener,$owner,[string]$Sidecar,[string[]]$ExpectedPaths) {
    $client = $listener.AcceptTcpClient()
    try {
        $stream = $client.GetStream()
        $stream.ReadTimeout = 2500
        $stream.WriteTimeout = 2500
        $header = [byte[]]::new(6)
        $read = 0
        while ($read -lt $header.Length) {
            $n = $stream.Read($header,$read,$header.Length-$read)
            if ($n -le 0) { throw 'Client closed before the TLS ClientHello header.' }
            $read += $n
        }
        $recordLength = 256 * [int]$header[3] + [int]$header[4]
        if ($header[0] -ne 22 -or $header[1] -ne 3 -or $header[5] -ne 1 -or
            $recordLength -lt 1 -or $recordLength -gt 16384) {
            throw 'Loopback received a non-TLS request; no payload was accepted.'
        }
        # Drain this bounded handshake record before the alert, avoiding a reset
        # caused by unread ClientHello bytes. Never drain or accept HTTP/S3 data.
        $rest = [byte[]]::new($recordLength - 1)
        $read = 0
        while ($read -lt $rest.Length) {
            $n = $stream.Read($rest,$read,$rest.Length-$read)
            if ($n -le 0) { throw 'TLS ClientHello record ended early.' }
            $read += $n
        }
        $observed = Get-UploadObservation $owner $Sidecar $ExpectedPaths
        # Abort TLS before exchanging certificates or receiving any HTTP/S3 data.
        # This fatal TLS handshake_failure alert makes the failure immediate.
        $alert = [byte[]]@(21,3,3,0,2,2,40)
        $stream.Write($alert,0,$alert.Length)
        $client.Client.Shutdown([Net.Sockets.SocketShutdown]::Send)
        return $observed
    } finally { $client.Dispose() }
}
function Observe-ClearHttpAttempt($listener,$owner,[string]$Sidecar,[string]$ExpectedPath) {
    $client = $listener.AcceptTcpClient()
    try {
        $stream = $client.GetStream()
        $stream.ReadTimeout = 1200
        $stream.WriteTimeout = 1200
        $readClock = [Diagnostics.Stopwatch]::StartNew()
        $head = [Collections.Generic.List[byte]]::new()
        $complete = $false
        # Observe only the request header. Throttle the overall wait in addition
        # to the per-read timeout; no upload content or private data is consumed.
        while ($head.Count -lt 16384 -and $readClock.Elapsed.TotalSeconds -lt 4) {
            $next = $stream.ReadByte()
            if ($next -lt 0) { break }
            $head.Add([byte]$next)
            $n = $head.Count
            if ($n -ge 4 -and $head[$n-4] -eq 13 -and $head[$n-3] -eq 10 -and
                $head[$n-2] -eq 13 -and $head[$n-1] -eq 10) {
                $complete = $true; break
            }
        }
        if (!$complete) { throw 'The explicit HTTP endpoint did not receive a bounded, complete request header.' }
        $request = [Text.Encoding]::ASCII.GetString($head.ToArray())
        $requestLine = ($request -split "`r`n",2)[0]
        if ($requestLine -cnotmatch '^(GET|HEAD|PUT) /fixture-a(?:[/?][^ ]*)? HTTP/1\.[01]$' -or
            $request -notmatch '(?im)^Authorization: AWS4-HMAC-SHA256 Credential=fixture-a-access/') {
            throw 'The explicit HTTP upload did not use synthetic template A and its expected scoped S3 request.'
        }
        $observed = Get-UploadObservation $owner $Sidecar @($ExpectedPath)
        $body = '<Error><Code>AccessDenied</Code><Message>Disposable fixture rejects data.</Message></Error>'
        $response = "HTTP/1.1 403 Forbidden`r`nContent-Type: application/xml`r`nContent-Length: $($body.Length)`r`nConnection: close`r`n`r`n"
        if (!$requestLine.StartsWith('HEAD ',[StringComparison]::Ordinal)) { $response += $body }
        $bytes = [Text.Encoding]::ASCII.GetBytes($response)
        $stream.Write($bytes,0,$bytes.Length)
        return $observed
    } finally { $client.Dispose() }
}
function Assert-OnlyTargetA($other,$download) {
    if ($other.Pending() -or $download.Pending()) {
        throw 'Unchosen template or signing listener was contacted.'
    }
}
function Start-Relay([string]$File,[string]$Application=$exe,[string]$ViewDirectory=(Join-Path $run 'webview-data'),[string]$AppDataDirectory=$appData) {
    return Start-OwnedApp ('--explorer-upload -- "' + $File + '"') $Application $ViewDirectory $AppDataDirectory
}
function Wait-Relay($relay) {
    if (!$relay.WaitForExit(10000) -or $relay.ExitCode -ne 0) {
        throw 'Explorer transfer did not return through the single-instance relay.'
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
    if ((Get-FileHash -LiteralPath $mc -Algorithm SHA256).Hash.ToLowerInvariant() -cne $expectedMc) {
        throw 'The positive dispatch observation requires the genuine pinned Windows mc.'
    }
    $targetA = New-LoopbackListener
    $targetB = New-LoopbackListener
    $signer = New-LoopbackListener
    Write-FakeSettings $targetA.LocalEndpoint.Port $targetB.LocalEndpoint.Port $signer.LocalEndpoint.Port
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

    $relay1 = Start-Relay $paths[0]
    $processes += $relay1
    $relay2 = Start-Relay $paths[1]
    $processes += $relay2
    foreach ($relay in @($relay1,$relay2)) { Wait-Relay $relay }
    Assert-OneOwner $owner
    $observed = [Collections.Generic.Dictionary[string,uint32]]::new([StringComparer]::Ordinal)
    $clock = [Diagnostics.Stopwatch]::StartNew()
    $helloCount = 0
    Write-Output 'Explorer stage: real app is hidden, both relay processes returned; observing pinned-client loopback traffic.'
    do {
        if ($owner.HasExited -or [MdlExplorerAppQaWindow]::FindVisible($owner.Id) -ne [IntPtr]::Zero) {
            throw 'Background Explorer dispatch exited or raised its main window.'
        }
        Assert-OnlyTargetA $targetB $signer
        if ($targetA.Pending()) {
            $helloCount++
            $call = Observe-TlsAttempt $targetA $owner $mc $paths
            if ($observed.ContainsKey($call.File)) {
                if ($observed[$call.File] -ne $call.Pid) { throw 'A duplicate upload invocation was observed.' }
            } else {
                if ($observed.ContainsValue($call.Pid)) { throw 'One pinned-client invocation claimed more than one file.' }
                $observed.Add($call.File,$call.Pid)
            }
        } else { Start-Sleep -Milliseconds 90 }
        if ($observed.Count -ge 2) { break }
    } while ($clock.Elapsed.TotalSeconds -lt 30)
    $hadSession = Test-Path -LiteralPath (Join-Path $profileDir 'sessions-tauri')
    Write-Output ("Explorer synthetic evidence: same owner; verified exact file process invocations={0}; A TLS ClientHellos={1}; session directory={2}" -f $observed.Count,$helloCount,$hadSession)
    if ($observed.Count -ne 2) { throw 'Did not observe both genuine upload launches at template A; see stage counts.' }
    Assert-OnlyTargetA $targetB $signer
    Assert-OneOwner $owner
    if (@(History-Files).Count -ne 0) { throw 'Deliberately rejected TLS must not become a completed link.' }
    Assert-ClipboardUntouched $sentinel $sequence
    'PASS: hidden same-instance Explorer dispatch launched genuine pinned mc serially for two exact Unicode paths, using only explicit default A; certificate trust was not changed.'
    Remove-OwnedApp $owner

    # Start the unchanged application from a second directory with its own
    # WebView profile. No overwrites or deletes of the live genuine sidecar.
    $negativeDir = Join-Path $run 'negative-package'
    $negativeView = Join-Path $run 'negative-webview-data'
    $negativeExe = Join-Path $negativeDir 'MinioDropLink.exe'
    $negativeMc = Join-Path $negativeDir 'mc.exe'
    $null = New-Item -ItemType Directory -Path $negativeDir
    Copy-Item -LiteralPath $exe -Destination $negativeExe
    Add-Type -OutputAssembly $negativeMc -OutputType ConsoleApplication -TypeDefinition @'
using System;
using System.IO;
public static class MdlExplorerAppQaRejectedSidecar {
    public static int Main(string[] args) {
        string here = AppDomain.CurrentDomain.BaseDirectory.TrimEnd(Path.DirectorySeparatorChar);
        string root = Path.GetDirectoryName(here);
        if (Path.GetFileName(root).StartsWith("mdl-explorer-app-qa-", StringComparison.Ordinal))
            File.WriteAllText(Path.Combine(root, "modified-mc-executed.txt"), "Integrity failure");
        return 9;
    }
}
'@
    $reopened = Start-OwnedApp '' $negativeExe $negativeView
    $processes += $reopened
    $nextWindow = Wait-MainWindow $reopened
    if (![MdlExplorerAppQaWindow]::IsTopmost($nextWindow)) { throw 'AlwaysOnTop did not persist on clean app reopen.' }
    if (![MdlExplorerAppQaWindow]::RequestClose($nextWindow)) { throw 'Could not send the second normal close request.' }
    Wait-Hidden $reopened
    $badRelay = Start-Relay $paths[0] $negativeExe $negativeView
    $processes += $badRelay
    Wait-Relay $badRelay
    Start-Sleep -Milliseconds 2400
    Assert-OneOwner $reopened
    if (Test-Path -LiteralPath $fakeMarker) { throw 'The packaged app executed a modified sidecar.' }
    Assert-OnlyTargetA $targetB $signer
    if (@(History-Files).Count -ne 0) { throw 'The synthetic integrity negative produced completed history.' }
    Assert-ClipboardUntouched $sentinel $sequence
    if ((Get-FileHash -LiteralPath $templateFile -Algorithm SHA256).Hash -cne $templateHash) {
        throw 'Background delivery rewrote the selected or default template.'
    }
    'PASS: modified sidecar was not executed; clipboard and saved settings stayed unchanged; topmost persisted. LIMIT: the TLS fixture intentionally rejected both uploads, so signed history was not tested here.'
    Remove-OwnedApp $reopened

    # A new isolated book explicitly saves A over HTTP. B and signing still point
    # to the original HTTPS canaries. No defaults or TLS behavior are substituted.
    $clearTarget = New-LoopbackListener
    $clearData = Join-Path $run 'clear-local'
    $clearProfile = Join-Path $clearData 'MinioDropLink'
    $clearFile = Join-Path $clearProfile 'templates.dat'
    $clearView = Join-Path $run 'clear-webview'
    $null = New-Item -ItemType Directory -Path $clearData, $clearProfile
    Write-FakeSettings $clearTarget.LocalEndpoint.Port $targetB.LocalEndpoint.Port $signer.LocalEndpoint.Port -ProfileFile $clearFile -ClearUpload
    $clearBookHash = (Get-FileHash -LiteralPath $clearFile -Algorithm SHA256).Hash
    $clearOwner = Start-OwnedApp '' $exe $clearView $clearData
    $processes += $clearOwner
    $clearWindow = Wait-MainWindow $clearOwner
    if (![MdlExplorerAppQaWindow]::RequestClose($clearWindow)) { throw 'Could not hide the independent HTTP fixture window.' }
    Wait-Hidden $clearOwner
    $clearRelay = Start-Relay $paths[0] $exe $clearView $clearData
    $processes += $clearRelay
    Wait-Relay $clearRelay
    $clearClock = [Diagnostics.Stopwatch]::StartNew()
    $clearCall = $null
    do {
        if ($clearOwner.HasExited -or [MdlExplorerAppQaWindow]::FindVisible($clearOwner.Id) -ne [IntPtr]::Zero) {
            throw 'The already configured HTTP Explorer upload prompted or raised its hidden window.'
        }
        Assert-OnlyTargetA $targetB $signer
        if ($clearTarget.Pending()) {
            $clearCall = Observe-ClearHttpAttempt $clearTarget $clearOwner $mc $paths[0]
            break
        }
        Start-Sleep -Milliseconds 90
    } while ($clearClock.Elapsed.TotalSeconds -lt 15)
    if (!$clearCall -or $clearCall.File -cne $paths[0]) {
        throw 'The hidden app did not send the explicit HTTP upload without confirmation.'
    }
    Start-Sleep -Milliseconds 220
    Assert-OneOwner $clearOwner
    Assert-OnlyTargetA $targetB $signer
    if ([MdlExplorerAppQaWindow]::FindVisible($clearOwner.Id) -ne [IntPtr]::Zero) {
        throw 'The deliberate transport fixture rejection reopened a hidden application window.'
    }
    Assert-ClipboardUntouched $sentinel $sequence
    if ((Get-FileHash -LiteralPath $clearFile -Algorithm SHA256).Hash -cne $clearBookHash) {
        throw 'The explicit HTTP dispatch unexpectedly rewrote the protected profile.'
    }
    if ((Get-FileHash -LiteralPath $zip -Algorithm SHA256).Hash.ToLowerInvariant() -cne $zipHash) {
        throw 'The original package was modified by the fixture.'
    }
    'PASS: the exact saved HTTP profile sent a genuine S3 request for the synthetic Unicode file with no visible prompt, foreground window, clipboard change, profile rewrite or fallback destination. The local fixture rejected the transfer before storing data.'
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
            foreach ($listener in @($targetA,$targetB,$signer,$clearTarget)) {
                if ($null -ne $listener) { $listener.Stop() }
            }
            if ($ownsRun) { Clear-OwnedRun }
        }
    }
}
