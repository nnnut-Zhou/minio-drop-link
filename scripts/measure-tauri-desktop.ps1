[CmdletBinding()]
param(
    [Parameter(Mandatory=$true)][string]$NewPortableZip,
    [string]$LegacyPortableZip,
    [ValidateRange(1,5)][int]$Trials=3,
    [ValidateRange(3,30)][int]$IdleSeconds=8,
    [string]$OutputJson
)
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
if ($env:OS -ne 'Windows_NT' -or $env:GITHUB_ACTIONS -ne 'true' -or !$env:RUNNER_TEMP) {
    throw 'This synthetic measurement only runs on a disposable Windows GitHub Actions runner.'
}
$runner = [IO.Path]::GetFullPath($env:RUNNER_TEMP).TrimEnd('\') + '\'
$reportPath = $null
if ($OutputJson) {
    $reportPath = [IO.Path]::GetFullPath($OutputJson)
    if (!$reportPath.StartsWith($runner,[StringComparison]::OrdinalIgnoreCase) -or
        !(Test-Path -LiteralPath (Split-Path -Parent $reportPath) -PathType Container)) {
        throw 'Put the optional JSON in an existing directory under RUNNER_TEMP.'
    }
}
$other = @([Diagnostics.Process]::GetProcessesByName('MinioDropLink'))
foreach ($p in $other) { $p.Dispose() }
if ($other.Count) { throw 'Another MinioDropLink instance is running. This test will not close it or touch its preferences.' }

Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
using System.Text;

public static class MdlTimingWindow {
    private delegate bool Enumerator(IntPtr window, IntPtr parameter);
    [DllImport("user32.dll")] private static extern bool EnumWindows(Enumerator callback, IntPtr parameter);
    [DllImport("user32.dll")] private static extern bool IsWindowVisible(IntPtr window);
    [DllImport("user32.dll")] private static extern bool IsIconic(IntPtr window);
    [DllImport("user32.dll")] private static extern IntPtr GetWindow(IntPtr window,uint command);
    [DllImport("user32.dll")] private static extern uint GetWindowThreadProcessId(IntPtr window,out uint processId);
    [DllImport("user32.dll", CharSet=CharSet.Unicode)] private static extern int GetWindowText(IntPtr window,StringBuilder buffer,int maximum);
    public static bool HasVisibleAppWindow(int id) {
        bool found = false;
        EnumWindows((window, ignored) => {
            uint owner;
            GetWindowThreadProcessId(window, out owner);
            if (owner != (uint)id || !IsWindowVisible(window) || IsIconic(window)
                || GetWindow(window, 4) != IntPtr.Zero) return true; // no owned alerts/splash windows
            var title=new StringBuilder(128);
            GetWindowText(window,title,title.Capacity);
            if (!String.Equals(title.ToString(),"MinioDropLink",StringComparison.Ordinal)) return true;
            found=true;
            return false;
        },IntPtr.Zero);
        return found;
    }
}
'@

function Sha([string]$File) {
    return (Get-FileHash -Algorithm SHA256 -LiteralPath $File).Hash.ToLowerInvariant()
}
function Matches-Creation($Process,$Row) {
    return [Math]::Abs(($Process.StartTime.ToUniversalTime() - ([DateTime]$Row.CreationDate).ToUniversalTime()).TotalSeconds) -lt 1
}
function Read-Tree([int]$RootId) {
    # The only global query is process ID/parent/start/name, on this disposable runner.
    # It does not read commands, environment, paths, owner names or process memory.
    $all = @(Get-CimInstance -ClassName Win32_Process -Property @('ProcessId','ParentProcessId','CreationDate','Name'))
    $r = $all | Where-Object { $_.ProcessId -eq $RootId -and $_.Name -ieq 'MinioDropLink.exe' } | Select-Object -First 1
    if (!$r -or !$r.CreationDate) { return @() }
    $fifo = [Collections.Generic.Queue[object]]::new()
    $done = [Collections.Generic.HashSet[int]]::new()
    $fifo.Enqueue($r)
    $null = $done.Add($RootId)
    while ($fifo.Count) {
        $parent = $fifo.Dequeue()
        $parent
        foreach ($child in $all) {
            # A child must be no older than its current parent; parent PIDs can be reused.
            if ($child.ParentProcessId -eq $parent.ProcessId -and $child.CreationDate -and
                $child.CreationDate -ge $parent.CreationDate -and $done.Add([int]$child.ProcessId)) {
                $fifo.Enqueue($child)
            }
        }
    }
}
function Read-Memory([int]$RootId) {
    $rows = @(Read-Tree $RootId)
    if (!$rows.Count) { throw 'The measured app left before its idle process-tree sample.' }
    [long]$private=0
    [long]$working=0
    [int]$total=0
    [int]$edge=0
    foreach ($row in $rows) {
        $p=$null
        try {
            $p = [Diagnostics.Process]::GetProcessById([int]$row.ProcessId)
            if ($p.HasExited -or !(Matches-Creation $p $row)) { continue }
            $p.Refresh()
            $private += $p.PrivateMemorySize64
            $working += $p.WorkingSet64
            $total++
            if ($row.Name -ieq 'msedgewebview2.exe') { $edge++ }
        } catch [ArgumentException] {
            if ($row.ProcessId -eq $RootId) { throw 'The measured root process disappeared.' }
        } catch [InvalidOperationException] {
            if ($row.ProcessId -eq $RootId) { throw 'The measured root process disappeared.' }
        } finally {
            if ($p) { $p.Dispose() }
        }
    }
    if (!$total -or !$private -or !$working) { throw 'No usable sample for the measured app tree.' }
    return [pscustomobject]@{PrivateBytes=$private;WorkingSetBytes=$working;ProcessCount=$total;WebView2Processes=$edge}
}
function Median([double[]]$Values) {
    if (!$Values.Count) { throw 'Cannot summarize zero observations.' }
    $order = @($Values | Sort-Object)
    $mid = [int][Math]::Floor($order.Count/2)
    if ($order.Count % 2) { return $order[$mid] }
    return ($order[$mid-1]+$order[$mid])/2
}
function Stop-AppTree($App,[object[]]$Rows) {
    if (!$App.HasExited) {
        Stop-Process -Id $App.Id -Force -ErrorAction SilentlyContinue
        $null = $App.WaitForExit(5500)
    }
    # Only start-time-verified WebView2 children of this particular fixture may be
    # cleaned here; never terminate browsers or an unrelated process by name alone.
    foreach ($row in $Rows) {
        if ($row.Name -ine 'msedgewebview2.exe') { continue }
        $p=$null
        try {
            $p = [Diagnostics.Process]::GetProcessById([int]$row.ProcessId)
            if (!$p.HasExited -and (Matches-Creation $p $row)) {
                $p.Kill()
                $null = $p.WaitForExit(4000)
            }
        } catch [ArgumentException] {} catch [InvalidOperationException] {}
        finally { if ($p) { $p.Dispose() } }
    }
}
function Measure-Case($Artifact,[int]$Iteration,[string]$Scratch) {
    $any = @([Diagnostics.Process]::GetProcessesByName('MinioDropLink'))
    foreach ($a in $any) { $a.Dispose() }
    if ($any.Count) { throw 'Another app instance is running; no measurement started.' }
    $profile = Join-Path $Scratch ("profile-$($Artifact.Label)-$Iteration")
    $local = (New-Item -ItemType Directory -Path (Join-Path $profile 'local') -Force).FullName
    $view = (New-Item -ItemType Directory -Path (Join-Path $profile 'view') -Force).FullName
    $info = [Diagnostics.ProcessStartInfo]::new($Artifact.Executable)
    $info.UseShellExecute = $false
    $info.WorkingDirectory = Split-Path -Parent $Artifact.Executable
    # Same fresh profile policy for both apps, never the runner's user settings.
    $info.EnvironmentVariables['LOCALAPPDATA'] = $local
    $info.EnvironmentVariables['WEBVIEW2_USER_DATA_FOLDER'] = $view
    foreach ($developer in @('WEBVIEW2_ADDITIONAL_BROWSER_ARGUMENTS','WEBVIEW2_PIPE_FOR_SCRIPT_DEBUGGER','MINIODROPLINK_UPGRADE_QA')) {
        $info.EnvironmentVariables.Remove($developer)
    }
    $app = $null
    $descendants = @()
    try {
        $timer = [Diagnostics.Stopwatch]::StartNew()
        $app = [Diagnostics.Process]::Start($info)
        $window = $false
        do {
            if ($app.HasExited) { throw "$($Artifact.Label) closed before its normal top-level HWND ($($app.ExitCode))." }
            $window = [MdlTimingWindow]::HasVisibleAppWindow($app.Id)
            if (!$window) { Start-Sleep -Milliseconds 15 }
        } until ($window -or $timer.Elapsed.TotalSeconds -gt 30)
        $launch = [Math]::Round($timer.Elapsed.TotalMilliseconds,1)
        if (!$window) { throw "$($Artifact.Label) did not show the normal app HWND within 30 seconds." }
        Start-Sleep -Seconds $IdleSeconds
        $samples = @()
        for ($j=0;$j -lt 3;$j++) {
            $samples += Read-Memory $app.Id
            if ($j -lt 2) { Start-Sleep -Milliseconds 850 }
        }
        $expectedBrowser = $Artifact.Label -eq 'tauri'
        if ($expectedBrowser -and @($samples | Where-Object WebView2Processes -EQ 0).Count) {
            throw 'The Tauri idle tree did not include WebView2 in every sample; do not compare partial memory values.'
        }
        return [pscustomobject]@{
            Variant=$Artifact.Label; Trial=$Iteration; LaunchToVisibleHwndMs=$launch
            IdlePrivateBytes=Median @($samples | ForEach-Object PrivateBytes)
            IdleWorkingSetBytes=Median @($samples | ForEach-Object WorkingSetBytes)
            ProcessCountSamples=@($samples | ForEach-Object ProcessCount)
            WebView2ProcessCountSamples=@($samples | ForEach-Object WebView2Processes)
            MemorySamples=$samples
        }
    } finally {
        if ($app) {
            try { $descendants = @(Read-Tree $app.Id) } catch {}
            try { Stop-AppTree $app $descendants } finally { $app.Dispose() }
        }
    }
}

$oldHash = '244ec255940591d7382647551eca2a873e058fc99640cae6f3e29916d328266c'
$mcHash = 'c8db13ebeda31497f354c0e950809db0ae9b2a2a69b8afee68c128c37300c157'
$scratch = Join-Path $runner ('mdl-measure-' + [Guid]::NewGuid().ToString('N'))
$null = New-Item -ItemType Directory -Path $scratch
try {
    if (!$LegacyPortableZip) {
        $LegacyPortableZip = Join-Path $scratch 'MinioDropLink-v0.4.0-windows-x64.zip'
        Invoke-WebRequest -UseBasicParsing -TimeoutSec 50 -Uri 'https://github.com/nnnut-Zhou/minio-drop-link/releases/download/v0.4.0/MinioDropLink-v0.4.0-windows-x64.zip' -OutFile $LegacyPortableZip
    }
    $old = (Resolve-Path -LiteralPath $LegacyPortableZip).Path
    $new = (Resolve-Path -LiteralPath $NewPortableZip).Path
    if ((Sha $old) -ne $oldHash) { throw 'Historical v0.4.0 portable package differs from the pinned public release.' }
    $newHash = Sha $new
    if ($newHash -eq $oldHash -or (Get-Content -LiteralPath ($new+'.sha256') -Raw).Trim() -ne "$newHash  $([IO.Path]::GetFileName($new))") {
        throw 'New portable ZIP differs from its checksum or is the old build.'
    }
    $artifacts = @()
    foreach ($pair in @(@('winforms-0.4.0',$old),@('tauri',$new))) {
        $label,$file = $pair
        $folder = Join-Path $scratch $label
        Expand-Archive -LiteralPath $file -DestinationPath $folder
        $exe = Join-Path $folder 'MinioDropLink.exe'
        $mc = Join-Path $folder 'mc.exe'
        if ((Sha $mc) -ne $mcHash) { throw "$label lacks the exact same pinned mc.exe." }
        $version = [Diagnostics.FileVersionInfo]::GetVersionInfo($exe)
        $short = '{0}.{1}.{2}' -f $version.FileMajorPart,$version.FileMinorPart,$version.FileBuildPart
        if (($label -eq 'winforms-0.4.0' -and $short -ne '0.4.0') -or ($label -eq 'tauri' -and [Version]$short -le [Version]'0.4.0')) {
            throw "$label did not contain the expected Windows app version."
        }
        $artifacts += [pscustomobject]@{
            Label=$label; AppVersion=$short; Executable=$exe; AppExeBytes=(Get-Item -LiteralPath $exe).Length
            ZipName=[IO.Path]::GetFileName($file); ZipBytes=(Get-Item -LiteralPath $file).Length; ZipSha256=(Sha $file)
        }
    }
    $observations = @()
    for ($i=1;$i -le $Trials;$i++) {
        # Counterbalance order; do not reset system caches or power/network settings.
        $order = if ($i % 2) { @(0,1) } else { @(1,0) }
        foreach ($k in $order) {
            $observations += Measure-Case $artifacts[$k] $i $scratch
            Start-Sleep -Milliseconds 650
        }
    }
    $summary = foreach ($asset in $artifacts) {
        $runs = @($observations | Where-Object Variant -EQ $asset.Label)
        [pscustomobject]@{
            Variant=$asset.Label; AppVersion=$asset.AppVersion; Zip=$asset.ZipName; ZipBytes=$asset.ZipBytes; ZipSha256=$asset.ZipSha256
            AppExeBytes=$asset.AppExeBytes; MedianLaunchToVisibleHwndMs=Median @($runs | ForEach-Object LaunchToVisibleHwndMs)
            MedianIdlePrivateBytes=Median @($runs | ForEach-Object IdlePrivateBytes)
            MedianIdleWorkingSetBytes=Median @($runs | ForEach-Object IdleWorkingSetBytes)
        }
    }
    $report = [pscustomobject]@{
        Benchmark='Same Windows runner; fresh process and disposable profile per launch, ordinary OS file caches.'
        LaunchDefinition='Elapsed wall time from Process.Start to the first observed visible, unowned app HWND; not first paint.'
        IdleDefinition="First sample $IdleSeconds sec after observed HWND; median of 3 process-tree totals per trial, including WebView2. Working set can double count shared pages."
        TrialsPerVariant=$Trials; PinnedMcSha256=$mcHash; WindowsVersion=[Environment]::OSVersion.VersionString
        Limitations='Synthetic runner; not machine-cold startup, mixed-monitor/DPI, native artwork/blur, or background workload performance.'
        Summary=@($summary); Runs=$observations
    }
    $json = $report | ConvertTo-Json -Depth 8
    if ($reportPath) { $json | Set-Content -LiteralPath $reportPath -Encoding UTF8 }
    Write-Output $json
} finally {
    if (Test-Path -LiteralPath $scratch) { Remove-Item -LiteralPath $scratch -Recurse -Force -ErrorAction SilentlyContinue }
}
