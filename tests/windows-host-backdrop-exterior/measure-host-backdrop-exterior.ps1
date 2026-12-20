# Windows PowerShell 5.1. Scoped compositor observation of only the two owned fixture windows.
[CmdletBinding()]
param([Parameter(Mandatory)][string]$OutputDirectory,[switch]$Redirection,[switch]$RetainExecutable,[switch]$InteractiveSynthetic)
Set-StrictMode -Version Latest
$ErrorActionPreference='Stop'
if ($env:OS -ne 'Windows_NT' -or $PSVersionTable.PSEdition -ne 'Desktop') { throw 'Use Windows PowerShell 5.1.' }
if (!$InteractiveSynthetic -and ($env:GITHUB_ACTIONS -ne 'true' -or $env:RUNNER_ENVIRONMENT -ne 'github-hosted')) { throw 'Use a disposable runner or explicitly select InteractiveSynthetic on an authorized disposable Windows 11 client.' }
$tempRoot=if($InteractiveSynthetic){[IO.Path]::GetTempPath()}else{$env:RUNNER_TEMP}
$temp=[IO.Path]::GetFullPath($tempRoot).TrimEnd('\')+'\'
$out=[IO.Path]::GetFullPath($OutputDirectory)
$parent=[IO.Path]::GetDirectoryName($out)
if(!$parent -or !$parent.TrimEnd('\').Equals($temp.TrimEnd('\'),[StringComparison]::OrdinalIgnoreCase) -or (Test-Path -LiteralPath $out)) { throw 'Use a fresh direct child of the active disposable temp root.' }
$null=New-Item -ItemType Directory -Path $out
$build=Join-Path $out 'build'; $null=New-Item -ItemType Directory -Path $build
Copy-Item -LiteralPath (Join-Path $PSScriptRoot 'host-backdrop.cpp') -Destination $build
$vswhere=Join-Path ${env:ProgramFiles(x86)} 'Microsoft Visual Studio\Installer\vswhere.exe'
$hostArch=$env:PROCESSOR_ARCHITECTURE
$target=if($hostArch -eq 'ARM64'){'arm64'}elseif($hostArch -eq 'AMD64'){'x64'}else{throw 'Require a native ARM64 or AMD64 Windows PowerShell process.'}
$machine=if($target -eq 'arm64'){0xaa64}else{0x8664}
$component=if($target -eq 'arm64'){'Microsoft.VisualStudio.Component.VC.Tools.ARM64'}else{'Microsoft.VisualStudio.Component.VC.Tools.x86.x64'}
$vs=& $vswhere -latest -products '*' -requires $component -property installationPath
if(!$vs) { throw "Cannot find installed native MSVC for $target." }
$vc=Join-Path $vs 'VC\Auxiliary\Build\vcvarsall.bat'
if(!(Test-Path -LiteralPath $vc)) { throw 'vcvarsall.bat missing.' }
$cmdPath=Join-Path $build 'build-probe.cmd'
@('@echo off',('call "'+$vc+'" '+$target+' 10.0.26100.0'),'if errorlevel 1 exit /b %errorlevel%',
  ('if /I not "%VSCMD_ARG_TGT_ARCH%"=="'+$target+'" exit /b 9'),
  ('if /I not "%VSCMD_ARG_HOST_ARCH%"=="'+$target+'" exit /b 10'),
  'where cl.exe',
  'if not exist "%WindowsSdkDir%Include\%WindowsSDKVersion%cppwinrt\winrt\Windows.UI.Composition.h" exit /b 8',
  'cl /nologo /std:c++20 /EHsc /W4 /utf-8 /DUNICODE /D_UNICODE /MT /I"%WindowsSdkDir%Include\%WindowsSDKVersion%cppwinrt" host-backdrop.cpp /Fe:host-backdrop.exe /link /subsystem:console windowsapp.lib CoreMessaging.lib dwmapi.lib d2d1.lib dxguid.lib user32.lib gdi32.lib') | Set-Content -Encoding ASCII -LiteralPath $cmdPath
Push-Location -LiteralPath $build
try { & $env:ComSpec /d /c build-probe.cmd; if($LASTEXITCODE -ne 0){ throw "SDK/MSVC native compile failed ($LASTEXITCODE)." } }
finally { Pop-Location }
# Prove what will execute; x64 emulation on this candidate is not equivalent.
$exe=Join-Path $build 'host-backdrop.exe'
$reader=[IO.BinaryReader]::new([IO.File]::OpenRead($exe))
try {
  if($reader.ReadUInt16() -ne 0x5a4d){throw 'The probe is not an MZ image.'}
  $reader.BaseStream.Position=0x3c
  $reader.BaseStream.Position=$reader.ReadUInt32()
  if($reader.ReadUInt32() -ne 0x4550 -or $reader.ReadUInt16() -ne $machine){throw "The executable PE is not native $target."}
} finally {$reader.Dispose()}
Write-Host ('Native compile verified: PowerShell={0}; MSVC host/target={1}; PE machine=0x{2:X4}; SDK=10.0.26100.0.' -f $hostArch,$target,$machine)
if ($RetainExecutable) {
    $probe = Join-Path $out 'host-backdrop.exe'
    Copy-Item -LiteralPath (Join-Path $build 'host-backdrop.exe') -Destination $probe
    $hash = (Get-FileHash -LiteralPath $probe -Algorithm SHA256).Hash.ToLowerInvariant()
    "$hash  host-backdrop.exe" | Set-Content -LiteralPath ($probe+'.sha256') -Encoding Ascii
}
Add-Type -ReferencedAssemblies @('System.dll','System.Drawing.dll') -TypeDefinition @'
using System;
using System.Drawing;
using System.Drawing.Imaging;
using System.IO;
using System.Text;
using System.Threading;
using System.Runtime.InteropServices;
public static class NativeHostGlassQA {
  [StructLayout(LayoutKind.Sequential)] private struct P {public int x,y;}
  [StructLayout(LayoutKind.Sequential)] private struct Rect {public int l,t,r,b;}
  private delegate bool EnumFn(IntPtr hwnd,IntPtr ignored);
  [DllImport("user32.dll")] private static extern bool EnumWindows(EnumFn callback,IntPtr ignored);
  [DllImport("user32.dll")] private static extern uint GetWindowThreadProcessId(IntPtr hwnd,out uint pid);
  [DllImport("user32.dll",CharSet=CharSet.Unicode)] private static extern int GetClassName(IntPtr hwnd,StringBuilder text,int n);
  [DllImport("user32.dll")] private static extern bool GetWindowRect(IntPtr hwnd,out Rect rect);
  [DllImport("user32.dll")] private static extern bool IsWindowVisible(IntPtr hwnd);
  [DllImport("user32.dll")] private static extern IntPtr GetForegroundWindow(); // classification only
  [DllImport("user32.dll")] private static extern IntPtr GetWindow(IntPtr hwnd,uint command);
  [DllImport("user32.dll",EntryPoint="GetWindowLongW")] private static extern int GetWindowLong(IntPtr hwnd,int index);
  [DllImport("user32.dll")] private static extern IntPtr GetAncestor(IntPtr hwnd,uint kind);
  [DllImport("user32.dll")] private static extern IntPtr WindowFromPoint(P p);
  [DllImport("user32.dll")] private static extern IntPtr WindowFromPhysicalPoint(P p);
  [DllImport("user32.dll")] private static extern bool SetWindowPos(IntPtr hwnd,IntPtr after,int x,int y,int w,int h,uint flags);
  [DllImport("user32.dll")] private static extern IntPtr SetThreadDpiAwarenessContext(IntPtr mode);
  [DllImport("user32.dll",SetLastError=true)] private static extern IntPtr SendMessageTimeout(IntPtr hwnd,uint msg,UIntPtr w,IntPtr l,uint flags,uint millis,out UIntPtr result);
  [DllImport("dwmapi.dll")] private static extern int DwmFlush();
  [DllImport("user32.dll")] private static extern bool ShowWindow(IntPtr hwnd,int command);
  [DllImport("user32.dll")] private static extern uint GetDpiForWindow(IntPtr hwnd);
  [DllImport("user32.dll")] private static extern int GetWindowRgn(IntPtr hwnd,IntPtr region);
  [DllImport("gdi32.dll")] private static extern IntPtr CreateRectRgn(int l,int t,int r,int b);
  [DllImport("gdi32.dll")] private static extern bool PtInRegion(IntPtr region,int x,int y);
  [DllImport("gdi32.dll")] private static extern bool DeleteObject(IntPtr obj);
  private static bool OwnHandle(IntPtr h,int pid) {uint got; return h!=IntPtr.Zero && GetWindowThreadProcessId(h,out got)!=0 && got==(uint)pid;}
  private static bool Own(IntPtr h,int pid) {return OwnHandle(h,pid) && IsWindowVisible(h);}
  public static IntPtr Find(int pid,string name) {
    IntPtr result=IntPtr.Zero;
    EnumWindows(delegate(IntPtr h,IntPtr unused) {
      if(!Own(h,pid))return true;
      var label=new StringBuilder(100);GetClassName(h,label,label.Capacity);
      if(!String.Equals(label.ToString(),name,StringComparison.Ordinal))return true;
      result=h; return false;
    },IntPtr.Zero);return result;
  }
  private static Rectangle Bounds(IntPtr h) {Rect r;if(!GetWindowRect(h,out r))throw new InvalidOperationException("Cannot read owned HWND bounds.");return Rectangle.FromLTRB(r.l,r.t,r.r,r.b);}
  private static IntPtr Hit(int x,int y) {return GetAncestor(WindowFromPoint(new P{x=x,y=y}),2);}
  private static IntPtr PhysicalHit(int x,int y) {return GetAncestor(WindowFromPhysicalPoint(new P{x=x,y=y}),2);}
  private static void Command(IntPtr hwnd,int pid,uint id,uint n) {
    UIntPtr result;
    if(!Own(hwnd,pid) || SendMessageTimeout(hwnd,id,new UIntPtr(n),IntPtr.Zero,2,1600,out result)==IntPtr.Zero || result.ToUInt64()!=1)
      throw new InvalidOperationException("Standalone native probe did not accept the synthetic mode/phase command.");
  }
  private const int Margin=6;
  private static string Category(IntPtr hit,IntPtr pane,IntPtr bg) {
    return hit==IntPtr.Zero?"none":hit==pane?"fixture-overlay":hit==bg?"fixture-bg":"foreign";
  }
  private static string Layout(IntPtr pane,IntPtr bg,Rectangle bounds,Rectangle area,bool visible) {
    var center=new P{x=bounds.Left+bounds.Width/2,y=bounds.Top+bounds.Height/2};
    var logical=GetAncestor(WindowFromPoint(center),2);
    var physical=GetAncestor(WindowFromPhysicalPoint(center),2);
    return "expected="+(visible?"fixture-overlay":"fixture-bg")+", center="+Category(logical,pane,bg)+
      ", centerPhysical="+Category(physical,pane,bg)+", foreground="+Category(GetAncestor(GetForegroundWindow(),2),pane,bg)+
      ", margin="+Category(Hit(area.Left+1,area.Top+1),pane,bg)+"/"+Category(Hit(area.Right-2,area.Bottom-2),pane,bg)+
      ", overlayVisible="+IsWindowVisible(pane)+", bgVisible="+IsWindowVisible(bg)+
      ", dpi="+GetDpiForWindow(pane)+"/"+GetDpiForWindow(bg);
  }
  private const int TopmostNoActivate=0x08000008;
  private static bool OwnPair(IntPtr pane,IntPtr bg,int pid) {
    // GW_OWNER=4. GA_ROOT on hit tests deliberately does not follow that owner.
    return OwnHandle(pane,pid)&&Own(bg,pid)&&GetWindow(pane,4)==bg&&
      (GetWindowLong(pane,-20)&TopmostNoActivate)==TopmostNoActivate&&
      (GetWindowLong(bg,-20)&TopmostNoActivate)==TopmostNoActivate;
  }
  private static void BringOwnLayer(IntPtr h,int pid) {
    // HWND_TOPMOST with NOACTIVATE/NOMOVE/NOSIZE only on the probe process's
    // own test windows; their styles disappear when those windows are destroyed.
    if(!Own(h,pid)||!SetWindowPos(h,new IntPtr(-1),0,0,0,0,0x0013))
      throw new InvalidOperationException("Could not order the exact synthetic topmost layer without activation.");
  }
  private static bool FixtureStationary(IntPtr pane,IntPtr bg,int pid,Rectangle bounds,Rectangle area,bool visible) {
    return OwnPair(pane,bg,pid)&&IsWindowVisible(pane)==visible&&Bounds(pane)==bounds&&Bounds(bg).Contains(area);
  }
  private static bool BothHits(int x,int y,IntPtr expected) {return Hit(x,y)==expected&&PhysicalHit(x,y)==expected;}
  private static bool ExpectedHits(IntPtr pane,IntPtr bg,Rectangle bounds,Rectangle area,bool visible) {
    // The foreground is logged, not solicited. A correct center and margins
    // in both coordinate APIs plus the per-pixel sweep below prove attribution.
    return BothHits(bounds.Left+bounds.Width/2,bounds.Top+bounds.Height/2,visible?pane:bg)&&
      BothHits(area.Left+1,area.Top+1,bg)&&BothHits(area.Right-2,area.Bottom-2,bg);
  }
  private static void WaitForOwnedStack(IntPtr pane,IntPtr bg,int pid,Rectangle bounds,Rectangle area,bool visible,string stage) {
    for(int attempt=0;attempt<=6;attempt++) {
      if(!FixtureStationary(pane,bg,pid,bounds,area,visible))
        throw new InvalidOperationException(stage+": synthetic fixture position, ownership or visibility changed; image withheld.");
      if(ExpectedHits(pane,bg,bounds,area,visible)){
        if(attempt>0)Console.WriteLine(stage+": owned stack recovered after "+attempt+" bounded reorder attempt(s).");
        return;
      }
      if(attempt==0)Console.WriteLine(stage+": initial stack "+Layout(pane,bg,bounds,area,visible));
      if(attempt==6)break;
      BringOwnLayer(bg,pid);
      if(visible) BringOwnLayer(pane,pid);
      if(DwmFlush()<0)throw new InvalidOperationException(stage+": DWM did not settle the fixture order.");
      Thread.Sleep(110);
    }
    throw new InvalidOperationException(stage+": owned stack not established; image withheld. "+Layout(pane,bg,bounds,area,visible));
  }
  private static void Verify(IntPtr app,IntPtr bg,int pid,Rectangle bounds,Rectangle area,bool visible,string stage) {
    if(!FixtureStationary(app,bg,pid,bounds,area,visible)||!ExpectedHits(app,bg,bounds,area,visible))
      throw new InvalidOperationException(stage+": synthetic reference/exact-window ownership changed, image withheld. "+Layout(app,bg,bounds,area,visible));
    // Sweep every pixel, not only the exterior corners or an 8px grid. Any
    // unrelated window denies the crop. A visual overflow can still exist
    // where hit testing sees bg; the offline pixel comparison detects it.
    for(int y=area.Top; y<area.Bottom; y++)for(int x=area.Left;x<area.Right;x++) {
      var owner=Hit(x,y);
      if(owner!=bg&&(!visible||owner!=app))
        throw new InvalidOperationException(stage+": non-fixture pixel owner at local ("+(x-area.Left)+","+(y-area.Top)+"); image withheld.");
    }
  }
  private static byte[] ReadMask(IntPtr pane,Rectangle area) {
    var rgn=CreateRectRgn(0,0,0,0);
    if(rgn==IntPtr.Zero)throw new InvalidOperationException("Could not allocate a local region copy.");
    try {
      if(GetWindowRgn(pane,rgn)!=3)throw new InvalidOperationException("The synthetic overlay lacks a complex native clip.");
      byte[] mask=new byte[area.Width*area.Height];
      for(int y=0;y<area.Height;y++)for(int x=0;x<area.Width;x++)
        mask[y*area.Width+x]=(byte)(PtInRegion(rgn,x-Margin,y-Margin)?1:0);
      return mask;
    } finally { DeleteObject(rgn); }
  }
  private static void Capture(IntPtr pane,IntPtr bg,int pid,Rectangle bounds,Rectangle area,bool visible,string file) {
    var stage=Path.GetFileNameWithoutExtension(file);
    WaitForOwnedStack(pane,bg,pid,bounds,area,visible,stage);
    Verify(pane,bg,pid,bounds,area,visible,stage+" pre-capture");
    if(DwmFlush()<0)throw new InvalidOperationException(stage+": DWM did not complete the synthetic frame.");
    using(var frame=new Bitmap(area.Width,area.Height)) {
      using(var g=Graphics.FromImage(frame))g.CopyFromScreen(area.Location,Point.Empty,area.Size);
      Verify(pane,bg,pid,bounds,area,visible,stage+" post-capture");
      frame.Save(file,ImageFormat.Png);
      Console.WriteLine(stage+": exact full-frame ownership verified and synthetic PNG saved.");
    }
  }
  private static void Reference(IntPtr pane,IntPtr bg,int pid,Rectangle bounds,Rectangle area,string file) {
    ShowWindow(pane,0);
    try {
      Thread.Sleep(220);
      Capture(pane,bg,pid,bounds,area,false,file);
    } finally {
      if(!OwnHandle(pane,pid))throw new InvalidOperationException("Stopped only because the exact overlay no longer exists.");
      // Bring the bare fixture up first, then show only its test overlay.
      BringOwnLayer(bg,pid);
      ShowWindow(pane,4);
      BringOwnLayer(pane,pid);
    }
  }
  public static void Run(int pid,IntPtr pane,IntPtr bg,string dir) {
    IntPtr old=SetThreadDpiAwarenessContext(new IntPtr(-4));
    if(old==IntPtr.Zero)throw new InvalidOperationException("Per-monitor native coordinates unavailable.");
    try {
      if(!OwnPair(pane,bg,pid)||!Own(pane,pid))throw new InvalidOperationException("The exact topmost/no-activate owned-popup relationship was not present.");
      BringOwnLayer(bg,pid); BringOwnLayer(pane,pid);
      Console.WriteLine("Owned popup and topmost/no-activate fixture styles verified. No foreground window will be requested.");
      var bounds=Bounds(pane); var area=Rectangle.Inflate(bounds,Margin,Margin);
      uint dpi=GetDpiForWindow(pane);
      if(bounds.Width<200||bounds.Width>1000||bounds.Height<90||bounds.Height>500||dpi<96||dpi>480)
        throw new InvalidOperationException("Unexpected synthetic fixture dimensions or DPI.");
      byte[] mask=ReadMask(pane,area);
      string[] modes={"opaque","raw","blur"};
      for(uint phase=0;phase<=1;phase++) {
        Command(pane,pid,0x8031,phase);
        Reference(pane,bg,pid,bounds,area,Path.Combine(dir,"reference-"+phase+".png"));
        for(uint mode=1;mode<=3;mode++) {
          Command(pane,pid,0x8032,mode);
          Thread.Sleep(340);
          Capture(pane,bg,pid,bounds,area,true,Path.Combine(dir,modes[mode-1]+"-"+phase+".png"));
          var observed=ReadMask(pane,area);
          for(int i=0;i<mask.Length;i++)if(mask[i]!=observed[i])throw new InvalidOperationException("Native shape changed during the fixture.");
        }
        Reference(pane,bg,pid,bounds,area,Path.Combine(dir,"reference-check-"+phase+".png"));
      }
      File.WriteAllBytes(Path.Combine(dir,"clip-mask.bin"),mask);
      File.WriteAllText(Path.Combine(dir,"proof.json"),String.Format(System.Globalization.CultureInfo.InvariantCulture,
        @"{{""schema"":1,""width"":{0},""height"":{1},""dpi"":{2},""margin"":{3}}}",bounds.Width,bounds.Height,dpi,Margin),new UTF8Encoding(false));
    } finally {SetThreadDpiAwarenessContext(old);}
  }
}
'@
$start=[Diagnostics.ProcessStartInfo]::new($exe)
$start.UseShellExecute=$false; $start.CreateNoWindow=$true
$start.RedirectStandardError=$true; $start.Arguments=if($Redirection){'--fixture --redirection'}else{'--fixture'}
$process=[Diagnostics.Process]::Start($start)
try {
    $pane=[IntPtr]::Zero; $bg=[IntPtr]::Zero
    for($i=0;$i -lt 45;$i++) {
        if($process.HasExited){ throw "Native probe exited ($($process.ExitCode)): $($process.StandardError.ReadToEnd())" }
        $pane=[NativeHostGlassQA]::Find($process.Id,'MdlDisposableHostBrushOverlay')
        $bg=[NativeHostGlassQA]::Find($process.Id,'MdlDisposableHostBrushProbe')
        if($pane -ne [IntPtr]::Zero -and $bg -ne [IntPtr]::Zero){break}
        Start-Sleep -Milliseconds 120
    }
    if($pane -eq [IntPtr]::Zero -or $bg -eq [IntPtr]::Zero){throw 'Probe did not present both its tagged HWNDs.'}
    [NativeHostGlassQA]::Run($process.Id,$pane,$bg,$out)
    'Observed six synthetic overlay frames, four exact no-window references, and one native clip mask. Verify offline; capturing is not a blur pass.'
} finally {
    if(!$process.HasExited){ $process.Kill(); $null=$process.WaitForExit(5000) }
    $process.Dispose()
    Remove-Item -LiteralPath $build -Recurse -Force
}
