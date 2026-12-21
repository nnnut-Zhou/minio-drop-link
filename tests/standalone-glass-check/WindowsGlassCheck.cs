using System.IO;
using System.Diagnostics;
using System.Security.Cryptography;
using System;
using System.Drawing;
using System.Drawing.Imaging;
using System.Text;
using System.Threading;
using System.Runtime.InteropServices;
public static class NativeHostGlassQA {
  [StructLayout(LayoutKind.Sequential)] private struct HighContrast {public uint size,flags;public IntPtr scheme;}
  [DllImport("user32.dll",EntryPoint="SystemParametersInfoW")] private static extern bool SystemParametersInfo(uint action,uint size,ref HighContrast state,uint flags);
  [DllImport("kernel32.dll")] public static extern uint WTSGetActiveConsoleSessionId();
  [DllImport("user32.dll")] public static extern int GetSystemMetrics(int index);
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
        return;
      }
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
  private static int[] Capture(IntPtr pane,IntPtr bg,int pid,Rectangle bounds,Rectangle area,bool visible,string stage) {
    // The Gaussian kernel is 14 physical pixels wide (sigma); guard a
    // larger 48-pixel source halo around the pane as well as the saved crop.
    var halo=Rectangle.Inflate(bounds,48,48);
    WaitForOwnedStack(pane,bg,pid,bounds,halo,visible,stage);
    Verify(pane,bg,pid,bounds,halo,visible,stage+" pre-capture");
    if(DwmFlush()<0)throw new InvalidOperationException(stage+": DWM did not complete the synthetic frame.");
    using(var frame=new Bitmap(area.Width,area.Height)) {
      using(var g=Graphics.FromImage(frame))g.CopyFromScreen(area.Location,Point.Empty,area.Size);
      Verify(pane,bg,pid,bounds,halo,visible,stage+" post-capture");
      int[] pixels=new int[area.Width*area.Height];
      for(int y=0;y<area.Height;y++)for(int x=0;x<area.Width;x++)pixels[y*area.Width+x]=frame.GetPixel(x,y).ToArgb();
      return pixels;
    }
  }
  private static int[] Reference(IntPtr pane,IntPtr bg,int pid,Rectangle bounds,Rectangle area,string stage) {
    if(!Own(pane,pid))throw new InvalidOperationException("Expected owned overlay disappeared.");
    ShowWindow(pane,0);
    try {Thread.Sleep(220);return Capture(pane,bg,pid,bounds,area,false,stage);}
    finally {
      if(!OwnHandle(pane,pid))throw new InvalidOperationException("The exact overlay no longer exists.");
      BringOwnLayer(bg,pid);ShowWindow(pane,4);BringOwnLayer(pane,pid);
    }
  }
  public static Result Run(int pid,IntPtr pane,IntPtr bg) {
    IntPtr old=SetThreadDpiAwarenessContext(new IntPtr(-4));
    if(old==IntPtr.Zero)throw new InvalidOperationException("Per-monitor native coordinates unavailable.");
    try {
      if(!OwnPair(pane,bg,pid)||!Own(pane,pid))throw new InvalidOperationException("The exact topmost/no-activate owned-popup relationship was not present.");
      BringOwnLayer(bg,pid);BringOwnLayer(pane,pid);
      var bounds=Bounds(pane);var area=Rectangle.Inflate(bounds,Margin,Margin);
      uint dpi=GetDpiForWindow(pane);
      if(bounds.Width<200||bounds.Width>1000||bounds.Height<90||bounds.Height>500||dpi<96||dpi>480)
        throw new InvalidOperationException("Unexpected synthetic fixture dimensions or DPI.");
      byte[] mask=ReadMask(pane,area);
      var refs=new int[2][];var backs=new int[2][];
      var frames=new[]{new int[2][],new int[2][],new int[2][]};
      for(uint phase=0;phase<=1;phase++){
        Command(pane,pid,0x8031,phase);
        refs[phase]=Reference(pane,bg,pid,bounds,area,"reference-phase-"+phase);
        for(uint mode=1;mode<=3;mode++){
          Command(pane,pid,0x8032,mode);Thread.Sleep(340);
          frames[mode-1][phase]=Capture(pane,bg,pid,bounds,area,true,"mode-"+mode+"-phase-"+phase);
          var after=ReadMask(pane,area);
          for(int i=0;i<mask.Length;i++)if(mask[i]!=after[i])throw new InvalidOperationException("Native shape changed during the fixture.");
        }
        backs[phase]=Reference(pane,bg,pid,bounds,area,"reference-check-phase-"+phase);
      }
      return Analyze(bounds,dpi,mask,refs,backs,frames);
    } finally {SetThreadDpiAwarenessContext(old);}
  }
  public static int PeekHighContrast() {
    var h=new HighContrast(); h.size=(uint)Marshal.SizeOf(typeof(HighContrast));
    return !SystemParametersInfo(0x42,h.size,ref h,0)?-1:((h.flags&1)!=0?1:0);
  }
  private static int MaxDelta(int a,int b) {
    return Math.Max(Math.Abs(((a>>16)&255)-((b>>16)&255)),Math.Max(Math.Abs(((a>>8)&255)-((b>>8)&255)),Math.Abs((a&255)-(b&255))));
  }
  private static double Luma(int v) {return (((v>>16)&255)+2*((v>>8)&255)+(v&255))/4.0;}
  private static double Median(double[] values,int from,int to) {
    var slice=new double[to-from+1];Array.Copy(values,from,slice,0,slice.Length);Array.Sort(slice);
    int k=slice.Length/2;return slice.Length%2==1?slice[k]:(slice[k-1]+slice[k])/2;
  }
  private static double Shape(int x,int y,int w,int h,double r) {
    return Math.Pow(Math.Max(0,1-Math.Min(x+.5,w-x-.5)/r),4)+Math.Pow(Math.Max(0,1-Math.Min(y+.5,h-y-.5)/r),4);
  }
  public sealed class Result {
    public string classification="INCONCLUSIVE", reason="";
    public int exterior, leaks, opaqueRows, rawRows, blurRows, cornerMask, edgeMask;
  }
  private static int[][] IndexFrames(int[][][] f,int mode) {return f[mode];}
  private static Result Analyze(Rectangle bounds,uint dpi,byte[] mask,int[][] refs,int[][] backs,int[][][] modes) {
    var result=new Result(); int w=bounds.Width,h=bounds.Height,stride=w+2*Margin;
    double r=Math.Min(24*dpi/96.0,Math.Min(w,h)/2.0);
    if(refs==null||refs.Length!=2||refs[0]==null||refs[1]==null||backs==null||backs.Length!=2||
      backs[0]==null||backs[1]==null){result.reason="A no-window baseline is missing.";return result;}

    if(mask.Length!=stride*(h+2*Margin)){result.reason="Native clip size was invalid.";return result;}
    for(int i=0;i<mask.Length;i++){
      int x=i%stride-Margin,y=i/stride-Margin;
      bool inRect=x>=0&&x<w&&y>=0&&y<h;
      if(inRect){
        double s=Shape(x,y,w,h,r);
        if((s<.77&&mask[i]!=1)||(s>1.23&&mask[i]!=0)){result.reason="Native window mask did not match continuous corners.";return result;}
      } else if(mask[i]!=0){result.reason="Native clip escaped its own hit rectangle.";return result;}
      for(int p=0;p<2;p++)if(MaxDelta(refs[p][i],backs[p][i])>2){result.reason="Bare synthetic references changed during the check.";return result;}
      if(mask[i]!=0)continue;
      int sideX=x<r?1:x>=w-r?2:0, sideY=y<r?1:y>=h-r?2:0;
      if(sideX==0&&sideY==0){result.reason="Unexpected hole in the native mask.";return result;}
      if(sideX!=0&&sideY!=0)result.cornerMask|=1<<((sideY-1)*2+sideX-1);
      else if(sideX!=0)result.edgeMask|=1<<(sideX-1);
      else result.edgeMask|=1<<(sideY+1);
      result.exterior++;
      for(int mode=0;mode<3;mode++)for(int p=0;p<2;p++)
        if(MaxDelta(modes[mode][p][i],refs[p][i])>2)result.leaks++;
    }
    if(result.cornerMask!=15||result.edgeMask!=15){result.reason="Not every exterior corner and edge had sample coverage.";return result;}
    int[] edges={w*3/8,w*5/8};int band=Math.Min(27,(edges[1]-edges[0])/3);
    if(band<15){result.reason="Synthetic splits were too close to measure reliably.";return result;}
    foreach(double row in new[]{.18,.27,.36,.46,.56,.67,.78,.84}){
      int y=(int)Math.Round(row*h), offset=(y+Margin)*stride+Margin;
      for(int p=0;p<2;p++){
        if(!(Luma(refs[p][offset+edges[p]-1])<30&&Luma(refs[p][offset+edges[p]])>225)){
          result.reason="Bare synthetic reference did not contain the expected sharp edge.";return result;
        }
      }
      for(int mode=0;mode<3;mode++){
        var pair=IndexFrames(modes,mode);var values=new double[w];
        for(int x=0;x<w;x++)values[x]=Luma(pair[0][offset+x])-Luma(pair[1][offset+x]);
        double center=Median(values,edges[0]+band,edges[1]-band);
        double baseline=Math.Max(Math.Abs(Median(values,edges[0]-band-8,edges[0]-band-1)),
          Math.Abs(Median(values,edges[1]+band+1,edges[1]+band+8)));
        int n1=0,n2=0;
        for(int k=-band;k<=band;k++){
          double a=values[edges[0]+k],b=values[edges[1]+k];
          if(.2*center<a&&a<.8*center)n1++;
          if(.2*center<b&&b<.8*center)n2++;
        }
        bool tracked=center>=15&&baseline<=Math.Max(4,.22*center);
        if(mode==0&&Math.Abs(center)<=5)result.opaqueRows++;
        if(mode==1&&tracked&&Math.Max(n1,n2)<=2)result.rawRows++;
        if(mode==2&&tracked&&Math.Min(n1,n2)>=5)result.blurRows++;
      }
    }
    if(result.leaks!=0){result.classification="NOT PROVEN";result.reason="The overlay changed pixels outside the continuous native shape.";}
    else if(result.opaqueRows!=8||result.rawRows<7||result.blurRows<7){result.classification="NOT PROVEN";result.reason="The solid/raw/moving soft-edge controls did not all match.";}
    else {result.classification="PROVEN";result.reason="Standalone compositor followed and blurred both moving synthetic edges with no exterior leakage.";}
    return result;
  }
  private static int Gray(int v) {return (v<<16)|(v<<8)|v;}
  public static void SyntheticControls() {
    foreach(string fault in new[]{"","bleed","tint","opaque","drift","no-baseline"}){
      var bounds=new Rectangle(0,0,224,124);
      int stride=bounds.Width+2*Margin,n=stride*(bounds.Height+2*Margin);
      var mask=new byte[n];
      var refs=new[]{new int[n],new int[n]};var backs=new[]{new int[n],new int[n]};
      var frames=new[]{new[]{new int[n],new int[n]},new[]{new int[n],new int[n]},new[]{new int[n],new int[n]}};
      for(int i=0;i<n;i++){
        int x=i%stride-Margin,y=i/stride-Margin;
        bool inside=x>=0&&x<bounds.Width&&y>=0&&y<bounds.Height&&Shape(x,y,bounds.Width,bounds.Height,24)<=1;
        mask[i]=(byte)(inside?1:0);
        for(int phase=0;phase<2;phase++){
          int e=bounds.Width*(phase==0?3:5)/8;
          int bare=Gray(x<e?12:244);
          refs[phase][i]=bare;backs[phase][i]=bare;
          frames[0][phase][i]=inside?Gray(104):bare;
          frames[1][phase][i]=inside?Gray(x<e?90:150):bare;
          bool blemish=fault=="bleed"&&x==bounds.Width-1&&y==bounds.Height-1;
          int soft=(int)Math.Round(90+60/(1+Math.Exp(-(x-e+.5)/4)));
          if(fault=="tint")soft=x<e?90:150;
          if(fault=="opaque")soft=104;
          frames[2][phase][i]=(inside||blemish)?Gray(soft):bare;
        }
      }

      if(fault=="drift")backs[0][0]=Gray(90);
      if(fault=="no-baseline")refs[0]=null;
      var outcome=Analyze(bounds,96,mask,refs,backs,frames);
      bool proven=outcome.classification=="PROVEN";

      if((fault=="drift"||fault=="no-baseline")&&outcome.classification!="INCONCLUSIVE")
        throw new InvalidOperationException("An unsafe baseline was accepted.");
      if(proven!=(fault=="")||fault=="bleed"&&outcome.leaks!=2||fault=="tint"&&outcome.blurRows!=0||
        fault=="opaque"&&outcome.blurRows!=0)throw new InvalidOperationException("Embedded proof analyzer failed an independent synthetic control.");
    }
  }
}
public static class WindowsGlassCheck {
  // The packager replaces only this token with lowercase SHA-256 of the exact native sibling.
  private const string ExpectedProbeSha = "GLASS_PROBE_SHA_PLACEHOLDER";
  private const ushort Amd64=0x8664;
  [StructLayout(LayoutKind.Sequential,CharSet=CharSet.Unicode)]
  private struct OsVersionEx {
    public uint size,major,minor,build,platform;
    [MarshalAs(UnmanagedType.ByValTStr,SizeConst=128)] public string servicePack;
    public ushort spMajor,spMinor,suite;public byte product,reserved;
  }
  [DllImport("ntdll.dll",CharSet=CharSet.Unicode)] private static extern int RtlGetVersion(ref OsVersionEx os);
  [DllImport("kernel32.dll")] private static extern bool IsWow64Process2(IntPtr process,out ushort processMachine,out ushort nativeMachine);
  private sealed class CheckStopped : Exception { public CheckStopped(string why):base(why){} }
  private static void Need(bool condition,string why) { if(!condition)throw new CheckStopped(why); }
  private static void VerifyPlatform() {
    var v=new OsVersionEx();v.size=(uint)Marshal.SizeOf(typeof(OsVersionEx));v.servicePack=String.Empty;
    Need(RtlGetVersion(ref v)==0 && v.product==1 && v.build>=22621,"A native local Windows 11 client (build 22621 or newer) is required.");
    object transparency=Microsoft.Win32.Registry.GetValue(@"HKEY_CURRENT_USER\Software\Microsoft\Windows\CurrentVersion\Themes\Personalize","EnableTransparency",null);
    Need(!(transparency is int) || (int)transparency!=0,"Windows transparency effects are disabled. No setting was changed.");
    using(var self=Process.GetCurrentProcess()){
      ushort processMachine,nativeMachine;
      Need(IsWow64Process2(self.Handle,out processMachine,out nativeMachine)&&processMachine==0&&nativeMachine==Amd64,
        "A native Windows x64 process is required. Emulation is not used.");
      Need(Environment.UserInteractive && (uint)self.SessionId==NativeHostGlassQA.WTSGetActiveConsoleSessionId()&&
        NativeHostGlassQA.GetSystemMetrics(0x1000)==0 && NativeHostGlassQA.PeekHighContrast()==0,
        "This check requires the active local Windows desktop with high contrast off. No Windows settings were changed.");
    }
  }
  private static FileStream LockAndVerifyProbe(string nativePath) {
    Need(ExpectedProbeSha.Length==64,"This diagnostic was not built with a pinned sibling checksum.");
    Need(File.Exists(nativePath)&&(File.GetAttributes(nativePath)&FileAttributes.ReparsePoint)==0,
      "Extract the original probe and launcher together in an ordinary folder.");
    FileStream f=File.Open(nativePath,FileMode.Open,FileAccess.Read,FileShare.Read);
    try {
      using(var sha=SHA256.Create()){
        var observed=BitConverter.ToString(sha.ComputeHash(f)).Replace("-","");
        Need(String.Equals(observed,ExpectedProbeSha,StringComparison.OrdinalIgnoreCase),"The extracted sibling checksum did not match.");
      }
      f.Position=0;
      using(var r=new BinaryReader(f,Encoding.UTF8,true)){
        Need(r.ReadUInt16()==0x5a4d,"The sibling is not a Windows PE executable.");
        f.Position=0x3c;f.Position=r.ReadUInt32();
        Need(r.ReadUInt32()==0x4550&&r.ReadUInt16()==Amd64,"The sibling is not native AMD64.");
      }
      return f;
    }catch{f.Dispose();throw;}
  }
  private static NativeHostGlassQA.Result Observe(string root) {
    string nativePath=Path.Combine(root,"host-backdrop.exe");
    using(var file=LockAndVerifyProbe(nativePath)){
      var psi=new ProcessStartInfo(nativePath,"--fixture") {UseShellExecute=false,CreateNoWindow=true,
        RedirectStandardError=true,WorkingDirectory=root};
      using(var probe=Process.Start(psi)){
        Need(probe!=null,"The standalone native fixture did not start.");
        try{
          IntPtr pane=IntPtr.Zero,bg=IntPtr.Zero;
          for(int i=0;i<45;i++){
            if(probe.HasExited){
              var match=System.Text.RegularExpressions.Regex.Match(probe.StandardError.ReadToEnd(),@"(?m)^Native probe failed: (HRESULT 0x[0-9A-Fa-f]{8})?$");
              throw new CheckStopped("The standalone native fixture could not initialize."+ (match.Success?" "+match.Groups[1].Value:""));
            }
            pane=NativeHostGlassQA.Find(probe.Id,"MdlDisposableHostBrushOverlay");
            bg=NativeHostGlassQA.Find(probe.Id,"MdlDisposableHostBrushProbe");
            if(pane!=IntPtr.Zero&&bg!=IntPtr.Zero)break;
            Thread.Sleep(120);
          }
          Need(pane!=IntPtr.Zero&&bg!=IntPtr.Zero,"Both exact synthetic windows did not appear.");
          try {return NativeHostGlassQA.Run(probe.Id,pane,bg);}
          catch(InvalidOperationException e) {
            // Never propagate raw exception diagnostics. Only this controlled
            // phase token can be selected from a known form; no data follows.
            var phase=System.Text.RegularExpressions.Regex.Match(e.Message,
              @"^(reference(?:-check)?-phase-[01]|mode-[123]-phase-[01]):");
            throw new CheckStopped(phase.Success ? "Synthetic capture was withheld at "+phase.Groups[1].Value+"."
              : "The controlled window/clip checks did not complete. No images were saved.");
          }
        } finally{
          try { if(!probe.HasExited){probe.Kill();probe.WaitForExit(5000);} }
          catch(InvalidOperationException){if(!probe.HasExited)throw;}
        }
      }
    }
  }
  public static int Main(string[] args) {
    if(args.Length==1&&args[0]=="--self-test"){
      try{
        NativeHostGlassQA.SyntheticControls();
        Console.WriteLine("PASS: six in-memory controls (continuous blur, corner leak, tint, opaque, drift, absent reference). No Windows capture ran.");
        return 0;
      } catch {Console.WriteLine("FAIL: in-memory analyzer controls did not pass.");return 1;}
    }
    if(args.Length!=0&&(args.Length!=1||args[0]!="--no-pause")){
      Console.WriteLine("Usage: MinioDropLink-GlassCheck.exe [--self-test | --no-pause]");return 2;
    }
    string status="INCONCLUSIVE", reason="The local platform declined a required check.", detail="";
    int exit=2;
    try{
      VerifyPlatform();NativeHostGlassQA.SyntheticControls();
      Console.WriteLine("Only two temporary synthetic windows will appear. Please leave the desktop unchanged during the check.");
      var result=Observe(AppDomain.CurrentDomain.BaseDirectory);
      reason=result.reason;
      if(result.classification=="PROVEN"){status="PASS";exit=0;}
      else if(result.classification=="NOT PROVEN"){status="FAIL";exit=1;}
      detail=String.Format(System.Globalization.CultureInfo.InvariantCulture,
        "Excluded pixels per frame: {0}; changed excluded pixels over six frames: {1}; exterior corner/edge coverage bits: {2}/{3}; solid/sharp/soft rows out of 8: {4}/{5}/{6}.",
        result.exterior,result.leaks,result.cornerMask,result.edgeMask,result.opaqueRows,result.rawRows,result.blurRows);
    } catch(CheckStopped e){reason=e.Message;}
      catch {/* Never include raw paths, CLR dumps, values, or runtime exception messages. */}
    Console.WriteLine(status+": "+reason);
    try {
      string log=Path.Combine(Path.GetTempPath(),"Win11-GlassCheck-"+Guid.NewGuid().ToString("N")+".txt");
      File.WriteAllLines(log,new[]{"Windows 11 standalone glass self-check",status,reason,detail,
        "Only synthetic test windows were sampled. No images were saved or uploaded. This result does not validate the actual application."},new UTF8Encoding(false));
      Console.WriteLine("Local text result: "+log);
    } catch { Console.WriteLine("The local text summary could not be written."); }
    if(args.Length==0&&!Console.IsInputRedirected&&!Console.IsOutputRedirected){
      Console.WriteLine("Press Enter to close."); Console.ReadLine();
    }
    return exit;
  }
}
