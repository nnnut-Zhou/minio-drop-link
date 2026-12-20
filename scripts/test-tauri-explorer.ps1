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
function Invoke-ExactClassicSelection([string]$folder,[string[]]$paths) {
    if (!('MdlNativeClassicSelection' -as [type])) {
        Add-Type -TypeDefinition @'
using System;
using System.IO;
using System.Text;
using System.Runtime.InteropServices;

public static class MdlNativeClassicSelection {
    [ComImport,Guid("000214E6-0000-0000-C000-000000000046"),InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    private interface IShellFolder {
        [PreserveSig] int ParseDisplayName(IntPtr hwnd,IntPtr bind,[MarshalAs(UnmanagedType.LPWStr)] string name,
            IntPtr eaten,out IntPtr pidl,IntPtr attrs);
        // Unused entries preserve the actual IShellFolder vtable slots.
        [PreserveSig] int EnumObjects(IntPtr hwnd,uint flags,out IntPtr items);
        [PreserveSig] int BindToObject(IntPtr pidl,IntPtr bind,ref Guid iid,out IntPtr result);
        [PreserveSig] int BindToStorage(IntPtr pidl,IntPtr bind,ref Guid iid,out IntPtr result);
        [PreserveSig] int CompareIDs(IntPtr lparam,IntPtr a,IntPtr b);
        [PreserveSig] int CreateViewObject(IntPtr hwnd,ref Guid iid,out IntPtr result);
        [PreserveSig] int GetAttributesOf(uint count,IntPtr pidls,ref uint flags);
        [PreserveSig] int GetUIObjectOf(IntPtr hwnd,uint count,
            [MarshalAs(UnmanagedType.LPArray,SizeParamIndex=1)] IntPtr[] pidls,
            ref Guid iid,IntPtr reserved,[MarshalAs(UnmanagedType.Interface)] out IContextMenu result);
    }
    [ComImport,Guid("000214E4-0000-0000-C000-000000000046"),InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    private interface IContextMenu {
        [PreserveSig] int QueryContextMenu(IntPtr menu,uint index,uint first,uint last,uint flags);
        [PreserveSig] int InvokeCommand(ref InvokeInfo info);
        [PreserveSig] int GetCommandString(UIntPtr command,uint mode,IntPtr reserved,IntPtr buffer,uint max);
    }
    [StructLayout(LayoutKind.Sequential)] private struct POINT { public int X,Y; }
    [StructLayout(LayoutKind.Sequential)] private struct InvokeInfo {
        public uint cbSize,fMask;
        public IntPtr hwnd,lpVerb,lpParameters,lpDirectory;
        public int nShow;
        public uint dwHotKey;
        public IntPtr hIcon,lpTitle,lpVerbW,lpParametersW,lpDirectoryW,lpTitleW;
        public POINT ptInvoke;
    }
    [DllImport("shell32.dll",CharSet=CharSet.Unicode,ExactSpelling=true)]
    private static extern int SHParseDisplayName(string name,IntPtr bind,out IntPtr pidl,uint mask,IntPtr attrs);
    [DllImport("shell32.dll",ExactSpelling=true)]
    private static extern int SHBindToObject(IntPtr parent,IntPtr pidl,IntPtr bind,ref Guid iid,
        [MarshalAs(UnmanagedType.Interface)] out IShellFolder result);
    [DllImport("user32.dll")] private static extern IntPtr CreatePopupMenu();
    [DllImport("user32.dll")] private static extern bool DestroyMenu(IntPtr menu);
    [DllImport("user32.dll")] private static extern int GetMenuItemCount(IntPtr menu);
    [DllImport("user32.dll")] private static extern uint GetMenuItemID(IntPtr menu,int position);
    [DllImport("user32.dll",CharSet=CharSet.Unicode,ExactSpelling=true)]
    private static extern int GetMenuStringW(IntPtr menu,uint command,StringBuilder text,int maximum,uint flags);
    private static void Require(int hr,string step) {
        if(hr<0) throw new InvalidOperationException(step+" HRESULT=0x"+unchecked((uint)hr).ToString("X8"));
    }
    public static string Invoke(string folderPath,string[] selected,string canonical,string fixtureCaption) {
        if(selected.Length!=2 || !canonical.StartsWith("MinioDropLinkCiUpload",StringComparison.Ordinal) ||
            !fixtureCaption.StartsWith("MinioDropLink synthetic dispatch ",StringComparison.Ordinal))
            throw new InvalidOperationException("Refusing to dispatch outside the synthetic selection.");
        string folder=Path.GetFullPath(folderPath);
        if(Path.GetFileName(folder)!="selected" || !Path.GetFileName(Path.GetDirectoryName(folder)).StartsWith("mdl-explorer-qa-",StringComparison.Ordinal) ||
            String.Equals(selected[0],selected[1],StringComparison.OrdinalIgnoreCase))
            throw new InvalidOperationException("Unexpected synthetic selection folder or duplicate input.");
        IntPtr absolute=IntPtr.Zero, menu=IntPtr.Zero, buffer=IntPtr.Zero;
        var child=new IntPtr[selected.Length];
        IShellFolder shellFolder=null;
        IContextMenu context=null;
        try {
            Require(SHParseDisplayName(folder,IntPtr.Zero,out absolute,0,IntPtr.Zero),"parse fixture folder");
            Guid shellId=typeof(IShellFolder).GUID;
            Require(SHBindToObject(IntPtr.Zero,absolute,IntPtr.Zero,ref shellId,out shellFolder),"bind fixture folder");
            for(int i=0;i<selected.Length;i++) {
                string path=Path.GetFullPath(selected[i]);
                if(!String.Equals(Path.GetDirectoryName(path),folder,StringComparison.OrdinalIgnoreCase) ||
                    !Path.GetFileName(path).StartsWith("CI ",StringComparison.Ordinal) || !File.Exists(path))
                    throw new InvalidOperationException("Unexpected file in native synthetic selection.");
                Require(shellFolder.ParseDisplayName(IntPtr.Zero,IntPtr.Zero,Path.GetFileName(path),IntPtr.Zero,
                    out child[i],IntPtr.Zero),"parse relative fixture item");
            }
            Guid menuId=typeof(IContextMenu).GUID;
            Require(shellFolder.GetUIObjectOf(IntPtr.Zero,(uint)child.Length,child,ref menuId,IntPtr.Zero,out context),
                    "build one native context for both fixture items");
            menu=CreatePopupMenu();
            if(menu==IntPtr.Zero) throw new InvalidOperationException("Could not allocate native classic context menu.");
            const uint first=1,last=0x7fff;
            int queried=context.QueryContextMenu(menu,0,first,last,0); // CMF_NORMAL, not a popup display
            Require(queried,"query native classic context menu");
            if((queried&0xffff)==0) throw new InvalidOperationException("Native classic context exposed no command IDs.");
            buffer=Marshal.AllocCoTaskMem(1024);
            uint found=0;
            string method=null;
            for(int i=0;i<GetMenuItemCount(menu);i++) {
                uint id=GetMenuItemID(menu,i);
                if(id<first || id>last) continue; // excludes separators/submenus
                Marshal.WriteInt16(buffer,0);
                int hr=context.GetCommandString(new UIntPtr(id-first),4,IntPtr.Zero,buffer,512); // GCS_VERBW
                bool canonicalMatch=hr>=0 && String.Equals(Marshal.PtrToStringUni(buffer),canonical,StringComparison.OrdinalIgnoreCase);
                var title=new StringBuilder(512);
                // Some default provider entries omit GCS_VERBW. The generated nonlocalized
                // QA caption identifies only our own menu item, never a default or product verb.
                bool captionMatch=GetMenuStringW(menu,id,title,title.Capacity,0)>0 &&
                    String.Equals(title.ToString().Replace("&",""),fixtureCaption,StringComparison.Ordinal);
                if(!canonicalMatch && !captionMatch) continue;
                if(found!=0) throw new InvalidOperationException("The synthetic classic verb was ambiguous.");
                found=id;
                method=canonicalMatch?"canonical verb":"unique synthetic caption";
            }
            if(found==0) throw new InvalidOperationException("Native classic context lacks the exact synthetic verb for this selection.");
            // Use the native menu command offset, exactly as a classic menu click would.
            // A canonical name (or owned QA caption) identified the entry; never invoke a localized string.
            var invoke=new InvokeInfo { cbSize=(uint)Marshal.SizeOf(typeof(InvokeInfo)),fMask=0x4400,
                lpVerb=new IntPtr((long)(found-first)),lpVerbW=new IntPtr((long)(found-first)),nShow=1 };
            Require(context.InvokeCommand(ref invoke),"invoke native multi-item classic command");
            return method;
        } finally {
            if(buffer!=IntPtr.Zero) Marshal.FreeCoTaskMem(buffer);
            if(menu!=IntPtr.Zero) DestroyMenu(menu);
            if(context!=null) Marshal.FinalReleaseComObject(context);
            if(shellFolder!=null) Marshal.FinalReleaseComObject(shellFolder);
            foreach(IntPtr item in child) if(item!=IntPtr.Zero) Marshal.FreeCoTaskMem(item);
            if(absolute!=IntPtr.Zero) Marshal.FreeCoTaskMem(absolute);
        }
    }
}
'@
    }
    [MdlNativeClassicSelection]::Invoke($folder,$paths,$verb,$caption)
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
    $rejects=@(Get-ChildItem -LiteralPath $signals -Filter '*.reject' -File)
    if($hits.Count -ne $paths.Count -or $rejects.Count) {
        $shapes=@(foreach ($reject in $rejects) {
            $shape=[IO.File]::ReadAllText($reject.FullName)
            if ($shape -match '^(argc|flag|path|file)=[0-9]{1,4}$') { $shape }
        })
        throw "Unexpected native dispatch count for $stage : $($hits.Count), expected $($paths.Count); receiver rejection shapes: $($shapes -join ', ')."
    }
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
    private static int Reject(string root,string reason,int argc) {
        var staged=Path.Combine(root,"signals",Guid.NewGuid().ToString("N")+".tmp");
        File.WriteAllText(staged,reason+"="+argc,new UTF8Encoding(false));
        File.Move(staged,Path.ChangeExtension(staged,".reject"));
        return 2;
    }
    public static int Main(string[] args) {
        // Inert receiver: no network, UI, clipboard, configuration, file reads or upload.
        var root=AppDomain.CurrentDomain.BaseDirectory.TrimEnd(Path.DirectorySeparatorChar);
        if(!Path.GetFileName(root).StartsWith("mdl-explorer-qa-",StringComparison.Ordinal)) return 3;
        if(args.Length!=3) return Reject(root,"argc",args.Length);
        if(!args[0].StartsWith("--",StringComparison.Ordinal) || args[1]!="--") return Reject(root,"flag",args.Length);
        string path;
        try { path=Path.GetFullPath(args[2]); }
        catch { return Reject(root,"path",args.Length); }
        var dir=Path.GetDirectoryName(path);
        if(!String.Equals(dir,Path.Combine(root,"single"),StringComparison.OrdinalIgnoreCase) &&
           !String.Equals(dir,Path.Combine(root,"selected"),StringComparison.OrdinalIgnoreCase)) return Reject(root,"path",args.Length);
        if(!Path.GetFileName(path).StartsWith("CI ",StringComparison.Ordinal) || !File.Exists(path)) return Reject(root,"file",args.Length);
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
    # One classic native menu command on both items, not a loop of single-file invocations.
    $foundBy=Invoke-ExactClassicSelection (Join-Path $run 'selected') $selection
    Write-Output "Native classic selection resolved exact owned command by $foundBy."
    Assert-ExactSyntheticSignals $selection 'Shell IContextMenu.InvokeCommand (Document)'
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
