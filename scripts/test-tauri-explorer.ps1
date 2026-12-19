# Synthetic Windows Shell dispatch fixture, independent of the product installer.
# Windows PowerShell 5.1, actual disposable GitHub runner only. No app/repository data.
[CmdletBinding()]
param([ValidatePattern('^--[a-zA-Z0-9][a-zA-Z0-9-]{0,32}$')][string]$DispatchFlag='--explorer-upload')
$ErrorActionPreference='Stop'
Set-StrictMode -Version Latest
if ($env:OS -ne 'Windows_NT' -or $env:GITHUB_ACTIONS -ne 'true' -or $env:RUNNER_ENVIRONMENT -ne 'github-hosted' -or
    $env:RUNNER_TEMP -notmatch '^[A-Za-z]:\\' -or
    [Threading.Thread]::CurrentThread.GetApartmentState() -ne [Threading.ApartmentState]::STA) {
    throw 'Use this synthetic Shell fixture only in STA Windows PowerShell on a disposable GitHub Actions runner.'
}
if ($PSVersionTable.PSEdition -ne 'Desktop') { throw 'Use Windows PowerShell, not PowerShell Core, to build the inert Windows fixture.' }
$temp=[IO.Path]::GetFullPath($env:RUNNER_TEMP)
$parent=Get-Item -LiteralPath $temp
if (!$parent.PSIsContainer -or ($parent.Attributes -band [IO.FileAttributes]::ReparsePoint)) { throw 'RUNNER_TEMP is not a real runner directory.' }
$id=[Guid]::NewGuid().ToString('N')
$run=Join-Path $temp ('mdl-explorer-qa-'+$id)
$ext='.mdlq'+$id.Substring(0,12)
$progId='MinioDropLink.CI.'+$id
$verb='MinioDropLinkCiUpload'+$id
$caption='MinioDropLink synthetic dispatch '+$id.Substring(0,8)
$extensionKey='Software\Classes\'+$ext
$classKey='Software\Classes\'+$progId
$receiver=Join-Path $run 'SyntheticReceiver.exe'
$signals=Join-Path $run 'signals'
$shell=$null
$ownsExt=$false
$ownsClass=$false
$ownsRun=$false

function Notify-SyntheticAssociation {
    if (!('MdlShellAssociationNotify' -as [type])) {
        Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
public static class MdlShellAssociationNotify {
    [DllImport("shell32.dll")] private static extern void SHChangeNotify(int eventId,uint flags,IntPtr p1,IntPtr p2);
    public static void Changed() { SHChangeNotify(0x08000000,0x1000,IntPtr.Zero,IntPtr.Zero); }
}
'@
    }
    [MdlShellAssociationNotify]::Changed() # SHCNE_ASSOCCHANGED | SHCNF_FLUSH, runner only
}
function Find-ExactSyntheticVerb($collection) {
    if ($null -eq $collection) { throw 'Shell returned no accessible verb collection.' }
    $match=$null
    for ($i=0;$i -lt $collection.Count;$i++) {
        $item=$collection.Item($i)
        if ($null -ne $item -and ([string]$item.Name).Replace('&','') -ceq $caption) {
            if ($null -ne $match) { throw 'The synthetic legacy verb appeared more than once.' }
            $match=$item
        }
    }
    if ($null -eq $match) { throw 'The precise synthetic verb is absent; no default verb was invoked.' }
    return $match
}
function Assert-ExactSyntheticSignals([string[]]$paths,[string]$stage) {
    $timer=[Diagnostics.Stopwatch]::StartNew()
    do {
        $hits=@(Get-ChildItem -LiteralPath $signals -Filter '*.hit' -File)
        if ($hits.Count -ge $paths.Count) { break }
        Start-Sleep -Milliseconds 125
    } while ($timer.Elapsed.TotalSeconds -lt 12)
    if($hits.Count -ne $paths.Count) { throw "Unexpected native dispatch count for $stage : $($hits.Count), expected $($paths.Count)." }
    # Briefly allow any duplicated launch to surface. File rename is atomic in this fixture.
    Start-Sleep -Milliseconds 350
    $hits=@(Get-ChildItem -LiteralPath $signals -Filter '*.hit' -File)
    if ($hits.Count -ne $paths.Count) { throw "Extra native dispatch for $stage." }
    $actual=[Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    foreach ($hit in $hits) {
        $lines=[IO.File]::ReadAllLines($hit.FullName,[Text.Encoding]::UTF8)
        if ($lines.Count -ne 3 -or $lines[0] -cne $DispatchFlag -or $lines[1] -cne '--' -or !$actual.Add($lines[2])) {
            throw "Bad, repeated or unquoted native arguments for $stage."
        }
    }
    if (!$actual.SetEquals([string[]]$paths)) { throw "Exact synthetic file paths did not reach the receiver for $stage." }
    foreach ($hit in $hits) { Remove-Item -LiteralPath $hit.FullName }
    Write-Output "PASS: $stage dispatched $($paths.Count) exact synthetic path(s) and the expected flag/option separator."
}

try {
    $null=New-Item -ItemType Directory -Path $run
    $ownsRun=$true
    foreach ($dir in @('single','selected','signals')) { $null=New-Item -ItemType Directory -Path (Join-Path $run $dir) }
    Add-Type -OutputAssembly $receiver -OutputType WindowsApplication -TypeDefinition @'
using System;
using System.IO;
using System.Text;
public static class MdlSyntheticExplorerReceiver {
    public static int Main(string[] args) {
        // Inert receiver: no network, UI, clipboard, configuration, file reads or upload.
        if(args.Length != 3 || !args[0].StartsWith("--",StringComparison.Ordinal) || args[1]!="--") return 2;
        var root=AppDomain.CurrentDomain.BaseDirectory.TrimEnd(Path.DirectorySeparatorChar);
        if(!Path.GetFileName(root).StartsWith("mdl-explorer-qa-",StringComparison.Ordinal)) return 3;
        var path=Path.GetFullPath(args[2]);
        var dir=Path.GetDirectoryName(path);
        if(!String.Equals(dir,Path.Combine(root,"single"),StringComparison.OrdinalIgnoreCase) &&
           !String.Equals(dir,Path.Combine(root,"selected"),StringComparison.OrdinalIgnoreCase)) return 4;
        if(!Path.GetFileName(path).StartsWith("CI ",StringComparison.Ordinal) || !File.Exists(path)) return 5;
        var staged=Path.Combine(root,"signals",Guid.NewGuid().ToString("N")+".tmp");
        File.WriteAllLines(staged,args,new UTF8Encoding(false));
        File.Move(staged,Path.ChangeExtension(staged,".hit"));
        return 0;
    }
}
'@
    # ASCII script source preserves exact CJK under Windows PowerShell's legacy file decoder.
    $cjk=-join [char[]]@(0x822A,0x62CD)
    $singlePath=Join-Path (Join-Path $run 'single') ('CI '+$cjk+' single file'+$ext)
    $selection=@((Join-Path (Join-Path $run 'selected') ('CI '+$cjk+' one'+$ext)),
                 (Join-Path (Join-Path $run 'selected') ('CI another file'+$ext)))
    foreach ($path in (@($singlePath)+$selection)) { [IO.File]::WriteAllText($path,'synthetic fixture') }
    $hkcu=[Microsoft.Win32.Registry]::CurrentUser
    foreach ($key in @($extensionKey,$classKey)) {
        $old=$hkcu.OpenSubKey($key)
        if ($null -ne $old) { $old.Dispose(); throw 'Synthetic Shell association unexpectedly already exists.' }
    }
    $k=$hkcu.CreateSubKey($extensionKey); $ownsExt=$true
    try {$k.SetValue('',$progId,[Microsoft.Win32.RegistryValueKind]::String)} finally {$k.Dispose()}
    $k=$hkcu.CreateSubKey($classKey); $ownsClass=$true
    try {$k.SetValue('','MinioDropLink synthetic CI fixture',[Microsoft.Win32.RegistryValueKind]::String)} finally {$k.Dispose()}
    $k=$hkcu.CreateSubKey($classKey+'\shell\'+$verb)
    try {
        $k.SetValue('',$caption,[Microsoft.Win32.RegistryValueKind]::String)
        $k.SetValue('MultiSelectModel','Document',[Microsoft.Win32.RegistryValueKind]::String)
    } finally {$k.Dispose()}
    $k=$hkcu.CreateSubKey($classKey+'\shell\'+$verb+'\command')
    try {$k.SetValue('',('"'+$receiver+'" '+$DispatchFlag+' -- "%1"'),[Microsoft.Win32.RegistryValueKind]::String)} finally {$k.Dispose()}
    Notify-SyntheticAssociation
    $shell=New-Object -ComObject Shell.Application
    $folder=$shell.NameSpace((Join-Path $run 'single'))
    if ($null -eq $folder) { throw 'Could not open the synthetic single-item Shell namespace.' }
    $file=$folder.ParseName([IO.Path]::GetFileName($singlePath))
    if ($null -eq $file -or !([string]$file.Path).Equals($singlePath,[StringComparison]::OrdinalIgnoreCase)) { throw 'Unexpected Shell single-item identity.' }
    $one=Find-ExactSyntheticVerb ($file.Verbs())
    $one.DoIt()
    Assert-ExactSyntheticSignals @($singlePath) 'Shell FolderItemVerb.DoIt'

    $folder=$shell.NameSpace((Join-Path $run 'selected'))
    if ($null -eq $folder) { throw 'Could not open the synthetic multi-item Shell namespace.' }
    $items=$folder.Items() # This dedicated folder has exactly the two synthetic items, no other inputs.
    if ($null -eq $items -or $items.Count -ne $selection.Count) { throw 'Unexpected Shell multi-item collection.' }
    $seen=[Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    for ($i=0;$i -lt $items.Count;$i++) { $null=$seen.Add([string]$items.Item($i).Path) }
    if (!$seen.SetEquals([string[]]$selection)) { throw 'Refusing to invoke a verb on any non-fixture Shell item.' }
    $multiple=Find-ExactSyntheticVerb $items.Verbs
    # Invoke one collection operation, not an InvokeVerb loop over two single selections.
    $items.InvokeVerbEx([string]$multiple.Name,'')
    Assert-ExactSyntheticSignals $selection 'Shell FolderItems3.InvokeVerbEx (Document)'
    Write-Output 'LIMIT: this verifies real Windows Shell argument dispatch to an inert fixture, not the product registry, app IPC or visible Explorer right-click click/placement.'
} finally {
    if ($null -ne $shell) {
        try { $null=[Runtime.InteropServices.Marshal]::FinalReleaseComObject($shell) }
        catch { Write-Warning 'Could not explicitly release the synthetic Shell COM object.' }
    }
    # Nested finally ensures one cleanup error never skips the other disposable resources.
    try {
        try { if ($ownsClass) { [Microsoft.Win32.Registry]::CurrentUser.DeleteSubKeyTree($classKey,$false) } }
        finally { if ($ownsExt) { [Microsoft.Win32.Registry]::CurrentUser.DeleteSubKeyTree($extensionKey,$false) } }
        if ($ownsClass -or $ownsExt) { Notify-SyntheticAssociation }
    } finally {
        if ($ownsRun -and (Test-Path -LiteralPath $run -PathType Container)) { Remove-Item -LiteralPath $run -Recurse -Force }
    }
}
