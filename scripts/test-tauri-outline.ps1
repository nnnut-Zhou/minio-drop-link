# Dot-source from capture-tauri-ui.ps1 after verifying the launched portable HWND.
# Screen reads are limited to a synthetic opaque backdrop on the Windows CI runner.
function Test-TauriNativeOutline {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][IntPtr]$Hwnd,
        [Parameter(Mandatory)][ValidateRange(1,[int]::MaxValue)][int]$ProcessId,
        [Parameter(Mandatory)][string]$OutputDirectory,
        [Parameter(Mandatory)][ValidatePattern('^[a-z0-9][a-z0-9-]{0,38}$')][string]$Name
    )
    if ($env:OS -ne 'Windows_NT' -or $env:GITHUB_ACTIONS -ne 'true' -or !$env:RUNNER_TEMP) {
        throw 'Native outline tests require a disposable Windows CI runner desktop.'
    }
    $temp = [IO.Path]::GetFullPath($env:RUNNER_TEMP).TrimEnd('\') + '\'
    $out = [IO.Path]::GetFullPath($OutputDirectory)
    if (!$out.StartsWith($temp,[StringComparison]::OrdinalIgnoreCase) -or !(Test-Path -LiteralPath $out -PathType Container)) {
        throw 'Native outline screenshots must stay inside the existing RUNNER_TEMP output directory.'
    }
    if (!('MdlNativeOutlineQa' -as [type])) {
        Add-Type -ReferencedAssemblies @('System.dll','System.Drawing.dll','System.Windows.Forms.dll') -TypeDefinition @'
using System;
using System.Drawing;
using System.Drawing.Imaging;
using System.IO;
using System.Runtime.InteropServices;
using System.Threading;
using System.Windows.Forms;

public sealed class MdlNativeOutlineQa {
    private const uint RestackOnly = 0x0213; // NOOWNERZORDER | NOACTIVATE | NOMOVE | NOSIZE
    private const int Margin = 5;
    private static readonly IntPtr Topmost = new IntPtr(-1), NotTopmost = new IntPtr(-2);
    [StructLayout(LayoutKind.Sequential)] private struct RECT { public int Left,Top,Right,Bottom; }
    [StructLayout(LayoutKind.Sequential)] private struct POINT { public int X,Y; }
    [StructLayout(LayoutKind.Sequential)] private struct MONITORINFO {
        public uint Size; public RECT Monitor,Work; public uint Flags;
    }
    [DllImport("user32.dll")] private static extern IntPtr SetThreadDpiAwarenessContext(IntPtr value);
    [DllImport("user32.dll")] private static extern IntPtr GetForegroundWindow();
    [DllImport("user32.dll")] private static extern IntPtr GetAncestor(IntPtr hwnd,uint mode);
    [DllImport("user32.dll")] private static extern uint GetWindowThreadProcessId(IntPtr hwnd,out uint pid);
    [DllImport("user32.dll")] private static extern bool IsWindowVisible(IntPtr hwnd);
    [DllImport("user32.dll")] private static extern bool GetWindowRect(IntPtr hwnd,out RECT rect);
    [DllImport("user32.dll")] private static extern IntPtr MonitorFromWindow(IntPtr hwnd,uint flags);
    [DllImport("user32.dll",CharSet=CharSet.Unicode)] private static extern bool GetMonitorInfo(IntPtr monitor,ref MONITORINFO info);
    [DllImport("user32.dll")] private static extern uint GetDpiForWindow(IntPtr hwnd);
    [DllImport("user32.dll")] private static extern int GetWindowRgn(IntPtr hwnd,IntPtr region);
    [DllImport("user32.dll")] private static extern IntPtr WindowFromPoint(POINT point);
    [DllImport("user32.dll")] private static extern bool SetWindowPos(IntPtr hwnd,IntPtr after,int x,int y,int w,int h,uint flags);
    [DllImport("gdi32.dll")] private static extern IntPtr CreateRectRgn(int x,int y,int right,int bottom);
    [DllImport("gdi32.dll")] private static extern bool PtInRegion(IntPtr region,int x,int y);
    [DllImport("gdi32.dll")] private static extern bool DeleteObject(IntPtr obj);
    [DllImport("user32.dll")] private static extern IntPtr GetDC(IntPtr window);
    [DllImport("user32.dll")] private static extern int ReleaseDC(IntPtr window,IntPtr dc);
    [DllImport("gdi32.dll",SetLastError=true)] private static extern bool BitBlt(IntPtr destination,int dx,int dy,int width,int height,IntPtr source,int sx,int sy,uint rasterOperation);
    [DllImport("dwmapi.dll")] private static extern int DwmFlush();

    public sealed class Proof {
        public int Width,Height,Dpi,RadiusPixels,RegionSamples,HitSamples,ComparedExteriorPixelsPerBackdrop;
    }
    private sealed class Backdrop : Form {
        public Backdrop(Rectangle area) {
            StartPosition=FormStartPosition.Manual;
            Bounds=area;
            ShowInTaskbar=false;
            FormBorderStyle=FormBorderStyle.None;
            AutoScaleMode=AutoScaleMode.None;
            BackColor=Color.FromArgb(17,97,184);
        }
        protected override bool ShowWithoutActivation { get { return true; } }
        protected override CreateParams CreateParams {
            get { var p=base.CreateParams; p.ExStyle|=0x08000080; return p; } // NOACTIVATE | TOOLWINDOW
        }
    }
    private sealed class Surface : IDisposable {
        public Backdrop Form;
        public IntPtr Handle;
        public string Failure;
        private readonly Thread thread;
        private readonly ManualResetEvent ready=new ManualResetEvent(false);
        public Surface(Rectangle area) {
            thread=new Thread(() => {
                IntPtr old=SetThreadDpiAwarenessContext(new IntPtr(-4)); // per-monitor v2
                try {
                    if(old==IntPtr.Zero) return;
                    using(var f=new Backdrop(area)) {
                        f.Shown += delegate { Form=f; Handle=f.Handle; ready.Set(); };
                        Application.Run(f);
                    }
                } catch(Exception e) { Failure=e.GetType().Name; }
                finally {
                    ready.Set();
                    if(old!=IntPtr.Zero) SetThreadDpiAwarenessContext(old);
                }
            });
            thread.IsBackground=true;
            thread.SetApartmentState(ApartmentState.STA);
            thread.Start();
        }
        public bool Wait() { return ready.WaitOne(5000) && Handle!=IntPtr.Zero; }
        public void Paint(Color value) { Form.Invoke((Action)(() => { Form.BackColor=value; Form.Refresh(); })); }
        public void Dispose() {
            if(Handle!=IntPtr.Zero && Form!=null && !Form.IsDisposed) Form.BeginInvoke((Action)(() => Form.Close()));
            if(thread.Join(2000)) ready.Dispose();
        }
    }
    private static Rectangle Rect(RECT r) { return Rectangle.FromLTRB(r.Left,r.Top,r.Right,r.Bottom); }
    private static Rectangle Bounds(IntPtr handle) {
        RECT r;
        if(!GetWindowRect(handle,out r)) throw new InvalidOperationException("Could not read test window bounds.");
        return Rect(r);
    }
    private static IntPtr Hit(int x,int y) {
        IntPtr hit=WindowFromPoint(new POINT { X=x,Y=y });
        return hit==IntPtr.Zero ? IntPtr.Zero : GetAncestor(hit,2); // GA_ROOT, not owner
    }
    private static void RequireApp(IntPtr app,int process,Rectangle expected) {
        uint actual;
        if(app==IntPtr.Zero || GetWindowThreadProcessId(app,out actual)==0 || actual!=(uint)process ||
           !IsWindowVisible(app) || GetAncestor(GetForegroundWindow(),2)!=app || Bounds(app)!=expected)
            throw new InvalidOperationException("The exact portable HWND must remain visible, foreground and stationary during native QA.");
    }
    private static bool Quarter(double x,double y,int radius,int exponent) {
        // Independent implicit equation (not the production polygon parametrization).
        double a=Math.Max(0,1-x/radius), b=Math.Max(0,1-y/radius);
        return Math.Pow(a,exponent)+Math.Pow(b,exponent)<=1;
    }
    private static Point Corner(int width,int height,int id,int x,int y) {
        return new Point((id&1)==0?x:width-1-x,(id&2)==0?y:height-1-y);
    }
    private static void ExpectRegion(IntPtr r,Point p,bool want,int corner,string probe) {
        if(PtInRegion(r,p.X,p.Y)!=want)
            throw new InvalidOperationException(String.Format("Native region {0} failed at corner {1}, local ({2},{3}); expected inside={4}.",probe,corner,p.X,p.Y,want));
    }
    private static void ExpectHit(IntPtr app,IntPtr backdrop,Rectangle bounds,Point p,bool inside,int corner,string probe) {
        if(Hit(bounds.X+p.X,bounds.Y+p.Y)!=(inside?app:backdrop))
            throw new InvalidOperationException(String.Format("Native pointer targeting {0} failed at corner {1}, local ({2},{3}); expected app={4}.",probe,corner,p.X,p.Y,inside));
    }
    private static void WaitPaint() { DwmFlush(); Thread.Sleep(150); DwmFlush(); }
    private static Bitmap Capture(Rectangle area) {
        var bitmap=new Bitmap(area.Width,area.Height,PixelFormat.Format24bppRgb);
        try {
            IntPtr screen=GetDC(IntPtr.Zero);
            if(screen==IntPtr.Zero) throw new InvalidOperationException("Could not obtain the runner desktop screen DC.");
            try {
                using(var graphics=Graphics.FromImage(bitmap)) {
                    IntPtr sink=graphics.GetHdc();
                    try {
                        // Use Win32 directly: Graphics.CopyFromScreen rejects the combined ROP enum.
                        if(!BitBlt(sink,0,0,area.Width,area.Height,screen,area.X,area.Y,0x40CC0020))
                            throw new System.ComponentModel.Win32Exception(Marshal.GetLastWin32Error());
                    } finally { graphics.ReleaseHdc(sink); }
                }
            } finally { ReleaseDC(IntPtr.Zero,screen); }
            return bitmap;
        } catch { bitmap.Dispose(); throw; }
    }
    private static int Difference(Color a,Color b) {
        return Math.Max(Math.Abs(a.R-b.R),Math.Max(Math.Abs(a.G-b.G),Math.Abs(a.B-b.B)));
    }
    private static int ValidatePixels(Bitmap bare,Bitmap front,Color expected,Proof proof) {
        int count=0,changed=0;
        for(int y=0;y<bare.Height;y++) for(int x=0;x<bare.Width;x++) {
            Color baseline=bare.GetPixel(x,y);
            if(Difference(baseline,expected)>4)
                throw new InvalidOperationException("Bare compositor frame was not uniformly the exact synthetic test backdrop; no screenshot saved.");
            int px=x-Margin,py=y-Margin;
            // Also check the full ring immediately outside the HWND for shadow/strips.
            bool exterior=px<0 || py<0 || px>=proof.Width || py>=proof.Height;
            if(!exterior) {
                int nearX=Math.Min(px,proof.Width-1-px),nearY=Math.Min(py,proof.Height-1-py);
                // Do not fail on a ~2-pixel geometry/AA transition along the actual curved edge.
                exterior=nearX<proof.RadiusPixels && nearY<proof.RadiusPixels &&
                    !Quarter(nearX+.5+1.75,nearY+.5+1.75,proof.RadiusPixels,4);
            }
            if(exterior) {
                count++;
                if(Difference(baseline,front.GetPixel(x,y))>4)
                    throw new InvalidOperationException(String.Format("Window changed exterior compositor pixel at HWND-local ({0},{1}); rectangular strip/shadow/overlay not excluded.",px,py));
            }
        }
        for(int dy=-2;dy<=2;dy++) for(int dx=-2;dx<=2;dx++) {
            int x=bare.Width/2+7*dx,y=bare.Height/2+7*dy;
            if(Difference(bare.GetPixel(x,y),front.GetPixel(x,y))>20) changed++;
        }
        if(changed<12) throw new InvalidOperationException("App content was not demonstrably present in the compositor capture.");
        return count;
    }
    private static void CompareRegion(IntPtr region,Proof proof) {
        int radius=proof.RadiusPixels;
        for(int c=0;c<4;c++) {
            for(int y=0;y<radius;y++) for(int x=0;x<radius;x++) {
                double px=x+.5,py=y+.5;
                bool inside=Quarter(px-1.65,py-1.65,radius,4);
                bool outside=!Quarter(px+1.65,py+1.65,radius,4);
                if(inside || outside) {
                    ExpectRegion(region,Corner(proof.Width,proof.Height,c,x,y),inside,c,"implicit exponent-4 grid");
                    proof.RegionSamples++;
                }
            }
        }
        var edges=new[] {new Point(proof.Width/2,0),new Point(proof.Width/2,proof.Height-1),new Point(0,proof.Height/2),new Point(proof.Width-1,proof.Height/2)};
        foreach(Point p in edges) { ExpectRegion(region,p,true,-1,"straight edge"); proof.RegionSamples++; }
    }
    private static void CompareHits(IntPtr app,IntPtr backdrop,Rectangle bounds,IntPtr region,Proof proof) {
        int radius=proof.RadiusPixels;
        int diagonal=(int)Math.Round(radius*.223,MidpointRounding.AwayFromZero);
        if(!Quarter(diagonal+.5,diagonal+.5,radius,4) || Quarter(diagonal+.5,diagonal+.5,radius,2))
            throw new InvalidOperationException("Native DPI did not provide a reliable circle/squircle discriminator.");
        for(int c=0;c<4;c++) {
            var cut=Corner(proof.Width,proof.Height,c,0,0);
            var shape=Corner(proof.Width,proof.Height,c,diagonal,diagonal);
            var inner=Corner(proof.Width,proof.Height,c,radius/2,radius/2);
            var outsideBox=Corner(proof.Width,proof.Height,c,-1,-1);
            ExpectRegion(region,cut,false,c,"excluded pixel");
            ExpectRegion(region,shape,true,c,"exponent-4 not circular discriminator");
            ExpectHit(app,backdrop,bounds,cut,false,c,"clipped corner yields to backdrop");
            ExpectHit(app,backdrop,bounds,shape,true,c,"squircle discriminator receives input");
            ExpectHit(app,backdrop,bounds,inner,true,c,"inside receives input");
            ExpectHit(app,backdrop,bounds,outsideBox,false,c,"outside box yields to backdrop");
            proof.RegionSamples+=2;
            proof.HitSamples+=4;
        }
    }
    public static Proof Check(IntPtr app,int process,string directory,string name) {
        IntPtr old=SetThreadDpiAwarenessContext(new IntPtr(-4));
        if(old==IntPtr.Zero) throw new InvalidOperationException("Could not use physical Per-Monitor V2 coordinates for native outline QA.");
        IntPtr region=IntPtr.Zero;
        try {
            Rectangle bounds=Bounds(app);
            RequireApp(app,process,bounds);
            var dpi=GetDpiForWindow(app);
            var proof=new Proof { Width=bounds.Width,Height=bounds.Height,Dpi=(int)dpi,RadiusPixels=(int)Math.Round(24.0*dpi/96.0,MidpointRounding.AwayFromZero) };
            if(dpi<96 || dpi>480 || proof.Width<100 || proof.Height<100 || proof.Width>2000 || proof.Height>2000 ||
                proof.Width<2*proof.RadiusPixels+10 || proof.Height<2*proof.RadiusPixels+10)
                throw new InvalidOperationException("Native QA window geometry/DPI is outside the supported capture range.");
            var area=Rectangle.Inflate(bounds,Margin,Margin);
            var info=new MONITORINFO { Size=(uint)Marshal.SizeOf(typeof(MONITORINFO)) };
            if(!GetMonitorInfo(MonitorFromWindow(app,2),ref info) || !Rect(info.Work).Contains(area))
                throw new InvalidOperationException("Cannot fit the app and synthetic margin wholly inside one current monitor work area.");
            region=CreateRectRgn(0,0,0,0);
            if(region==IntPtr.Zero || GetWindowRgn(app,region)!=3) // COMPLEXREGION, not merely round CSS or a rectangle
                throw new InvalidOperationException("The real main HWND has no complex shaped window region.");
            CompareRegion(region,proof);
            using(var backdrop=new Surface(area)) {
                if(!backdrop.Wait() || Bounds(backdrop.Handle)!=area)
                    throw new InvalidOperationException("Could not establish the exact synthetic compositor surface ("+(backdrop.Failure??"viewport or timeout")+").");
                var colors=new[] { Color.FromArgb(17,97,184), Color.FromArgb(231,63,96) };
                string[] ids={"blue","rose"};
                for(int i=0;i<colors.Length;i++) {
                    backdrop.Paint(colors[i]);
                    if(!SetWindowPos(backdrop.Handle,Topmost,0,0,0,0,RestackOnly)) throw new InvalidOperationException("Could not present the synthetic bare reference.");
                    WaitPaint();
                    RequireApp(app,process,bounds);
                    if(Hit(bounds.X+bounds.Width/2,bounds.Y+bounds.Height/2)!=backdrop.Handle)
                        throw new InvalidOperationException("Bare reference did not cover the exact app crop.");
                    using(var bare=Capture(area)) {
                        if(!SetWindowPos(backdrop.Handle,NotTopmost,0,0,0,0,RestackOnly) ||
                           !SetWindowPos(backdrop.Handle,app,0,0,0,0,RestackOnly))
                            throw new InvalidOperationException("Could not place synthetic backdrop directly below the exact app.");
                        WaitPaint();
                        RequireApp(app,process,bounds);
                        CompareHits(app,backdrop.Handle,bounds,region,proof);
                        if(Hit(bounds.X+bounds.Width/2,bounds.Y+bounds.Height/2)!=app)
                            throw new InvalidOperationException("App compositor crop is obscured.");
                        using(var front=Capture(area)) {
                            proof.ComparedExteriorPixelsPerBackdrop=ValidatePixels(bare,front,colors[i],proof);
                            RequireApp(app,process,bounds);
                            bare.Save(Path.Combine(directory,"outline-"+name+"-"+ids[i]+"-bare.png"),ImageFormat.Png);
                            front.Save(Path.Combine(directory,"outline-"+name+"-"+ids[i]+"-window.png"),ImageFormat.Png);
                        }
                    }
                }
            }
            return proof;
        } finally {
            if(region!=IntPtr.Zero) DeleteObject(region);
            SetThreadDpiAwarenessContext(old);
        }
    }
}
'@
    }
    $proof = [MdlNativeOutlineQa]::Check($Hwnd,$ProcessId,$out,$Name)
    Write-Host "PASS: $Name native $($proof.Width)x$($proof.Height) HWND at $($proof.Dpi) DPI; 24 CSS px exponent-4 region ($($proof.RadiusPixels) px); $($proof.RegionSamples) region checks, $($proof.HitSamples) native hit tests, $($proof.ComparedExteriorPixelsPerBackdrop) exterior pixels per blue/rose compositor reference."
    Write-Host 'LIMIT: synthetic solid backgrounds verify exterior clipping and input, not Acrylic blur, physical mixed-monitor DPI, or workstation appearance.'
    return $proof
}
