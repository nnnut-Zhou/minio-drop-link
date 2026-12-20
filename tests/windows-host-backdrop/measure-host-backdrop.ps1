# Windows PowerShell 5.1. Scoped compositor observation of only the two owned fixture windows.
[CmdletBinding()]
param([Parameter(Mandatory)][string]$OutputDirectory,[switch]$Redirection,[switch]$RetainExecutable)
Set-StrictMode -Version Latest
$ErrorActionPreference='Stop'
if ($env:OS -ne 'Windows_NT' -or $env:GITHUB_ACTIONS -ne 'true' -or $env:RUNNER_ENVIRONMENT -ne 'github-hosted' -or $PSVersionTable.PSEdition -ne 'Desktop') { throw 'Use only Windows PowerShell on a disposable hosted Windows GitHub runner.' }
$temp=[IO.Path]::GetFullPath($env:RUNNER_TEMP).TrimEnd('\')+'\'
$out=[IO.Path]::GetFullPath($OutputDirectory)
if(!$out.StartsWith($temp,[StringComparison]::OrdinalIgnoreCase) -or (Test-Path -LiteralPath $out)) { throw 'Use a fresh RUNNER_TEMP subdirectory.' }
$null=New-Item -ItemType Directory -Path $out
$build=Join-Path $out 'build'; $null=New-Item -ItemType Directory -Path $build
Copy-Item -LiteralPath (Join-Path $PSScriptRoot 'host-backdrop.cpp') -Destination $build
$vswhere=Join-Path ${env:ProgramFiles(x86)} 'Microsoft Visual Studio\Installer\vswhere.exe'
$vs=& $vswhere -latest -products '*' -requires Microsoft.VisualStudio.Component.VC.Tools.x86.x64 -property installationPath
if(!$vs) { throw 'Cannot find installed x64 MSVC.' }
$vc=Join-Path $vs 'VC\Auxiliary\Build\vcvarsall.bat'
if(!(Test-Path -LiteralPath $vc)) { throw 'vcvarsall.bat missing.' }
$cmdPath=Join-Path $build 'build-probe.cmd'
@('@echo off',('call "'+$vc+'" x64 10.0.26100.0'),'if errorlevel 1 exit /b %errorlevel%',
  'if not exist "%WindowsSdkDir%Include\%WindowsSDKVersion%cppwinrt\winrt\Windows.UI.Composition.h" exit /b 8',
  'cl /nologo /std:c++20 /EHsc /W4 /utf-8 /DUNICODE /D_UNICODE /MT /I"%WindowsSdkDir%Include\%WindowsSDKVersion%cppwinrt" host-backdrop.cpp /Fe:host-backdrop.exe /link /subsystem:console windowsapp.lib CoreMessaging.lib dwmapi.lib d2d1.lib dxguid.lib user32.lib gdi32.lib') | Set-Content -Encoding ASCII -LiteralPath $cmdPath
Push-Location -LiteralPath $build
try { & $env:ComSpec /d /c build-probe.cmd; if($LASTEXITCODE -ne 0){ throw "SDK/MSVC native compile failed ($LASTEXITCODE)." } }
finally { Pop-Location }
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
  [DllImport("user32.dll")] private static extern bool SetForegroundWindow(IntPtr hwnd);
  [DllImport("user32.dll")] private static extern IntPtr GetForegroundWindow();
  [DllImport("user32.dll")] private static extern IntPtr GetAncestor(IntPtr hwnd,uint kind);
  [DllImport("user32.dll")] private static extern IntPtr WindowFromPoint(P p);
  [DllImport("user32.dll")] private static extern bool SetWindowPos(IntPtr hwnd,IntPtr after,int x,int y,int w,int h,uint flags);
  [DllImport("user32.dll")] private static extern IntPtr SetThreadDpiAwarenessContext(IntPtr mode);
  [DllImport("user32.dll",SetLastError=true)] private static extern IntPtr SendMessageTimeout(IntPtr hwnd,uint msg,UIntPtr w,IntPtr l,uint flags,uint millis,out UIntPtr result);
  [DllImport("dwmapi.dll")] private static extern int DwmFlush();
  private static bool Own(IntPtr h,int pid) {uint got; return h!=IntPtr.Zero && GetWindowThreadProcessId(h,out got)!=0 && got==(uint)pid && IsWindowVisible(h);}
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
  private static void Command(IntPtr hwnd,int pid,uint id,uint n) {
    UIntPtr result;
    if(!Own(hwnd,pid) || SendMessageTimeout(hwnd,id,new UIntPtr(n),IntPtr.Zero,2,1600,out result)==IntPtr.Zero || result.ToUInt64()!=1)
      throw new InvalidOperationException("Standalone native probe did not accept the synthetic mode/phase command.");
  }
  private static void Verify(IntPtr app,IntPtr bg,int pid,Rectangle bounds,Rectangle area) {
    if(!Own(app,pid)||!Own(bg,pid)||GetAncestor(GetForegroundWindow(),2)!=app||Bounds(app)!=bounds||!Bounds(bg).Contains(area))
      throw new InvalidOperationException("Owned pane/background are not visible and stationary in foreground; no crop saved.");
    if(Hit(bounds.Left+bounds.Width/2,bounds.Top+bounds.Height/2)!=app || Hit(area.Left+1,area.Top+1)!=bg || Hit(area.Right-2,area.Bottom-2)!=bg)
      throw new InvalidOperationException("Synthetic pane/backdrop expectations not observed in native hit testing.");
    for(int y=area.Top; y<area.Bottom; y+=8)for(int x=area.Left;x<area.Right;x+=8) {
      var owner=Hit(x,y);if(owner!=app&&owner!=bg)throw new InvalidOperationException("A non-fixture window intersects the crop; no crop saved.");
    }
  }
  public static void Run(int pid,IntPtr pane,IntPtr bg,string dir) {
    IntPtr old=SetThreadDpiAwarenessContext(new IntPtr(-4));
    if(old==IntPtr.Zero)throw new InvalidOperationException("Per-monitor native coordinates unavailable.");
    try {
      if(!Own(pane,pid)||!Own(bg,pid))throw new InvalidOperationException("Owned native fixture HWNDs disappeared.");
      SetWindowPos(pane,IntPtr.Zero,0,0,0,0,0x13); SetForegroundWindow(pane);
      var bounds=Bounds(pane); var area=Rectangle.Inflate(bounds,6,6);
      if(bounds.Width<200||bounds.Width>1000||bounds.Height<90||bounds.Height>500)throw new InvalidOperationException("Unexpected synthetic fixture dimensions.");
      string[] modes={"opaque","raw","blur"};
      for(uint mode=1;mode<=3;++mode) {
        Command(pane,pid,0x8032,mode);
        string prefix=Path.Combine(dir,modes[mode-1]);
        var csv=new StringBuilder("phase,x_screen,y_screen,r,g,b,split_screen_x,x_app,y_app\r\n");
        for(uint phase=0;phase<=1;phase++) {
          Command(pane,pid,0x8031,phase); DwmFlush();Thread.Sleep(340);DwmFlush();
          Verify(pane,bg,pid,bounds,area);
          int edge=bounds.Left+bounds.Width*(phase==0?3:5)/8;
          using(var frame=new Bitmap(area.Width,area.Height)) {
            using(var g=Graphics.FromImage(frame))g.CopyFromScreen(area.Location,Point.Empty,area.Size);
            Verify(pane,bg,pid,bounds,area);
            int j=edge-area.Left;
            if(frame.GetPixel(j-1,0).R>=30||frame.GetPixel(j,0).R<=225||frame.GetPixel(1,0).R>=30||frame.GetPixel(area.Width-2,0).R<=225)
              throw new InvalidOperationException("The capture did not contain the exact sharp synthetic reference split; image withheld.");
            frame.Save(prefix+"-"+phase+".png",ImageFormat.Png);
            foreach(int y in new[]{-6,0,1,7,12,18,24,30,36,48,60})for(int x=-6;x<bounds.Width+6;x++) {
              var c=frame.GetPixel(x+6,y+6);
              csv.Append(phase).Append(',').Append(bounds.Left+x).Append(',').Append(bounds.Top+y).Append(',').Append(c.R).Append(',').Append(c.G).Append(',').Append(c.B).Append(',').Append(edge).Append(',').Append(x).Append(',').Append(y).AppendLine();
            }
          }
        }
        File.WriteAllText(prefix+".csv",csv.ToString(),new UTF8Encoding(false));
      }
    } finally {SetThreadDpiAwarenessContext(old);}
  }
}
'@
$exe=Join-Path $build 'host-backdrop.exe'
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
    'Captured six owned, synthetic Windows compositor crops and three CSV pairs. Run verifier; successful observation is not a blur pass.'
} finally {
    if(!$process.HasExited){ $process.Kill(); $null=$process.WaitForExit(5000) }
    $process.Dispose()
    Remove-Item -LiteralPath $build -Recurse -Force
}
