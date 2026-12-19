[CmdletBinding()]
param(
    [Parameter(Mandatory=$true)][string]$PortableZip,
    [Parameter(Mandatory=$true)][string]$OutputDirectory,
    [switch]$Desktop
)
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
# The debug listener is for a single disposable process, never regular app startup.
if ($env:OS -ne 'Windows_NT' -or $env:GITHUB_ACTIONS -ne 'true' -or !$env:RUNNER_TEMP) {
    throw 'Use only on a disposable Windows CI runner.'
}
$temporaryRoot = [IO.Path]::GetFullPath($env:RUNNER_TEMP).TrimEnd('\') + '\'
$out = [IO.Path]::GetFullPath($OutputDirectory)
if (!$out.StartsWith($temporaryRoot,[StringComparison]::OrdinalIgnoreCase)) {
    throw 'QA screenshots must stay under RUNNER_TEMP.'
}
# Verify the fixed native route without opening a browser or contacting GitHub.
$repoRoot = Split-Path -Parent $PSScriptRoot
$nativeSource = Get-Content -LiteralPath (Join-Path $repoRoot 'src-tauri\src\main.rs') -Raw
if ($nativeSource -notmatch 'const\s+RELEASES\s*:\s*&str\s*=\s*"https://github\.com/nnnut-Zhou/minio-drop-link/releases"\s*;' -or
    $nativeSource -notmatch 'fn\s+open_updates\s*\(\s*\)\s*->\s*Answer<\(\)>\s*\{\s*open\(\s*RELEASES\s*\)\s*\}') {
    throw 'The fixed official Releases command or its no-argument binding changed.'
}
$zip = (Resolve-Path -LiteralPath $PortableZip).Path
$h = (Get-FileHash -LiteralPath $zip -Algorithm SHA256).Hash.ToLowerInvariant()
if ((Get-Content -LiteralPath ($zip+'.sha256') -Raw).Trim() -ne "$h  $([IO.Path]::GetFileName($zip))") {
    throw 'Portable ZIP SHA-256 did not match.'
}
$null = New-Item -ItemType Directory -Force -Path $out
$run = Join-Path $temporaryRoot ('mdl-webview-qa-' + [Guid]::NewGuid().ToString('N'))
$portable = Join-Path $run 'portable'
$local = Join-Path $run 'local'
$view = Join-Path $run 'view'
$process = $null
$socket = $null
$hasBackdrop = $false
$script:sequence = 0

function Property($value,[string]$name) {
    if ($null -eq $value) { return $null }
    $p = $value.PSObject.Properties[$name]
    if ($null -ne $p) { return $p.Value }
    return $null
}
function Next-Frame($ws,[Threading.CancellationToken]$token) {
    $bytes = New-Object byte[] 32768
    $mem = [IO.MemoryStream]::new()
    try {
        do {
            $part = $ws.ReceiveAsync([ArraySegment[byte]]::new($bytes),$token).GetAwaiter().GetResult()
            if ($part.MessageType -ne [Net.WebSockets.WebSocketMessageType]::Text) { throw 'WebView2 debug session closed unexpectedly.' }
            $mem.Write($bytes,0,$part.Count)
            if ($mem.Length -gt 16777216) { throw 'WebView2 test response exceeded the QA limit.' }
        } while (!$part.EndOfMessage)
        return [Text.Encoding]::UTF8.GetString($mem.ToArray()) | ConvertFrom-Json
    } finally { $mem.Dispose() }
}
function Cdp([string]$method,[hashtable]$parameters=@{}) {
    $id = ++$script:sequence
    $text = @{id=$id;method=$method;params=$parameters} | ConvertTo-Json -Depth 10 -Compress
    $bytes = [Text.Encoding]::UTF8.GetBytes($text)
    $cts = [Threading.CancellationTokenSource]::new(20000)
    try {
        $null = $socket.SendAsync([ArraySegment[byte]]::new($bytes),[Net.WebSockets.WebSocketMessageType]::Text,$true,$cts.Token).GetAwaiter().GetResult()
        while ($true) {
            $message = Next-Frame $socket $cts.Token
            if ((Property $message 'id') -eq $id) {
                if ($null -ne (Property $message 'error')) { throw "WebView2 DevTools rejected QA step $method." }
                return Property $message 'result'
            }
        }
    } finally { $cts.Dispose() }
}
function Evaluate([string]$js) {
    $result = Cdp 'Runtime.evaluate' @{expression=$js;returnByValue=$true;awaitPromise=$true}
    if ($null -ne (Property $result 'exceptionDetails')) { throw 'Own-renderer QA script failed.' }
    return Property (Property $result 'result') 'value'
}
function Await-UI([string]$condition,[string]$name) {
    for ($i=0;$i -lt 75;$i++) {
        if (Evaluate $condition) { return }
        Start-Sleep -Milliseconds 140
    }
    throw "WebView2 did not reach $name."
}
function Tap-Key([string]$key,[string]$code,[int]$vk) {
    $null = Cdp 'Input.dispatchKeyEvent' @{type='rawKeyDown';key=$key;code=$code;windowsVirtualKeyCode=$vk;nativeVirtualKeyCode=$vk}
    $null = Cdp 'Input.dispatchKeyEvent' @{type='keyUp';key=$key;code=$code;windowsVirtualKeyCode=$vk;nativeVirtualKeyCode=$vk}
}
function Select-Theme([string]$theme) {
    # The settings form contains several picker buttons; locate the theme by UI structure
    # rather than relying on Windows PowerShell's decoding of a Chinese source file.
    $null = Evaluate "Array.from(document.querySelectorAll('form .choice')).slice(-2)[0].focus(); true"
    Tap-Key 'ArrowDown' 'ArrowDown' 40
    Await-UI "document.querySelectorAll('[role=listbox] [role=option]').length === 3" 'open theme picker'
    $null = Evaluate "document.querySelectorAll('[role=listbox] [role=option]')[$(if($theme -eq 'dark'){2}else{1})].click(); true"
    Await-UI "document.documentElement.dataset.theme==='$theme' && !document.querySelector('[role=listbox]')" "$theme theme"
}
function Capture-Web([string]$name) {
    $result = Cdp 'Page.captureScreenshot' @{format='png';fromSurface=$true;captureBeyondViewport=$false}
    $data = [Convert]::FromBase64String((Property $result 'data'))
    if ($data.Length -lt 1100 -or $data[0] -ne 137 -or $data[1] -ne 80) { throw "Empty WebView2 screenshot $name." }
    [IO.File]::WriteAllBytes((Join-Path $out "$name.png"),$data)
}
function Capture-VerifiedDesktop([string]$name) {
    if (!$hasBackdrop) { return }
    $process.Refresh()
    if (!$process.MainWindowHandle) { return }
    # Crop only the app window and its synthetic margin, not the user's desktop.
    $path = Join-Path $out "$name.png"
    if ([MdlQaBackdrop]::WriteWindow($process.MainWindowHandle,$path)) {
        Write-Output "Captured desktop compositor output over the synthetic backdrop: $name."
    } else { Write-Output "LIMIT: compositor/foreground verification unavailable for $name; only WebView2 pixels are included." }
}

if ($Desktop) {
    Add-Type -ReferencedAssemblies @('System.dll','System.Drawing.dll','System.Windows.Forms.dll') -TypeDefinition @'
using System;
using System.Drawing;
using System.Drawing.Drawing2D;
using System.Drawing.Imaging;
using System.Runtime.InteropServices;
using System.Threading;
using System.Windows.Forms;

public sealed class MdlQaBackdrop : Form {
    private static readonly Color Marker = Color.FromArgb(11, 37, 70);
    private static readonly ManualResetEvent Ready = new ManualResetEvent(false);
    private static MdlQaBackdrop instance;
    private static Thread thread;
    private static volatile bool available;
    [StructLayout(LayoutKind.Sequential)] private struct RECT { public int left, top, right, bottom; }
    [DllImport("user32.dll")] private static extern bool GetWindowRect(IntPtr window, out RECT r);
    [DllImport("user32.dll")] private static extern bool SetForegroundWindow(IntPtr window);
    [DllImport("user32.dll")] private static extern bool SetWindowPos(IntPtr h, IntPtr after, int x, int y, int cx, int cy, uint flags);
    private MdlQaBackdrop() {
        BackColor=Marker; StartPosition=FormStartPosition.Manual; Bounds=Screen.PrimaryScreen.WorkingArea;
        ShowInTaskbar=false; FormBorderStyle=FormBorderStyle.None;
        Shown += (s,e) => { available=true; Ready.Set(); };
    }
    protected override bool ShowWithoutActivation { get { return true; } }
    protected override CreateParams CreateParams {
        get { var p=base.CreateParams; p.ExStyle |= 0x08000080; return p; }
    }
    protected override void OnPaint(PaintEventArgs e) {
        e.Graphics.Clear(Marker);
        e.Graphics.SmoothingMode=SmoothingMode.AntiAlias;
        int wide=ClientSize.Width,high=ClientSize.Height;
        using(var brush=new SolidBrush(Color.FromArgb(242,120,122))) e.Graphics.FillEllipse(brush,wide/6,high/5,wide/3,high/4);
        using(var brush=new SolidBrush(Color.FromArgb(103,183,165))) e.Graphics.FillEllipse(brush,wide/3,high*2/5,wide/2,high/3);
        using(var brush=new SolidBrush(Color.FromArgb(244,196,117))) e.Graphics.FillEllipse(brush,wide/4,high*3/5,wide/4,high/4);
    }
    public static bool Start() {
        thread=new Thread(() => { try { instance=new MdlQaBackdrop(); Application.Run(instance); } catch { Ready.Set(); } });
        thread.IsBackground=true; thread.SetApartmentState(ApartmentState.STA); thread.Start();
        return Ready.WaitOne(5000) && available;
    }
    public static void StopBackdrop() {
        if(instance!=null && instance.IsHandleCreated && !instance.IsDisposed)
            instance.BeginInvoke((Action)(() => instance.Close()));
        if(thread!=null) thread.Join(2000);
    }
    private static bool Known(Color c) {
        return c.ToArgb()==Marker.ToArgb() || (c.R==242 && c.G==120 && c.B==122)
            || (c.R==103 && c.G==183 && c.B==165) || (c.R==244 && c.G==196 && c.B==117);
    }
    public static bool WriteWindow(IntPtr handle,string file) {
        if(instance==null || !Ready.WaitOne(0)) return false;
        RECT r;
        if(!GetWindowRect(handle,out r)) return false;
        var area=Rectangle.FromLTRB(r.left-6,r.top-6,r.right+6,r.bottom+6);
        if(area.Width<100 || area.Height<60 || !Screen.PrimaryScreen.WorkingArea.Contains(area)) return false;
        SetWindowPos(handle,IntPtr.Zero,0,0,0,0,0x13); // move to top without changing bounds
        SetForegroundWindow(handle);
        Thread.Sleep(230);
        using(var bitmap=new Bitmap(area.Width,area.Height))
        using(var g=Graphics.FromImage(bitmap)){
            try{g.CopyFromScreen(area.Location,Point.Empty,area.Size);}
            catch(System.ComponentModel.Win32Exception){return false;}
            // Save only if all exterior samples actually show our synthetic backdrop and the
            // center is not merely the same synthetic backdrop without an app window.
            int w=bitmap.Width,h=bitmap.Height;
            if(!Known(bitmap.GetPixel(0,0))||!Known(bitmap.GetPixel(w-1,0))
               ||!Known(bitmap.GetPixel(0,h-1))||!Known(bitmap.GetPixel(w-1,h-1))
               ||Known(bitmap.GetPixel(w/2,h/2))) return false;
            bitmap.Save(file,ImageFormat.Png);
            return true;
        }
    }
}
'@
}

try {
    foreach($p in @($portable,$local,$view)) { $null = New-Item -ItemType Directory -Force -Path $p }
    Expand-Archive -LiteralPath $zip -DestinationPath $portable -Force
    if ($Desktop) { $hasBackdrop = [MdlQaBackdrop]::Start() }
    $exe = Join-Path $portable 'MinioDropLink.exe'
    $free = [Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback,0)
    $free.Start()
    try { $port = $free.LocalEndpoint.Port } finally { $free.Stop() }
    $launch = [Diagnostics.ProcessStartInfo]::new($exe)
    $launch.UseShellExecute = $false
    $launch.WorkingDirectory = $portable
    # Ignore an inherited developer override; use a new data directory and loopback only.
    $launch.EnvironmentVariables['LOCALAPPDATA'] = $local
    $launch.EnvironmentVariables['WEBVIEW2_USER_DATA_FOLDER'] = $view
    $launch.EnvironmentVariables['WEBVIEW2_ADDITIONAL_BROWSER_ARGUMENTS'] = "--remote-debugging-port=$port --remote-debugging-address=127.0.0.1"
    $launch.EnvironmentVariables.Remove('WEBVIEW2_PIPE_FOR_SCRIPT_DEBUGGER')
    $launch.EnvironmentVariables.Remove('MINIODROPLINK_UPGRADE_QA')
    $process = [Diagnostics.Process]::Start($launch)
    $page = $null
    for ($i=0;$i -lt 60;$i++) {
        if ($process.HasExited) { throw "The portable app exited before its WebView2 entry point ($($process.ExitCode))." }
        try {
            $entries = @((Invoke-WebRequest -Uri "http://127.0.0.1:$port/json/list" -UseBasicParsing -TimeoutSec 2).Content | ConvertFrom-Json)
            $page = $entries | Where-Object { $_.type -eq 'page' -and $_.url -match '^https?://tauri\.localhost(/|$)' } | Select-Object -First 1
            if ($page) { break }
        } catch {}
        Start-Sleep -Milliseconds 250
    }
    if (!$page) { throw 'The real portable WebView2 page was not reachable on the isolated loopback listener.' }
    $listeners = @(Get-NetTCPConnection -State Listen -LocalPort $port)
    if (!$listeners.Count -or @($listeners | Where-Object LocalAddress -NotIn @('127.0.0.1','::1')).Count) {
        throw 'Refusing to attach: the debug listener is not loopback-only.'
    }
    $dest = [Uri]$page.webSocketDebuggerUrl
    if ($dest.Scheme -ne 'ws' -or $dest.Host -ne '127.0.0.1' -or $dest.Port -ne $port) { throw 'Unexpected debug websocket origin.' }
    $socket = [Net.WebSockets.ClientWebSocket]::new()
    $cts = [Threading.CancellationTokenSource]::new(8000)
    try { $null = $socket.ConnectAsync($dest,$cts.Token).GetAwaiter().GetResult() } finally { $cts.Dispose() }

    Await-UI "!!document.querySelector('.empty .primary') && !document.querySelector('.drop')" 'clean first-run state'
    Capture-Web '01-first-run-webview'
    Capture-VerifiedDesktop '01-first-run-windows'

    $null = Evaluate "document.querySelector('.empty .primary').click(); true"
    Await-UI "!!document.querySelector('.settings input[name=upload]') && document.querySelector('.settings button.update')?.textContent.trim()==='\u67e5\u770b\u66f4\u65b0'" 'template settings and accessible update button'
    'PASS: actual WebView2 renders the update control; the no-argument Rust command is wired to the fixed official Releases page. No external navigation performed.'
    Select-Theme 'light'
    Capture-Web '02-settings-light-webview'
    Capture-VerifiedDesktop '02-settings-light-windows'

    $null = Evaluate "Array.from(document.querySelectorAll('form .choice')).slice(-2)[0].focus(); true"
    Tap-Key 'ArrowDown' 'ArrowDown' 40
    Await-UI "!!document.querySelector('[role=listbox] button:focus')" 'keyboard focus inside the listbox'
    if (!(Evaluate "(()=>{let a=Array.from(document.querySelectorAll('form .choice')).slice(-2)[0].getBoundingClientRect(),p=document.querySelector('[role=listbox]').getBoundingClientRect();return Math.abs(a.left-p.left)<=2&&Math.abs(a.width-p.width)<=2&&p.top>=0&&p.bottom<=innerHeight+1;})()")) { throw 'The theme popup did not align to its field or stay in the viewport.' }
    Capture-Web '03-theme-picker-light-webview'
    Tap-Key 'Escape' 'Escape' 27
    Await-UI "!document.querySelector('[role=listbox]') && !!document.querySelector('.settings') && document.activeElement===Array.from(document.querySelectorAll('form .choice')).slice(-2)[0]" 'Escape returns focus to the picker without closing settings'
    Select-Theme 'dark'
    Capture-Web '04-settings-dark-webview'
    Capture-VerifiedDesktop '04-settings-dark-windows'

    $null = Cdp 'Emulation.setDeviceMetricsOverride' @{width=418;height=430;deviceScaleFactor=1.5;mobile=$false}
    try {
        $null = Evaluate "document.querySelector('.settings .primary').scrollIntoView({block:'end'}); true"
        Await-UI "(()=>{const r=document.querySelector('.settings .primary').getBoundingClientRect();return r.bottom<=innerHeight+1&&r.top>=0;})()" 'short viewport still scrolls to Save'
        Capture-Web '05-short-viewport-simulated-150-webview'
    } finally { $null = Cdp 'Emulation.clearDeviceMetricsOverride' }
    "PASS: actual portable Tauri/WebView2 entry, clean first launch, light/dark settings, keyboard/focus and popup alignment, simulated 1.5 device scale and short viewport."
    'LIMIT: WebView2 screenshots do not measure native mixed-monitor DPI or physical wallpaper blur. Desktop screenshots, when included, are CI compositor captures over a synthetic background.'
} finally {
    if ($socket) { $socket.Dispose() }
    if ($process) {
        if (!$process.HasExited) {
            Stop-Process -Id $process.Id -Force -ErrorAction SilentlyContinue
            $null = $process.WaitForExit(8000)
        }
        $process.Dispose()
    }
    if ($Desktop) { [MdlQaBackdrop]::StopBackdrop() }
    if (Test-Path -LiteralPath $run) {
        # A terminated WebView2 child can retain its own isolated profile briefly.
        Remove-Item -LiteralPath $run -Recurse -Force -ErrorAction SilentlyContinue
    }
}
