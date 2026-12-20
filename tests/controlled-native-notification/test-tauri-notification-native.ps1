# Real installed app, background, real Explorer IPC, actual Windows shell observation.
[CmdletBinding()]
param(
    [Parameter(Mandatory=$true)][string]$Installer,
    [Parameter(Mandatory=$true)][string]$Work,
    [Parameter(Mandatory=$true)][string]$Output,
    [Parameter(Mandatory=$true)][int]$UploadPort,
    [Parameter(Mandatory=$true)][int]$SignPort,
    [switch]$RequireBanner
)
Set-StrictMode -Version Latest
$ErrorActionPreference='Stop'
if ($env:OS -ne 'Windows_NT' -or $env:GITHUB_ACTIONS -ne 'true' -or $env:RUNNER_ENVIRONMENT -ne 'github-hosted' -or
    $PSVersionTable.PSEdition -ne 'Desktop' -or [Threading.Thread]::CurrentThread.GetApartmentState() -ne 'STA') {
    throw 'Disposable GitHub-hosted Windows STA desktop required.'
}
$root=(Get-Item -LiteralPath $env:RUNNER_TEMP).FullName.TrimEnd('\')+'\'
foreach($p in @($Work,$Output)) {
    $item=Get-Item -LiteralPath $p
    if (!$item.PSIsContainer -or ($item.Attributes -band [IO.FileAttributes]::ReparsePoint) -or
        !$item.FullName.StartsWith($root,[StringComparison]::OrdinalIgnoreCase)) { throw 'Unsafe fixture directory.' }
}
if ($UploadPort -eq $SignPort -or $UploadPort -lt 1024 -or $SignPort -lt 1024 -or $UploadPort -gt 65535 -or $SignPort -gt 65535) {
    throw 'Two separate loopback listener ports required.'
}
$Installer=(Resolve-Path -LiteralPath $Installer).ProviderPath
$sum=(Get-FileHash -LiteralPath $Installer -Algorithm SHA256).Hash.ToLowerInvariant()
if ((Get-Content -LiteralPath ($Installer+'.sha256') -Raw).Trim() -cne ($sum+'  '+[IO.Path]::GetFileName($Installer))) {
    throw 'Official installer does not match the supplied package checksum.'
}
$owner=$null;$senders=@();$installed=$false
$script:fixtureStage='bootstrap'
function Set-FixtureStage([string]$Name) {
    $script:fixtureStage=$Name
    Write-Host "[native-toast-fixture] stage=$Name"
    @{Stage=$Name;Outcome='running'}|ConvertTo-Json -Compress|Set-Content -LiteralPath (Join-Path $Output 'fixture-stage.json') -Encoding UTF8
}
try {
Set-FixtureStage 'bootstrap'
Add-Type -AssemblyName System.Security,System.Drawing,System.Windows.Forms,UIAutomationClient,UIAutomationTypes
Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
using System.Text;
public static class MdlToastQa {
  [ComImport, Guid("00021401-0000-0000-C000-000000000046")] private class ShellLink {}
  [StructLayout(LayoutKind.Sequential)] private struct PropertyKey { public Guid FormatId; public uint PropertyId; }
  // Windows x64 and ARM64 PROPVARIANT: 8-byte header, 16-byte payload.
  [StructLayout(LayoutKind.Explicit, Size=24)] private struct PropertyValue {
    [FieldOffset(0)] public ushort Type;
    [FieldOffset(8)] public IntPtr Text;
  }
  [ComImport, Guid("886D8EEB-8CF2-4446-8D02-CDBA1DBDCF99"),
    InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
  private interface IPropertyStore {
    [PreserveSig] int GetCount(out uint count);
    [PreserveSig] int GetAt(uint index,out PropertyKey key);
    [PreserveSig] int GetValue(ref PropertyKey key,out PropertyValue value);
  }
  [DllImport("ole32.dll")] private static extern int PropVariantClear(ref PropertyValue value);
  public static string ShortcutAppId(string path) {
    if(!Environment.Is64BitProcess)throw new PlatformNotSupportedException("Require the native 64-bit runner PowerShell.");
    var shell=(object)new ShellLink();
    try {
      ((System.Runtime.InteropServices.ComTypes.IPersistFile)shell).Load(path,0);
      var key=new PropertyKey{FormatId=new Guid("9F4C2855-9F79-4B39-A8D0-E1D42DE1D5F3"),PropertyId=5};
      var store=(IPropertyStore)shell;
      PropertyValue value;
      var hr=store.GetValue(ref key,out value);
      try {
        if(hr<0)Marshal.ThrowExceptionForHR(hr);
        if(value.Text==IntPtr.Zero)return "";
        if(value.Type==31)return Marshal.PtrToStringUni(value.Text);
        if(value.Type==8)return Marshal.PtrToStringBSTR(value.Text);
        return "";
      } finally {PropVariantClear(ref value);}
    } finally {Marshal.FinalReleaseComObject(shell);}
  }
  private delegate bool Visit(IntPtr hwnd,IntPtr unused);
  [DllImport("user32.dll")] private static extern bool EnumWindows(Visit v,IntPtr l);
  [DllImport("user32.dll")] private static extern uint GetWindowThreadProcessId(IntPtr h,out uint pid);
  [DllImport("user32.dll")] private static extern bool IsWindowVisible(IntPtr h);
  [DllImport("user32.dll",CharSet=CharSet.Unicode)] private static extern int GetWindowText(IntPtr h,StringBuilder text,int cap);
  [DllImport("user32.dll",CharSet=CharSet.Unicode)] public static extern IntPtr FindWindow(string cls,string title);
  [DllImport("kernel32.dll")] public static extern uint WTSGetActiveConsoleSessionId();
  [DllImport("user32.dll")] private static extern IntPtr GetThreadDesktop(uint tid);
  [DllImport("kernel32.dll")] private static extern uint GetCurrentThreadId();
  [DllImport("user32.dll",CharSet=CharSet.Unicode)] private static extern bool GetUserObjectInformation(IntPtr h,int index,StringBuilder value,int cap,out int size);
  [DllImport("user32.dll",CharSet=CharSet.Unicode)] public static extern bool PostMessage(IntPtr h,uint msg,IntPtr w,IntPtr l);
  [DllImport("user32.dll")] public static extern uint GetClipboardSequenceNumber();
  [DllImport("user32.dll")] public static extern IntPtr SetThreadDpiAwarenessContext(IntPtr context);
  public static string Desktop() {
    int needed; var name=new StringBuilder(128);
    return GetUserObjectInformation(GetThreadDesktop(GetCurrentThreadId()),2,name,256,out needed)?name.ToString():"";
  }
  public static IntPtr VisibleApp(int pid) {
    IntPtr found=IntPtr.Zero;
    EnumWindows(delegate(IntPtr h,IntPtr l) {
      uint actual; GetWindowThreadProcessId(h,out actual);
      if (actual!=(uint)pid||!IsWindowVisible(h))return true;
      var title=new StringBuilder(100);GetWindowText(h,title,100);
      if(title.ToString()!="MinioDropLink")return true;
      found=h;return false;
    },IntPtr.Zero);
    return found;
  }
}
'@
$session=[Diagnostics.Process]::GetCurrentProcess().SessionId
if ($session -ne [MdlToastQa]::WTSGetActiveConsoleSessionId() -or [MdlToastQa]::Desktop() -cne 'Default' -or
    [MdlToastQa]::FindWindow('Shell_TrayWnd',$null) -eq [IntPtr]::Zero) {
    throw 'No active native Explorer desktop for a banner test.'
}
$null=[MdlToastQa]::SetThreadDpiAwarenessContext([IntPtr](-4))
$marker='HKCU:\Software\MinioDropLink'
$uninstallKey='HKCU:\Software\Microsoft\Windows\CurrentVersion\Uninstall\{E084215C-7B2B-4681-9D43-EA36D19456F1}_is1'
$verb='HKCU:\Software\Classes\*\shell\MinioDropLink.Upload'
$runKey='HKCU:\Software\Microsoft\Windows\CurrentVersion\Run'
$shortcut=Join-Path ([Environment]::GetFolderPath('Programs')) 'MinioDropLink.lnk'
$priorRun=Get-ItemProperty -LiteralPath $runKey -Name 'MinioDropLink' -ErrorAction SilentlyContinue
if ((Test-Path -LiteralPath $marker) -or (Test-Path -LiteralPath $uninstallKey) -or (Test-Path -LiteralPath $verb) -or
    (Test-Path -LiteralPath $shortcut) -or $null -ne $priorRun -or @(Get-Process -Name MinioDropLink -ErrorAction SilentlyContinue).Count) {
    throw 'This disposable runner must not have an existing MinioDropLink registration or process.'
}
$dest=Join-Path $Work 'installed app'
$exe=Join-Path $dest 'MinioDropLink.exe'
$mc=Join-Path $dest 'mc.exe'
$isolated=Join-Path $Work 'LocalAppData'
$profileDir=Join-Path $isolated 'MinioDropLink'
$history=Join-Path $profileDir 'history-v1'
$templates=Join-Path $profileDir 'templates.dat'
$utf8=[Text.UTF8Encoding]::new($false,$true)
$aumid='com.nnnut-zhou.minio-drop-link'
function Chars([int[]]$Codes) { return -join ([char[]]$Codes) }
$title=Chars @(0x4e0a,0x4f20,0x5b8c,0x6210)
$body=Chars @(0x32,0x20,0x4e2a,0x94fe,0x63a5,0x5df2,0x5c31,0x7eea)
$bodyOne='1'+$body.Substring(1)
$settle=[Diagnostics.Stopwatch]::new()
$ntype=$null

function Wait-Fact([scriptblock]$Check,[string]$Description,[int]$Seconds=15) {
    $time=[Diagnostics.Stopwatch]::StartNew()
    while ($time.Elapsed.TotalSeconds -lt $Seconds) {
        $got=& $Check
        if ($got) {return $got}
        Start-Sleep -Milliseconds 100
    }
    throw "Timed out: $Description"
}
function Run-Exact([string]$Program,[string[]]$Arguments,[int]$Seconds=55) {
    $p=Start-Process -FilePath $Program -ArgumentList $Arguments -PassThru
    try {
       if (!$p.WaitForExit($Seconds*1000)) {$p.Kill(); throw 'Scoped setup/uninstall timed out.'}
       if ($p.ExitCode -ne 0) {throw "Scoped setup/uninstall exit code $($p.ExitCode)."}
    } finally {$p.Dispose()}
}
function Start-Owned([string]$Arguments='') {
    $psi=[Diagnostics.ProcessStartInfo]::new()
    $psi.FileName=$exe;$psi.Arguments=$Arguments;$psi.WorkingDirectory=$dest;$psi.UseShellExecute=$false
    $psi.EnvironmentVariables['LOCALAPPDATA']=$isolated
    $psi.EnvironmentVariables['WEBVIEW2_USER_DATA_FOLDER']=Join-Path $Work 'webview'
    $psi.EnvironmentVariables.Remove('MINIODROPLINK_UPGRADE_QA')
    $psi.EnvironmentVariables.Remove('WEBVIEW2_ADDITIONAL_BROWSER_ARGUMENTS')
    return [Diagnostics.Process]::Start($psi)
}
function Get-MatchingHistory {
    if($null -eq $ntype){throw 'WinRT notifications type is unavailable.'}
    $historyReader=$ntype::History
    if($null -eq $historyReader){throw 'WinRT returned no toast history object.'}
    foreach ($t in $historyReader.GetHistory($aumid)) {
        $strings=@($t.Content.SelectNodes('//binding/text') | ForEach-Object {$_.InnerText})
        if ($strings -ccontains $title -and $strings -ccontains $body) {'two'}
        elseif($strings -ccontains $title -and $strings -ccontains $bodyOne){'one'}
    }
}
function Find-VisibleShellPair {
    # Never open Action Center. Enumerate native shell UIA, not the application document.
    $uiRoot=[Windows.Automation.AutomationElement]::RootElement
    if($null -eq $uiRoot){return}
    $allow=@(Get-Process -Name explorer,ShellExperienceHost,ShellHost,StartMenuExperienceHost -ErrorAction SilentlyContinue |
        Where-Object SessionId -eq $session | ForEach-Object Id)
    $condTitle=[Windows.Automation.PropertyCondition]::new([Windows.Automation.AutomationElement]::NameProperty,$title)
    $condBody=[Windows.Automation.PropertyCondition]::new([Windows.Automation.AutomationElement]::NameProperty,$body)
    $shellRoots=$uiRoot.FindAll([Windows.Automation.TreeScope]::Children,[Windows.Automation.Condition]::TrueCondition)
    foreach($hostRoot in $shellRoots) {
        try {
            if ($allow -notcontains $hostRoot.Current.ProcessId -or
                $hostRoot.Current.AutomationId -match '(?i)notification.?center' -or
                $hostRoot.Current.Name -match '(?i)^notification center$') {continue}
            $heads=$hostRoot.FindAll([Windows.Automation.TreeScope]::Descendants,$condTitle)
            foreach($head in $heads) {
                if ($head.Current.IsOffscreen) {continue}
                $parent=$head
                for($level=0;$level -lt 5;$level++) {
                    $parent=[Windows.Automation.TreeWalker]::RawViewWalker.GetParent($parent)
                    if ($null -eq $parent -or $parent.Current.AutomationId -match '(?i)notification.?center') {break}
                    $heading=$head.Current.BoundingRectangle
                    $box=$parent.Current.BoundingRectangle
                    if ($box.Width -gt 620 -or $box.Height -gt 280) {break}
                    $text=$parent.FindFirst([Windows.Automation.TreeScope]::Descendants,$condBody)
                    if ($null -eq $text -or $text.Current.IsOffscreen) {continue}
                    $line=$text.Current.BoundingRectangle
                    if ($heading.Width -le 0 -or $line.Width -le 0) {continue}
                    if ($box.Width -lt 100 -or $box.Height -lt 50) {continue}
                    $words=[Windows.Rect]::Union($heading,$line)
                    $words.Inflate(12,12)
                    $words.Intersect($box)
                    return [pscustomobject]@{Box=$words;ShellPid=$hostRoot.Current.ProcessId}
                }
            }
        } catch [Windows.Automation.ElementNotAvailableException],[System.Runtime.InteropServices.COMException] { }
    }
}
function Save-Crop($match) {
    $rect=$match.Box
    $bounds=[Windows.Forms.SystemInformation]::VirtualScreen
    $l=[Math]::Max($bounds.Left,[Math]::Floor($rect.Left));$t=[Math]::Max($bounds.Top,[Math]::Floor($rect.Top))
    $r=[Math]::Min($bounds.Right,[Math]::Ceiling($rect.Right));$b=[Math]::Min($bounds.Bottom,[Math]::Ceiling($rect.Bottom))
    if ($r-$l -lt 95 -or $b-$t -lt 45) {return $false}
    $bitmap=[Drawing.Bitmap]::new([int]($r-$l),[int]($b-$t))
    try{
        $g=[Drawing.Graphics]::FromImage($bitmap)
        try{$g.CopyFromScreen([int]$l,[int]$t,0,0,$bitmap.Size)}finally{$g.Dispose()}
        $bitmap.Save((Join-Path $Output 'native-toast-crop.png'),[Drawing.Imaging.ImageFormat]::Png)
        return $true
    } finally {$bitmap.Dispose()}
}
    Set-FixtureStage 'install'
    Run-Exact $Installer @('/SP-','/VERYSILENT','/SUPPRESSMSGBOXES','/NORESTART','/MERGETASKS=!desktopicon',('/DIR="'+$dest+'"'))
    $installed=$true
    Set-FixtureStage 'verify-install-and-explorer-registration'
    if (!(Test-Path -LiteralPath $exe) -or !(Test-Path -LiteralPath $shortcut) -or
        (Get-ItemPropertyValue -LiteralPath $marker -Name InstalledExe) -ine $exe -or
        (Get-FileHash -LiteralPath $mc -Algorithm SHA256).Hash.ToLowerInvariant() -cne 'c8db13ebeda31497f354c0e950809db0ae9b2a2a69b8afee68c128c37300c157') {
        throw 'Exact per-user app installation or pinned mc proof missing.'
    }
    $reg=[Microsoft.Win32.Registry]::CurrentUser.OpenSubKey('Software\Classes\*\shell\MinioDropLink.Upload\command')
    if($null -eq $reg){throw 'Installed Explorer command is missing.'}
    try {
        $verbCommand=$reg.GetValue('', $null, [Microsoft.Win32.RegistryValueOptions]::DoNotExpandEnvironmentNames)
        if ($verbCommand -cne ('"'+$exe+'" --explorer-upload -- "%1"')) {throw 'Registered Explorer command did not match the path tested.'}
    } finally {$reg.Dispose()}
    # Read the exact installed .lnk property directly. Shell.Application
    # Namespace/ParseName can return null (the old script chained both).
    Set-FixtureStage 'read-start-menu-aumid'
    $shortcutAumid=[MdlToastQa]::ShortcutAppId($shortcut)
    if($shortcutAumid -cne $aumid){throw 'Installed Start Menu shortcut has a missing or different notification AUMID.'}
    Set-FixtureStage 'winrt-baseline'
    $setting='Unavailable'
    $baseline=@();$historyAvailable=$true
    try{
        $ntype=[Windows.UI.Notifications.ToastNotificationManager,Windows.UI.Notifications,ContentType=WindowsRuntime]
        $notifier=$ntype::CreateToastNotifier($aumid)
        if($null -ne $notifier) {
            $nativeSetting=$notifier.Setting
            if($null -ne $nativeSetting){$setting=[string]$nativeSetting}
        }
    }catch { Write-Warning 'PowerShell WinRT notifier setting was unavailable; continuing with observed shell evidence only.' }
    try{$baseline=@(Get-MatchingHistory)}catch{$historyAvailable=$false}
    if ($baseline.Count -gt 0 -or (Find-VisibleShellPair)) {throw 'Pre-existing matching Windows notification would confound proof.'}
    Set-FixtureStage 'seed-synthetic-template'
    $null=New-Item -ItemType Directory -Path $profileDir -Force
    $id='11111111111111111111111111111111'
    $fixture=@{Version=1;SelectedTemplate='Synthetic';ExplorerDefaultTemplateId=$id;CloseBehavior=2;Theme=1;Templates=@(
        @{Name='Synthetic';TemplateId=$id;Profile=@{Upload="http://127.0.0.1:$UploadPort";Download="http://127.0.0.1:$SignPort";
            Access='fixture-local-access';Secret='fixture-local-secret';Bucket='notify-fixture';Prefix='toast-test';Expiry=$null}}
    )}
    $clear=$utf8.GetBytes(($fixture|ConvertTo-Json -Depth 8 -Compress))
    try {
        $cipher=[Security.Cryptography.ProtectedData]::Protect($clear,$null,[Security.Cryptography.DataProtectionScope]::CurrentUser)
        [IO.File]::WriteAllBytes($templates,$cipher)
    } finally {[Array]::Clear($clear,0,$clear.Length)}
    Set-FixtureStage 'start-installed-owner'
    $owner=Start-Owned
    if($null -eq $owner){throw 'Installed owner Process.Start returned null.'}
    $window=Wait-Fact {[MdlToastQa]::VisibleApp($owner.Id) | Where-Object {$_ -ne [IntPtr]::Zero}} 'installed app visible'
    $null=Wait-Fact {Get-CimInstance Win32_Process -Filter "ParentProcessId=$($owner.Id) AND Name='msedgewebview2.exe'"} 'real app WebView2 construction'
    Set-FixtureStage 'hide-to-tray'
    if (![MdlToastQa]::PostMessage($window,0x0010,[IntPtr]::Zero,[IntPtr]::Zero)) {throw 'Cannot tell the installed app to close to tray.'}
    $null=Wait-Fact {!$owner.HasExited -and [MdlToastQa]::VisibleApp($owner.Id) -eq [IntPtr]::Zero} 'hidden live tray process'
    $clipboard=[MdlToastQa]::GetClipboardSequenceNumber()
    foreach($name in @('synthetic first.bin','synthetic second.bin')) {
        if ($senders.Count -eq 0){Set-FixtureStage 'first-explorer-forward'}
        if ($senders.Count -eq 1) {
            Set-FixtureStage 'await-first-upload-start'

            $null=Wait-Fact {Test-Path -LiteralPath (Join-Path $Work 'first-upload-received')} 'first real mc upload paused'
            $held=@(Get-CimInstance Win32_Process -Filter "ParentProcessId=$($owner.Id) AND Name='mc.exe'")
            if ($held.Count -ne 1 -or $held[0].ExecutablePath -ine $mc) {throw 'The first loopback upload is not a pinned child of the installed owner.'}
        }
        if ($senders.Count -eq 1){Set-FixtureStage 'second-explorer-forward'}
        $arg='--explorer-upload -- "'+(Join-Path $Work $name)+'"'
        $proc=Start-Owned $arg
        if($null -eq $proc){throw 'Explorer sender Process.Start returned null.'}
        $senders+=@($proc)
        if (!$proc.WaitForExit(8000) -or $proc.ExitCode -ne 0) {throw 'Explorer forward was not accepted by the foreground-independent owner.'}
    }
    # IPC ACK precedes its bounded coalescing window. Keep the first PUT open
    # until the second forward has been delivered and that window has elapsed.
    Start-Sleep -Milliseconds 1150
    [IO.File]::WriteAllBytes((Join-Path $Work 'release-first-upload'),[byte[]]@())
    Set-FixtureStage 'await-upload-drain-and-notification'
    $settle.Start()
    $banner=$false;$crop=$false;$hist=@();$archived=0
    while($settle.Elapsed.TotalSeconds -lt 32) {
        if($owner.HasExited){throw 'Tray owner unexpectedly exited before completion.'}
        if([MdlToastQa]::VisibleApp($owner.Id) -ne [IntPtr]::Zero){throw 'Background upload or notification restored the app.'}
        if (!$banner) {
            $found=Find-VisibleShellPair
            if($found){$banner=$true;$crop=Save-Crop $found}
        }
        if ($historyAvailable) {
            try{$hist=@(Get-MatchingHistory)}catch{$historyAvailable=$false}
        }
        if(Test-Path -LiteralPath $history){$archived=@(Get-ChildItem -LiteralPath $history -File -Filter '*.dat').Count}
        if($archived -eq 2 -and $banner -and (!$historyAvailable -or $hist.Count -gt 0)){break}
        if($archived -eq 2 -and !$banner -and $hist.Count -gt 0 -and $settle.Elapsed.TotalSeconds -gt 12){break}
        Start-Sleep -Milliseconds 120
    }
    if($archived -ne 2){throw 'Actual app did not archive exactly two signed successes.'}
    Set-FixtureStage 'verify-native-notification'
    if($clipboard -ne [MdlToastQa]::GetClipboardSequenceNumber()){throw 'A background transfer changed the clipboard sequence.'}
    $twos=@($hist|Where-Object {$_ -ceq 'two'}).Count
    $ones=@($hist|Where-Object {$_ -ceq 'one'}).Count
    if($twos -gt 1 -or $ones -gt 0){throw 'Windows history contains duplicate/per-file toasts rather than the aggregate.'}
    [pscustomobject]@{
        NotificationSetting=$setting;VisibleNativeShellText=$banner;CroppedShellPixels=$crop;
        WinRTHistoryAvailable=$historyAvailable;WinRTAggregateRecords=$twos;WinRTSingleFileRecords=$ones;
        ArchiveSuccesses=$archived;ActiveConsoleSession=$session;AppStayedHidden=$true;VerifiedRegisteredAumid=$true;
        ClipboardUntouched=$true;ActionCenterOpenedByFixture=$false
    }|ConvertTo-Json|Set-Content -LiteralPath (Join-Path $Output 'native-notification-proof.json') -Encoding UTF8
    if ($banner) {'PASS: exact native Windows shell banner text observed on the visible desktop.'}
    elseif ($twos -eq 1) {Write-Warning 'The WinRT shell retained the aggregate notification; a visible banner was not observed.'}
    else {Write-Warning 'No matching native shell or WinRT History observation; do not count this as banner or delivery proof.'}
    if ($RequireBanner -and !$banner) {throw 'Visible native banner is required for this CI invocation.'}
    if (!$banner -and $twos -ne 1) {throw 'Native notification delivery could not be established.'}
    @{Stage='complete';Outcome='success'}|ConvertTo-Json -Compress|Set-Content -LiteralPath (Join-Path $Output 'fixture-stage.json') -Encoding UTF8
} catch {
    $record=$_
    $line=$record.InvocationInfo.ScriptLineNumber
    $where=$record.ScriptStackTrace
    Write-Host "[native-toast-fixture] failure stage=$script:fixtureStage line=$line id=$($record.FullyQualifiedErrorId)"
    Write-Host $where
    @{Stage=$script:fixtureStage;Outcome='failure';Line=$line;ErrorId=$record.FullyQualifiedErrorId}|
        ConvertTo-Json -Compress|Set-Content -LiteralPath (Join-Path $Output 'fixture-stage.json') -Encoding UTF8
    throw
} finally {
    foreach($p in ($senders+@($owner))) {
        if($null -ne $p){try{if(!$p.HasExited){$p.Kill();$null=$p.WaitForExit(6000)}}finally{$p.Dispose()}}
    }
    if($installed) {
        $uninstall=Join-Path $dest 'unins000.exe'
        try {
            if(!(Test-Path -LiteralPath $uninstall)){throw 'Owned scratch uninstaller missing.'}
            Run-Exact $uninstall @('/VERYSILENT','/SUPPRESSMSGBOXES','/NORESTART') 35
            if ((Test-Path -LiteralPath $exe) -or (Test-Path -LiteralPath $shortcut) -or (Test-Path -LiteralPath $uninstallKey)) {
                throw 'Owned disposable installation did not cleanly uninstall.'
            }
        } catch {
            Write-Host "[native-toast-fixture] cleanup failure: $($_.FullyQualifiedErrorId)"
            @{Stage='uninstall';Outcome='failure';Line=$_.InvocationInfo.ScriptLineNumber;ErrorId=$_.FullyQualifiedErrorId}|
                ConvertTo-Json -Compress|Set-Content -LiteralPath (Join-Path $Output 'fixture-cleanup.json') -Encoding UTF8
            if((Get-Content -Raw -LiteralPath (Join-Path $Output 'fixture-stage.json')|ConvertFrom-Json).Outcome -eq 'success'){throw}
        }
    }
}
