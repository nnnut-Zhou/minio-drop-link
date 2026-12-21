[CmdletBinding()]
param(
    [Parameter(Mandatory=$true)][string]$PortableZip,
    [Parameter(Mandatory=$true)][string]$OutputDirectory,
    [switch]$Desktop,
    [switch]$HistoryFixture,
    [switch]$HistoryOnly,
    [switch]$FocusedPolish,
    [switch]$ConnectionOnly,
    [switch]$GlassProbe,
    [ValidateSet('off','accent','blur','preview')][string]$GlassMode = 'off'
)
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
if ($GlassProbe -and !$Desktop) { throw '-GlassProbe requires -Desktop.' }
if ($HistoryOnly -and (!$Desktop -or !$HistoryFixture -or $GlassProbe)) { throw '-HistoryOnly requires -Desktop -HistoryFixture and cannot be combined with -GlassProbe.' }
if ($FocusedPolish -and (!$Desktop -or !$HistoryFixture -or $HistoryOnly -or $GlassProbe)) { throw '-FocusedPolish requires -Desktop -HistoryFixture and no other mode.' }
# The debug listener is for a single disposable process, never regular app startup.
if ($env:OS -ne 'Windows_NT' -or $env:GITHUB_ACTIONS -ne 'true' -or !$env:RUNNER_TEMP) {
    throw 'Use only on a disposable Windows CI runner.'
}
$temporaryRoot = [IO.Path]::GetFullPath($env:RUNNER_TEMP).TrimEnd('\') + '\'
$out = [IO.Path]::GetFullPath($OutputDirectory)
if (!$out.StartsWith($temporaryRoot,[StringComparison]::OrdinalIgnoreCase)) {
    throw 'QA screenshots must stay under RUNNER_TEMP.'
}
if ($ConnectionOnly -and (!$Desktop -or $HistoryOnly -or $HistoryFixture -or $FocusedPolish -or $GlassProbe -or $env:RUNNER_ENVIRONMENT -ne 'github-hosted' -or $env:MDL_CONN_UPLOAD -notmatch '^http://127\.0\.0\.1:[0-9]+ without opening a browser or contacting GitHub.
$repoRoot = Split-Path -Parent $PSScriptRoot
. (Join-Path $PSScriptRoot 'test-tauri-outline.ps1')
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
$restoreClientMotion = $null
$script:sequence = 0
$script:qaBrandOffsetDip = $null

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
    # Appearance is now a General setting, not part of the template form.
    $null = Evaluate "document.querySelector('.settings button[aria-label='+JSON.stringify(String.fromCodePoint(0x5916,0x89c2))+']').focus(); true"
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
    if ([MdlQaBackdrop]::WriteWindow($process.MainWindowHandle,$process.Id,$path)) {
        Write-Output "Captured desktop compositor output over the synthetic backdrop: $name."
    } else { Write-Output "LIMIT: compositor/foreground verification unavailable for $name (reason: $([MdlQaBackdrop]::CaptureFailure())); only WebView2 pixels are included." }
}

$http = $null
$releaseCheck = [ordered]@{ hwnd=$false; portFile=$false; port=0; ipv4=0; ipv6=0; otherAddress=0; ownerVerified=$false; versionHttp=0; listHttp=0; targets=0; appTarget=$false; lastError='none' }
$other = @([Diagnostics.Process]::GetProcessesByName('MinioDropLink'))
foreach ($p in $other) { $p.Dispose() }
if ($other.Count) { throw 'Another MinioDropLink instance is running; the QA script will not inspect it.' }

function Read-ActiveDevToolsPort {
    # Microsoft/vscode-js-debug uses this path for a disposable WebView2 profile.
    foreach ($file in @((Join-Path $view 'EBWebView\DevToolsActivePort'),(Join-Path $view 'DevToolsActivePort'))) {
        $meta = Get-Item -LiteralPath $file -ErrorAction SilentlyContinue
        if (!$meta -or $meta.PSIsContainer -or $meta.Length -gt 256 -or
            ($meta.Attributes -band [IO.FileAttributes]::ReparsePoint)) { continue }
        $releaseCheck.portFile = $true
        $n = 0
        $line = Get-Content -LiteralPath $file -TotalCount 1 -ErrorAction SilentlyContinue
        if ($line -match '^[0-9]{1,5}$' -and [int]::TryParse($line,[ref]$n) -and $n -ge 1024 -and $n -le 65535) {
            return $n
        }
    }
    return 0
}
function Is-QAListenerOwner([int]$owner,[int]$appId) {
    # Query only the candidate listener process and its parent chain in this disposable runner.
    # Not a single command line, user identity or profile path is written into the diagnostic.
    if ($owner -eq $appId) { return $true }
    $row = Get-CimInstance -ClassName Win32_Process -Filter "ProcessId = $owner" -Property @('ProcessId','ParentProcessId','Name','CommandLine') -ErrorAction SilentlyContinue
    if (!$row -or $row.Name -ine 'msedgewebview2.exe') { return $false }
    if ($row.CommandLine -and $row.CommandLine.IndexOf($view,[StringComparison]::OrdinalIgnoreCase) -ge 0) { return $true }
    $parent = [int]$row.ParentProcessId
    for ($j=0;$j -lt 6 -and $parent -gt 0;$j++) {
        if ($parent -eq $appId) { return $true }
        $ancestor = Get-CimInstance -ClassName Win32_Process -Filter "ProcessId = $parent" -Property @('ParentProcessId') -ErrorAction SilentlyContinue
        if (!$ancestor) { break }
        $parent = [int]$ancestor.ParentProcessId
    }
    return $false
}
function Get-DevToolsResponse([string]$origin,[string]$resource,[string]$statusKey) {
    $response = $null
    try {
        $response = $http.GetAsync("$origin/$resource").GetAwaiter().GetResult()
        $releaseCheck[$statusKey] = [int]$response.StatusCode
        if (!$response.IsSuccessStatusCode) { return $null }
        if ($response.Content.Headers.ContentLength -gt 1048576) { throw 'Debug discovery response larger than QA limit.' }
        $raw = $response.Content.ReadAsStringAsync().GetAwaiter().GetResult()
        if ($raw.Length -gt 1048576) { throw 'Debug discovery response larger than QA limit.' }
        return ConvertFrom-Json -InputObject $raw
    } catch {
        # Only a type, never HTTP bodies, page URLs, websocket IDs or exception text.
        $releaseCheck.lastError = $_.Exception.GetBaseException().GetType().Name
        return $null
    } finally { if ($response) { $response.Dispose() } }
}
function Is-QAPage($item) {
    $kind = Property $item 'type'
    if ($kind -notin @('page','webview')) { return $false }
    $u = $null
    if (![Uri]::TryCreate((Property $item 'url'),[UriKind]::Absolute,[ref]$u)) { return $false }
    return ($u.IsDefaultPort -and !$u.UserInfo -and !$u.Query -and !$u.Fragment -and $u.AbsolutePath -in @('/','/index.html') -and
        (($u.Scheme -in @('http','https') -and $u.Host -eq 'tauri.localhost') -or
         ($u.Scheme -eq 'tauri' -and $u.Host -eq 'localhost')))
}
function Runtime-Version {
    $edge = 'Microsoft\EdgeUpdate\Clients\{F3017226-FE2A-4295-8BDF-00C3A9A7E4C5}'
    foreach ($reg in @("HKCU:\SOFTWARE\$edge","HKLM:\SOFTWARE\WOW6432Node\$edge","HKLM:\SOFTWARE\$edge")) {
        $o = Get-ItemProperty -LiteralPath $reg -Name pv -ErrorAction SilentlyContinue
        $v = Property $o 'pv'
        if ($v -match '^[0-9]+(\.[0-9]+){3}$') { return $v }
    }
    return 'unknown'
}
function Native-Label([int[]]$points) { return (-join ([char[]]$points)) }
function Wait-NativeUI([scriptblock]$probe,[string]$description,[int]$Attempts=35) {
    $last = 'none'
    for ($attempt=0;$attempt -lt $Attempts;$attempt++) {
        if ($process.HasExited) { throw "The portable app exited while awaiting $description." }
        try { $observed = & $probe; if ($observed) { return $observed } }
        catch { $last = $_.Exception.GetBaseException().GetType().Name }
        Start-Sleep -Milliseconds 150
    }
    throw "Native UIA did not reach $description (last interop error: $last)."
}
function Find-NativeUI([string]$label,$type,[switch]$Focusable,$within=$null) {
    $root = $within
    if (!$root) { $root = [Windows.Automation.AutomationElement]::FromHandle($script:nativeQaWindow) }
    if (!$root) { return $null }
    $conditions = @([Windows.Automation.PropertyCondition]::new([Windows.Automation.AutomationElement]::NameProperty,$label))
    if ($type) { $conditions += [Windows.Automation.PropertyCondition]::new([Windows.Automation.AutomationElement]::ControlTypeProperty,$type) }
    if ($Focusable) {
        $conditions += [Windows.Automation.PropertyCondition]::new([Windows.Automation.AutomationElement]::IsKeyboardFocusableProperty,$true)
    }
    $condition = if ($conditions.Count -eq 1) { $conditions[0] } else {
        [Windows.Automation.AndCondition]::new([Windows.Automation.Condition[]]$conditions)
    }
    return $root.FindFirst([Windows.Automation.TreeScope]::Descendants,$condition)
}
function Is-NativeFocus($element) {
    $current = [Windows.Automation.AutomationElement]::FocusedElement
    return ($null -ne $element -and $null -ne $current -and [Windows.Automation.Automation]::Compare($element,$current))
}
function Optional-ScrollNative($element) {
    $pattern = $null
    if ($element.TryGetCurrentPattern([Windows.Automation.ScrollItemPattern]::Pattern,[ref]$pattern)) { $pattern.ScrollIntoView() }
}
function Send-NativeKey([string]$key,[switch]$QuietValue) {
    if ($process.HasExited -or ![MdlQaBackdrop]::HasExactForeground($script:nativeQaWindow,$process.Id)) {
        if ($QuietValue) { throw 'Refusing to send protected QA text outside the exact launched test HWND.' }
        throw "Refusing to send key $key because the exact launched test HWND is not foreground."
    }
    try {
        [Windows.Forms.SendKeys]::SendWait($key)
    } catch {
        if ($QuietValue) { throw 'Could not enter protected QA text in the owned test window.' }
        throw
    }
}
function Click-ExactNativeControl($control,[string]$description) {
    if (!(Is-NativeVisibleRect $control) -or ![MdlQaBackdrop]::FocusExact($script:nativeQaWindow,$process.Id)) {
        throw "The exact $description is not safe to click."
    }
    $bounds = $control.Current.BoundingRectangle
    if (![MdlQaBackdrop]::ClickExact($script:nativeQaWindow,$process.Id,[int]($bounds.Left+$bounds.Width/2),[int]($bounds.Top+$bounds.Height/2))) {
        throw "No click was sent outside the owned window for $description."
    }
}
function Native-Frame([string]$name) {
    if ($process.HasExited -or ![MdlQaBackdrop]::HasExactForeground($script:nativeQaWindow,$process.Id)) {
        throw 'Cannot capture a native QA frame without the exact test HWND in foreground.'
    }
    if (![MdlQaBackdrop]::WriteWindow($script:nativeQaWindow,$process.Id,(Join-Path $out "$name.png"))) {
        throw "Native capture $name did not verify the synthetic compositor backdrop (reason: $([MdlQaBackdrop]::CaptureFailure()))."
    }
    Write-Output "Captured verified Windows compositor frame: $name."
}
function Header-Lightness([string]$name) {
    $image = [Drawing.Bitmap]::new((Join-Path $out "$name.png"))
    try {
        $samples = @()
        for ($x=[int]($image.Width*0.48);$x -lt [int]($image.Width*0.65);$x+=3) {
            for ($y=19;$y -lt 35;$y+=3) {
                $c = $image.GetPixel($x,$y)
                $samples += (0.2126*$c.R + 0.7152*$c.G + 0.0722*$c.B)
            }
        }
        $median = ($samples | Sort-Object)[[int][Math]::Floor($samples.Count/2)]
        return [int][Math]::Round($median)
    } finally { $image.Dispose() }
}
function Is-NativeVisibleRect($element) {
    if (!$element -or $element.Current.IsOffscreen) { return $false }
    $r = $element.Current.BoundingRectangle
    $w = [MdlQaBackdrop]::AppBounds($script:nativeQaWindow)
    return (!$r.IsEmpty -and $r.Width -gt 2 -and $r.Height -gt 2 -and
        $r.Left -ge ($w.Left-2) -and $r.Right -le ($w.Right+2) -and $r.Top -ge ($w.Top-2) -and $r.Bottom -le ($w.Bottom+2))
}
function Current-ThemePicker { return Find-NativeUI $labelTheme ([Windows.Automation.ControlType]::List) }
function Current-ThemeTrigger { return Find-NativeUI $labelTheme ([Windows.Automation.ControlType]::Button) -Focusable }
function Current-UpdateButton { return Find-NativeUI $labelUpdate ([Windows.Automation.ControlType]::Button) }
function Current-AboutButton { return Find-NativeUI $labelAbout ([Windows.Automation.ControlType]::Button) }
function Open-NativeThemePicker([switch]$Record,[string]$Prefix="motion-open") {
    # After choosing General the heading takes focus. Open from the exact
    # visible button with native pointer input; exercise navigation inside the
    # real listbox separately via Home, arrows, Enter and Escape.
    try {
        if (!$Record) {
            $trigger = Wait-NativeUI {
                $control = Current-ThemeTrigger
                if (Is-NativeVisibleRect $control) { $control }
            } 'visible appearance button'
            Click-ExactNativeControl $trigger 'appearance button'
        } else {
            if ($process.HasExited -or ![MdlQaBackdrop]::FocusExact($script:nativeQaWindow,$process.Id)) {
                throw 'Could not foreground the owned test window for appearance motion.'
            }
            $trigger = Wait-NativeUI {
                $control = Current-ThemeTrigger
                if (Is-NativeVisibleRect $control) { $control }
            } 'visible appearance button for recording'
            $r = $trigger.Current.BoundingRectangle
            $x = [int][Math]::Floor($r.Left + $r.Width / 2)
            $y = [int][Math]::Floor($r.Top + $r.Height / 2)
            if (![MdlQaBackdrop]::RecordExact($script:nativeQaWindow,$process.Id,$x,$y,(Join-Path $out $Prefix),$false)) {
                throw 'Could not record appearance motion in the owned test window.'
            }
        }
        $menu = Wait-NativeUI { Current-ThemePicker } 'appearance listbox after verified pointer activation'
        $null = Wait-NativeUI {
            $observed = Current-ThemePicker
            if ($observed) {
                (Is-NativeFocus $observed) -or
                (Is-NativeFocus (Find-NativeUI $labelSystem $null -within $observed)) -or
                (Is-NativeFocus (Find-NativeUI $labelLight $null -within $observed)) -or
                (Is-NativeFocus (Find-NativeUI $labelDark $null -within $observed))
            }
        } 'native focus on the listbox or its active descendant'
        return (Current-ThemePicker)
    } catch {
        $failure = $_
        try { Capture-VerifiedDesktop "06-$Prefix-appearance-diagnostic" } catch {}
        throw $failure
    }
}
function Native-WidthMatches([int]$expectedDip) {
    $area = [MdlQaBackdrop]::AppBounds($script:nativeQaWindow)
    $dpi = [MdlQaBackdrop]::WindowDpi($script:nativeQaWindow)
    if ($area.IsEmpty -or $dpi -le 0) { return $false }
    $scale = $dpi / 96.0
    $work = [Windows.Forms.Screen]::FromHandle($script:nativeQaWindow).WorkingArea
    $targetPx = [Math]::Min([Math]::Round($expectedDip*$scale),$work.Width - 2*[Math]::Round(7*$scale))
    return ([Math]::Abs($area.Width-$targetPx) -le 2 -and $work.Contains($area))
}
function Native-SettingsBoundsMatch {
    if (!(Native-WidthMatches 430)) { return $false }
    $p=$script:nativeQaWindow
    $scale=[MdlQaBackdrop]::WindowDpi($p)/96.0
    if($scale -le 0){return $false}
    $work=[Windows.Forms.Screen]::FromHandle($p).WorkingArea
    $limit=[Math]::Max(1,$work.Height-2*[Math]::Round(7*$scale))
    $target=[Math]::Min([Math]::Ceiling(496*$scale),$limit)
    return ([Math]::Abs([MdlQaBackdrop]::AppBounds($p).Height-$target) -le 2)
}
function Wait-NativeFixedSettings([string]$Page) {
    $null=Wait-NativeUI { Native-SettingsBoundsMatch } "$Page matches the fixed 430 by 496 DIP Settings host (clamped to the work area)" 60
}
function Assert-NativeBrandEdge([string]$Frame) {
    # Brand is a decorative SVG, not an accessible element. Read the actual
    # lavender mark from the already verified app-owned compositor frame.
    $p=$script:nativeQaWindow
    $app=[MdlQaBackdrop]::AppBounds($p)
    $scale=[MdlQaBackdrop]::WindowDpi($p)/96.0
    if($app.IsEmpty -or $scale -le 0){throw "No native app bounds when measuring brand in $Frame."}
    $ink=[MdlQaBackdrop]::ReadInk((Join-Path $out "$Frame.png"),$app,
        $app.Left+2*$scale,$app.Top+3*$scale,$app.Left+54*$scale,$app.Top+56*$scale,$scale,$true)
    if(!$ink -or $ink.Pixels -lt 40 -or $ink.Width/$scale -lt 15 -or $ink.Width/$scale -gt 27){
        throw "Could not find the expected painted top-left brand in $Frame."
    }
    $left=($ink.CenterX-($ink.Width/2)-$app.Left)/$scale
    if($null -eq $script:qaBrandOffsetDip){$script:qaBrandOffsetDip=$left}
    if($left -lt 13 -or $left -gt 18 -or [Math]::Abs($left-$script:qaBrandOffsetDip) -gt 2){
        throw ('The painted top-left brand moved in {0}: edge={1:F2} DIP; original={2:F2} DIP.' -f $Frame,$left,$script:qaBrandOffsetDip)
    }
    Write-Host ('PASS: actual top-left brand in {0} starts {1:F2} DIP from the same native window edge (baseline {2:F2} DIP).' -f
        $Frame,$left,$script:qaBrandOffsetDip)
}
function Native-ClosedPicker {
    $closePreference = Native-Label @(0x5173,0x95ed,0x754c,0x9762,0x65f6)
    return (!(Current-ThemePicker) -and (Is-NativeFocus (Current-ThemeTrigger)) -and
        (Find-NativeUI $closePreference $null -Focusable) -and !(Current-AboutButton))
}
function Check-NativePickerGeometry($picker,[string]$themeName) {
    $trigger = Current-ThemeTrigger
    if (!(Is-NativeVisibleRect $trigger) -or !(Is-NativeVisibleRect $picker)) {
        throw "$themeName appearance trigger or listbox is outside the viewport."
    }
    $r = $trigger.Current.BoundingRectangle
    $p = $picker.Current.BoundingRectangle
    if ([Math]::Abs($r.Left-$p.Left) -gt 4 -or [Math]::Abs($r.Width-$p.Width) -gt 4) {
        throw "$themeName appearance menu did not match the trigger's horizontal bounds."
    }
    foreach ($label in @($labelSystem,$labelLight,$labelDark)) {
        if (!(Is-NativeVisibleRect (Find-NativeUI $label $null -within $picker))) {
            throw "One $themeName appearance option is outside the viewport."
        }
    }
    Write-Output "Verified aligned, fully in-viewport $themeName native listbox with three visible options."
}
function Verify-NativeConnectionModal {
    if (!$hasBackdrop) { throw 'A disposable test backdrop is required.' }
    Add-Type -AssemblyName UIAutomationClient,UIAutomationTypes
    $script:nativeQaWindow = Wait-NativeUI {
        $process.Refresh()
        $h = $process.MainWindowHandle
        if ($h -ne [IntPtr]::Zero -and [MdlQaBackdrop]::IsWindowVisible($h)) { $h }
    } 'packaged HWND' 90
    $button = [Windows.Automation.ControlType]::Button
    $add = Native-Label @(0x6dfb,0x52a0,0x4e0a,0x4f20,0x6a21,0x677f)
    $upload = Native-Label @(0x4e0a,0x4f20,0x5730,0x5740)
    $download = Native-Label @(0x4e0b,0x8f7d,0x94fe,0x63a5,0x5730,0x5740)
    $connect = Native-Label @(0x6d4b,0x8bd5,0x8fde,0x63a5)
    $dialog = Native-Label @(0x8fde,0x63a5,0x6d4b,0x8bd5,0x7ed3,0x679c)
    $accept = Native-Label @(0x786e,0x5b9a)
    $passText = Native-Label @(0x4e0a,0x4f20,0x5730,0x5740,0x5df2,0x8fde,0x901a,0xff0c,0x5df2,0x786e,0x8ba4,0x6876,0x5b58,0x5728,0x3002)
    $denyText = Native-Label @(0x670d,0x52a1,0x5668,0x5df2,0x54cd,0x5e94,0xff0c,0x5f53,0x524d,0x8d26,0x53f7,0x65e0,0x6743,0x786e,0x8ba4,0x6307,0x5b9a,0x6876,0x3002)
    $addButton = Wait-NativeUI { Find-NativeUI $add $button } 'first-run Add upload template' 90
    Click-ExactNativeControl $addButton 'opening the template editor'
    Wait-NativeFixedSettings 'connection editor'
    Set-QANativeTemplateField $upload $env:MDL_CONN_UPLOAD
    Set-QANativeTemplateField $download $env:MDL_CONN_DOWNLOAD
    Set-QANativeTemplateField 'Access Key' 'fixture-access' -QuietValue
    Set-QANativeTemplateField 'Secret Key' 'fixture-secret' -QuietValue
    foreach ($bucket in @('exists-fixture','denied-fixture')) {
        Set-QANativeTemplateField 'Bucket' $bucket
        $trigger = Wait-NativeUI { Find-NativeUI $connect $button -Focusable } 'template connection trigger'
        Optional-ScrollNative $trigger
        $trigger.SetFocus()
        $null = Wait-NativeUI { Is-NativeFocus (Find-NativeUI $connect $button) } 'connection trigger focus'
        Send-NativeKey '{ENTER}'
        $null = Wait-NativeUI { Find-NativeUI $dialog $null } 'connection result dialog opens' 25
        $resultText = if ($bucket -eq 'exists-fixture') { $passText } else { $denyText }
        $null = Wait-NativeUI { Find-NativeUI $resultText $null } 'correct redacted modal result' 25
        $ackButton = Wait-NativeUI { Find-NativeUI $accept $button -Focusable } 'result acknowledgement'
        if (!(Is-NativeVisibleRect $ackButton)) { throw 'The modal confirmation was clipped.' }
        $null = Wait-NativeUI { Is-NativeFocus (Find-NativeUI $accept $button) } 'focus moves to modal'
        Wait-NativeFixedSettings 'connection modal has not resized Settings'
        Native-Frame "connection-$bucket"
        if ($bucket -eq 'exists-fixture') { Send-NativeKey '{ESC}' }
        else { Send-NativeKey '{ENTER}' }
        $null = Wait-NativeUI { !(Find-NativeUI $dialog $null) -and (Is-NativeFocus (Find-NativeUI $connect $button)) } 'dialog closes and returns keyboard focus'
    }
    if (Test-Path -LiteralPath (Join-Path $local 'MinioDropLink\templates.dat')) { throw 'Testing a draft unexpectedly saved a template.' }
    Write-Output 'PASS: real packaged Windows app ran native success and denied modal paths via the pinned mc worker, preserved window size, restored focus, and never saved the draft.'
}

function Verify-NativeQA {
    if (!$hasBackdrop) { throw 'Native UIA fallback requires the disposable QA compositor backdrop.' }
    $process.Refresh()
    $script:nativeQaWindow = $process.MainWindowHandle
    if (!$script:nativeQaWindow) { throw 'The real app has no top-level window for native QA.' }
    Add-Type -AssemblyName UIAutomationClient,UIAutomationTypes
    if (![MdlQaBackdrop]::FocusExact($script:nativeQaWindow,$process.Id)) {
        throw 'The exact test window could not be foregrounded; no keyboard input was sent.'
    }
    # Exact accessibility names, independent of Windows PowerShell 5.1 source codepage.
    $labelAdd = Native-Label @(0x6dfb,0x52a0,0x4e0a,0x4f20,0x6a21,0x677f)
    $labelDrop = Native-Label @(0x62d6,0x5165,0x6587,0x4ef6,0x6216,0x70b9,0x51fb,0x9009,0x62e9)
    $labelUpload = Native-Label @(0x4e0a,0x4f20,0x5730,0x5740)
    $labelUpdate = Native-Label @(0x67e5,0x770b,0x66f4,0x65b0)
    $labelAbout = Native-Label @(0x5173,0x4e8e)
    $labelProject = Native-Label @(0x9879,0x76ee,0x4e3b,0x9875)
    $labelTheme = Native-Label @(0x5916,0x89c2)
    $labelSystem = Native-Label @(0x8ddf,0x968f,0x7cfb,0x7edf)
    $labelLight = Native-Label @(0x6d45,0x8272)
    $labelDark = Native-Label @(0x6697,0x8272)
    $labelSave = Native-Label @(0x4fdd,0x5b58,0x6a21,0x677f)
    $add = Wait-NativeUI { Find-NativeUI $labelAdd ([Windows.Automation.ControlType]::Button) } 'first-run Add upload template button' 125
    if (!(Is-NativeVisibleRect $add) -or (Find-NativeUI $labelDrop ([Windows.Automation.ControlType]::Button))) {
        throw 'First run did not show the expected action or exposed a picker without a template.'
    }
    if ($GlassProbe) {
        if (![MdlQaBackdrop]::CaptureSplit($script:nativeQaWindow,$process.Id,(Join-Path $out "glass-$GlassMode-split"))) {
            throw "Glass $GlassMode diagnostic did not establish foreground, invariant bounds and bare reference."
        }
        Write-Output "Glass $GlassMode diagnostic: sampled actual Windows compositor against a moved synthetic split."
        return
    }
    $null = Wait-NativeUI { Native-WidthMatches 232 } 'first-run window settles at 232 DIP and fits its work area' 60
    Native-Frame '01-first-run-native'
    Assert-NativeBrandEdge '01-first-run-native'
    $homeProof = Test-TauriNativeOutline -Hwnd $script:nativeQaWindow -ProcessId $process.Id -OutputDirectory $out -Name 'first-run'
    if ([Math]::Abs($homeProof.Width / ($homeProof.Dpi/96.0) - 232) -gt 9) {
        throw 'Home did not use its expected compact native width.'
    }
    # Actual pointer on the fresh control in the exact process after outline
    # instrumentation moved the window. Do not rely on prior focus/send-key state.
    $add = Wait-NativeUI { Find-NativeUI $labelAdd ([Windows.Automation.ControlType]::Button) } 'fresh Add button after native compositor proof'
    if (!(Is-NativeVisibleRect $add) -or ![MdlQaBackdrop]::FocusExact($script:nativeQaWindow,$process.Id)) {
        throw 'The exact first-run template button was not safe to click.'
    }
    $bounds = $add.Current.BoundingRectangle
    if (![MdlQaBackdrop]::ClickExact($script:nativeQaWindow,$process.Id,[int]($bounds.Left+$bounds.Width/2),[int]($bounds.Top+$bounds.Height/2))) {
        throw 'No pointer click was sent outside the owned first-run window.'
    }
    try {
        $null = Wait-NativeUI { Find-NativeUI $labelUpload ([Windows.Automation.ControlType]::Edit) } 'first-run template editor' 60
    } catch {
        Capture-VerifiedDesktop '01-template-transition-diagnostic'
        throw
    }
    $labelBack = Native-Label @(0x8fd4,0x56de)
    $labelBackSettings = Native-Label @(0x8fd4,0x56de,0x8bbe,0x7f6e)
    $labelTemplates = Native-Label @(0x6a21,0x677f,0x7ba1,0x7406)
    $labelNew = Native-Label @(0x65b0,0x589e,0x6a21,0x677f)
    $labelGeneral = Native-Label @(0x901a,0x7528)
    $closePreference = Native-Label @(0x5173,0x95ed,0x754c,0x9762,0x65f6)
    $startupLabel = Native-Label @(0x767b,0x5f55,0x65f6,0x542f,0x52a8)
    if (!(Find-NativeUI $labelNew $null) -or
        (Current-ThemeTrigger) -or (Current-AboutButton)) {
        throw 'First-run add must directly open only the new template editor.'
    }
    Wait-NativeFixedSettings 'First-run template editor'
    $settingsProof = Test-TauriNativeOutline -Hwnd $script:nativeQaWindow -ProcessId $process.Id -OutputDirectory $out -Name 'settings'
    if ($settingsProof.Width -le $homeProof.Width + 100 -or [Math]::Abs($settingsProof.Width / ($settingsProof.Dpi/96.0) - 430) -gt 9) {
        throw 'Settings did not expand the native HWND to the expected working width.'
    }
    $shownPrefix=Native-Label @(0x663e,0x793a)
    $plainSuffix=Native-Label @(0x660e,0x6587)
    $editKind=[Windows.Automation.ControlType]::Edit
    $keyA=Wait-NativeUI { Find-NativeUI 'Access Key' $editKind -Focusable } 'masked Access Key input'
    $keyS=Wait-NativeUI { Find-NativeUI 'Secret Key' $editKind -Focusable } 'masked Secret Key input'
    if (!$keyA.Current.IsPassword -or !$keyS.Current.IsPassword) { throw 'Template keys were not both masked by default.' }
    $toggleLabel="$shownPrefix Access Key $plainSuffix"
    $keyToggle=Wait-NativeUI { Find-NativeUI $toggleLabel ([Windows.Automation.ControlType]::Button) -Focusable } 'Access Key reveal button'
    Click-ExactNativeControl $keyToggle 'reveal only Access Key in the empty synthetic editor'
    $null=Wait-NativeUI {
        $left=Find-NativeUI 'Access Key' $editKind -Focusable
        $right=Find-NativeUI 'Secret Key' $editKind -Focusable
        $left -and $right -and !$left.Current.IsPassword -and $right.Current.IsPassword
    } 'only Access Key is unmasked after clicking its reveal icon'
    Click-ExactNativeControl (Find-NativeUI $toggleLabel ([Windows.Automation.ControlType]::Button) -Focusable) 'return Access Key to masked state'
    $null=Wait-NativeUI {
        $left=Find-NativeUI 'Access Key' $editKind -Focusable
        $left -and $left.Current.IsPassword
    } 'Access Key is masked again'
    Write-Output 'PASS: actual packaged editor masks both keys and toggles one independently without entering or logging any credential.'
    $save = Wait-NativeUI { Find-NativeUI $labelSave ([Windows.Automation.ControlType]::Button) } 'Save template button'
    Optional-ScrollNative $save
    $save.SetFocus()
    $null = Wait-NativeUI {
        (Is-NativeFocus (Find-NativeUI $labelSave ([Windows.Automation.ControlType]::Button))) -and
        (Is-NativeVisibleRect (Find-NativeUI $labelSave ([Windows.Automation.ControlType]::Button)))
    } 'keyboard reaches visible Save without invoking it'
    $saveBounds = (Find-NativeUI $labelSave ([Windows.Automation.ControlType]::Button)).Current.BoundingRectangle
    $prefixLabel = Native-Label @(0x5bf9,0x8c61,0x524d,0x7f00)
    $prefixField = Wait-NativeUI { Find-NativeUI $prefixLabel ([Windows.Automation.ControlType]::Edit) } 'final template field for Save alignment'
    $fieldBounds = $prefixField.Current.BoundingRectangle
    $dpiScale = $settingsProof.Dpi / 96.0
    $templateWindow = [MdlQaBackdrop]::AppBounds($script:nativeQaWindow)
    $saveGap = ($templateWindow.Bottom - $saveBounds.Bottom) / $dpiScale
    if ($saveGap -lt 3 -or $saveGap -gt 74) {
        throw "The native form clipped Save or kept excessive blank space under it ($saveGap DIP)."
    }
    if (!(Is-NativeVisibleRect $prefixField) -or
        [Math]::Abs($saveBounds.Width / $dpiScale - 104) -gt 2 -or
        [Math]::Abs($saveBounds.Height / $dpiScale - 40) -gt 2 -or
        [Math]::Abs(($saveBounds.Right - $fieldBounds.Right) / $dpiScale) -gt 2 -or
        ($saveBounds.Top - $fieldBounds.Bottom) / $dpiScale -lt 12) {
        throw "Save target sizing, right alignment, or gap did not match: save=$saveBounds; final field=$fieldBounds; scale=$dpiScale."
    }
    Write-Output 'PASS: real Save target is 104x40 CSS pixels, aligned to the form field edge, with vertical separation and keyboard focus.'
    foreach ($hiddenExpiry in @(
        (Native-Label @(0x8fc7,0x671f,0x7b56,0x7565)),
        (Native-Label @(0x94fe,0x63a5,0x6709,0x6548,0x65f6,0x957f)),
        (Native-Label @(0x94fe,0x63a5,0x6709,0x6548,0x671f))
    )) {
        if (Find-NativeUI $hiddenExpiry $null) { throw 'Template settings exposed an expiry control.' }
    }
    Write-Output 'PASS: template settings do not expose the hidden expiry policy control.'
    Native-Frame '06-save-reachable-native'
    Assert-NativeBrandEdge '06-save-reachable-native'

    # Do not save before legacy history and no-default Explorer tests.
    $back = Wait-NativeUI { Find-NativeUI $labelBack ([Windows.Automation.ControlType]::Button) } 'template editor back'
    Click-ExactNativeControl $back 'template editor back'
    $return = Wait-NativeUI { Find-NativeUI $labelBackSettings ([Windows.Automation.ControlType]::Button) } 'template manager navigational parent'
    $null = Wait-NativeUI { Find-NativeUI $labelNew ([Windows.Automation.ControlType]::Button) } 'new template action inside manager'
    Wait-NativeFixedSettings 'Template manager'
    Native-Frame '06-template-manager-empty-native'
    Assert-NativeBrandEdge '06-template-manager-empty-native'
    Click-ExactNativeControl $return 'manager back to settings'
    $null = Wait-NativeUI { (Find-NativeUI $labelTemplates ([Windows.Automation.ControlType]::Button)) -and (Current-AboutButton) } 'settings category landing'
    Wait-NativeFixedSettings 'Settings landing'
    Native-Frame '06-settings-categories-native'
    Assert-NativeBrandEdge '06-settings-categories-native'
    $general = Wait-NativeUI { Find-NativeUI $labelGeneral ([Windows.Automation.ControlType]::Button) } 'General settings category'
    Click-ExactNativeControl $general 'General settings category'
    $null = Wait-NativeUI {
        (Find-NativeUI $closePreference $null -Focusable) -and (Current-ThemeTrigger) -and
        (Find-NativeUI $startupLabel ([Windows.Automation.ControlType]::Button))
    } 'General groups Close behavior, Appearance and startup'
    if ((Find-NativeUI $labelUpload ([Windows.Automation.ControlType]::Edit)) -or (Current-AboutButton)) {
        throw 'General unexpectedly exposes template fields or the About entry.'
    }

    Wait-NativeFixedSettings 'General'
    $picker = Open-NativeThemePicker
    Send-NativeKey '{HOME}'
    Send-NativeKey '{DOWN}'
    Send-NativeKey '{ENTER}'
    $null = Wait-NativeUI { Native-ClosedPicker } 'Enter applies light and returns focus'
    Native-Frame '02-settings-light-native'
    Assert-NativeBrandEdge '02-settings-light-native'
    $picker = Open-NativeThemePicker -Record
    Check-NativePickerGeometry $picker 'light'
    Native-Frame '03-theme-picker-light-native'
    if (![MdlQaBackdrop]::RecordExact($script:nativeQaWindow,$process.Id,0,0,(Join-Path $out 'motion-close'),$true)) {
        throw 'Could not capture the actual appearance close action on the foreground window.'
    }
    $null = Wait-NativeUI { Native-ClosedPicker } 'Escape dismisses only the listbox, keeps settings and restores focus'

    $picker = Open-NativeThemePicker
    Send-NativeKey '{END}'
    Send-NativeKey '{ENTER}'
    $null = Wait-NativeUI { Native-ClosedPicker } 'Enter applies dark and returns focus'
    Native-Frame '04-settings-dark-native'
    Assert-NativeBrandEdge '04-settings-dark-native'
    $picker = Open-NativeThemePicker -Record -Prefix 'motion-dark-open'
    Check-NativePickerGeometry $picker 'dark'
    Native-Frame '05-theme-picker-dark-native'
    if (![MdlQaBackdrop]::RecordExact($script:nativeQaWindow,$process.Id,0,0,(Join-Path $out 'motion-dark-close'),$true)) {
        throw 'Could not record the dark drawer closing in the actual app.'
    }
    $null = Wait-NativeUI { Native-ClosedPicker } 'Escape in dark theme keeps settings and restores focus'

    $light = Header-Lightness '02-settings-light-native'
    $dark = Header-Lightness '04-settings-dark-native'
    if ($light -lt 150 -or $dark -gt 112 -or ($light-$dark) -lt 80) {
        throw "Actual header pixels did not switch light/dark palettes (light=$light; dark=$dark)."
    }
    $back = Wait-NativeUI { Find-NativeUI $labelBack ([Windows.Automation.ControlType]::Button) } 'General back'
    Click-ExactNativeControl $back 'back from General to settings landing'
    $null = Wait-NativeUI {
        (Current-AboutButton) -and (Find-NativeUI $labelGeneral ([Windows.Automation.ControlType]::Button)) -and
        (Find-NativeUI $labelTemplates ([Windows.Automation.ControlType]::Button))
    } 'landing again shows all three settings categories'
    Write-Output "PASS: actual Windows WebView2 via UIA + native keyboard and pointer; first run, settings, light/dark (header luma $light/$dark), aligned visible options, Escape and restored focus, reachable Save and verified desktop frames."
    Write-Output 'LIMIT: runner exposed no isolated CDP endpoint; DOM-only simulated 150% short viewport test was not run. Native screenshots are synthetic Windows CI compositor evidence, not physical mixed-monitor scaling, actual wallpaper/acrylic appearance, or real login.'
}

function Verify-NativeAbout {
    $labelAbout = Native-Label @(0x5173,0x4e8e)
    $labelUpdate = Native-Label @(0x67e5,0x770b,0x66f4,0x65b0)
    $labelProject = Native-Label @(0x9879,0x76ee,0x4e3b,0x9875)
    $labelContact = Native-Label @(0x8054,0x7cfb,0x4f5c,0x8005)
    $about = Wait-NativeUI { Current-AboutButton } 'settings-only About entry'
    Optional-ScrollNative $about
    Click-ExactNativeControl $about 'About button'
    $null = Wait-NativeUI { (Current-UpdateButton) -and (Find-NativeUI $labelProject ([Windows.Automation.ControlType]::Button)) } 'About project and updates actions without navigating'
    $vi = $process.MainModule.FileVersionInfo
    $versionText = '{0}.{1}.{2}' -f $vi.FileMajorPart,$vi.FileMinorPart,$vi.FileBuildPart
    $versionName = (Native-Label @(0x7248,0x672c)) + ' ' + $versionText
    $contact = [regex]::Match($nativeSource,'const\s+CONTACT_EMAIL\s*:\s*&str\s*=\s*"([^"]+)"').Groups[1].Value
    if ($contact -notmatch '^[\w.+-]+@[\w.-]+\.[A-Za-z]{2,}$' -or
        $nativeSource -notmatch 'fn\s+open_contact_email\s*\(\s*\)[\s\S]*?open\s*\(\s*&format!\("mailto:\{CONTACT_EMAIL\}"\)\)') {
        throw 'About does not use the approved fixed mail composer route.'
    }
    $contactAction = Wait-NativeUI { Find-NativeUI $labelContact ([Windows.Automation.ControlType]::Button) -Focusable } 'About offers a contact action without spelling the address'
    $copyContactLabel = Native-Label @(0x590d,0x5236,0x90ae,0x7bb1)
    if ((Find-NativeUI $contact $null) -or (Find-NativeUI $copyContactLabel $null) -or !(Is-NativeVisibleRect $contactAction)) {
        throw 'About revealed the address or clipped the direct contact action.'
    }
    $contactAction.SetFocus()
    $null = Wait-NativeUI { Is-NativeFocus (Find-NativeUI $labelContact ([Windows.Automation.ControlType]::Button)) } 'contact link supports keyboard focus'

    $null = Wait-NativeUI { Find-NativeUI $versionName $null } 'About version matching this running Windows executable'
    Wait-NativeFixedSettings 'About inside Settings'
    Native-Frame '07-about-dark-native'
    # The dimmed logo behind its deliberately opaque scrim no longer serves
    # as a color-threshold alignment probe. Verify the dialog's visible glyph.
    $closeName=Native-Label @(0x5173,0x95ed,0x5173,0x4e8e)
    $closeControl=Wait-NativeUI { Find-NativeUI $closeName ([Windows.Automation.ControlType]::Button) -Focusable } 'About dialog close action'
    $closeBox=$closeControl.Current.BoundingRectangle
    $appBox=[MdlQaBackdrop]::AppBounds($script:nativeQaWindow)
    $dpi=[MdlQaBackdrop]::WindowDpi($script:nativeQaWindow)/96.0
    $glyph=[MdlQaBackdrop]::ReadInk((Join-Path $out '07-about-dark-native.png'),$appBox,$closeBox.Left,$closeBox.Top,$closeBox.Right,$closeBox.Bottom,$dpi,$false)
    if (!$glyph -or $glyph.Pixels -lt 10) { throw 'No painted About close glyph could be measured.' }
    $dx=[Math]::Abs(($glyph.CenterX-$closeBox.Left-$closeBox.Width/2)/$dpi)
    $dy=[Math]::Abs(($glyph.CenterY-$closeBox.Top-$closeBox.Height/2)/$dpi)
    if ($dx -gt 1.2 -or $dy -gt 1.2) { throw "The About close glyph was off-center: dx=$dx; dy=$dy." }
    Write-Output 'PASS: native About close glyph is visually centered, within 1.2 DIP of its click target.'
    Send-NativeKey '{ESC}'
    $null = Wait-NativeUI { !(Current-UpdateButton) -and (Is-NativeFocus (Current-AboutButton)) } 'Escape restores About trigger focus'
    Write-Output ('PASS: exact About version {0}, visible and focusable direct contact without exposing the email as text; the fixed mail route was inspected, no mail app was launched, and Escape restored About focus.' -f $versionText)

}

function Read-SyntheticPinPreference {
    # Read only the app profile created by this script, never the runner's own profile.
    $file = Join-Path $local 'MinioDropLink/templates.dat'
    if (!(Test-Path -LiteralPath $file -PathType Leaf)) { return $false }
    $cipher = [IO.File]::ReadAllBytes($file)
    $plain = [Security.Cryptography.ProtectedData]::Unprotect($cipher,$null,[Security.Cryptography.DataProtectionScope]::CurrentUser)
    try {
        $book = [Text.Encoding]::UTF8.GetString($plain) | ConvertFrom-Json
        $stored = Property $book 'AlwaysOnTop'
        if ($stored -isnot [bool]) { throw 'The scratch profile does not contain a boolean pin setting.' }
        return $stored
    } finally { [Array]::Clear($plain,0,$plain.Length) }
}
function Set-NativePin([bool]$enabled) {
    $pinLabel = Native-Label @(0x7a97,0x53e3,0x7f6e,0x9876)
    $pin = Wait-NativeUI { Find-NativeUI $pinLabel ([Windows.Automation.ControlType]::Button) } 'titlebar pin'
    $current = [MdlQaBackdrop]::AlwaysOnTop($script:nativeQaWindow)
    if ($current -ne $enabled) {
        if (!(Is-NativeVisibleRect $pin) -or ![MdlQaBackdrop]::FocusExact($script:nativeQaWindow,$process.Id)) {
            throw 'The exact titlebar pin is not safe to click.'
        }
        $b = $pin.Current.BoundingRectangle
        if (![MdlQaBackdrop]::ClickExact($script:nativeQaWindow,$process.Id,[int]($b.Left+$b.Width/2),[int]($b.Top+$b.Height/2))) {
            throw 'No pin click was sent outside the owned window.'
        }
    }
    $null = Wait-NativeUI {
        ([MdlQaBackdrop]::AlwaysOnTop($script:nativeQaWindow) -eq $enabled) -and
        ((Read-SyntheticPinPreference) -eq $enabled)
    } "Windows style and saved preference both reflect topmost=$enabled" 65
    # The native command saves the preference before responding to the renderer.
    # Where WebView2 exposes the accessible toggle, also require its reply.
    for ($i=0;$i -lt 25;$i++) {
        $currentPin = Find-NativeUI $pinLabel ([Windows.Automation.ControlType]::Button)
        if (!$currentPin) { throw 'The titlebar pin disappeared while its change settled.' }
        $toggle = $null
        if (!$currentPin.TryGetCurrentPattern([Windows.Automation.TogglePattern]::Pattern,[ref]$toggle)) {
            Start-Sleep -Milliseconds 200
            return
        }
        if (($toggle.Current.ToggleState -eq [Windows.Automation.ToggleState]::On) -eq $enabled) { return }
        Start-Sleep -Milliseconds 70
    }
    throw 'The renderer did not acknowledge the persisted pin state.'
}
function Verify-NativePin {
    if ([MdlQaBackdrop]::AlwaysOnTop($script:nativeQaWindow) -or (Read-SyntheticPinPreference)) {
        throw 'A fresh template profile unexpectedly starts topmost.'
    }
    Set-NativePin $true
    Native-Frame '08-window-pinned-native'
    Set-NativePin $false
    Write-Output 'PASS: actual titlebar clicks toggle real Win32 topmost both ways, with saved preferences checked between clicks.'
}

function Release-QATestCom($object) {
    if ($null -ne $object -and [Runtime.InteropServices.Marshal]::IsComObject($object)) {
        $null = [Runtime.InteropServices.Marshal]::ReleaseComObject($object)
    }
}
function Observe-QANativeExplorerSelection([string]$Directory,[string]$ExpectedFile) {
    # Optional proof. Do not enumerate any other folder's items, close an
    # Explorer window, alter shell policy, or substitute a successful HRESULT.
    $shell=$null
    try {
        $shell=New-Object -ComObject Shell.Application
        $timer=[Diagnostics.Stopwatch]::StartNew()
        do {
            $windows=$null
            try {
                $windows=$shell.Windows()
                for ($i=0;$windows -and $i -lt [Math]::Min($windows.Count,32);$i++) {
                    $entry=$null; $document=$null; $selected=$null; $item=$null
                    try {
                        $entry=$windows.Item($i)
                        if (!$entry -or [IO.Path]::GetFileName([string]$entry.FullName) -ine 'explorer.exe') { continue }
                        $location=$null
                        if (![Uri]::TryCreate([string]$entry.LocationURL,[UriKind]::Absolute,[ref]$location) -or
                            !$location.IsFile -or $location.IsUnc -or
                            !$location.LocalPath.TrimEnd('\').Equals($Directory.TrimEnd('\'),[StringComparison]::OrdinalIgnoreCase)) { continue }
                        $document=$entry.Document
                        $selected=$document.SelectedItems()
                        if ($selected.Count -ne 1) { continue }
                        $item=$selected.Item(0)
                        if ($item -and [string]$item.Path -ieq $ExpectedFile) { return $true }
                    } catch {
                        # A removed/unsupported COM view isn't positive evidence.
                    } finally {
                        Release-QATestCom $item
                        Release-QATestCom $selected
                        Release-QATestCom $document
                        Release-QATestCom $entry
                    }
                }
            } finally { Release-QATestCom $windows }
            Start-Sleep -Milliseconds 180
        } while ($timer.Elapsed.TotalSeconds -lt 7)
    } catch {
        return $false
    } finally { Release-QATestCom $shell }
    return $false
}
function Verify-NativeHistoryDate {
    $triggerLabel=Native-Label @(0x7b5b,0x9009,0x5386,0x53f2,0x65e5,0x671f)
    $previous=Native-Label @(0x4e0a,0x4e2a,0x6708)
    $next=Native-Label @(0x4e0b,0x4e2a,0x6708)
    $today=Native-Label @(0x4eca,0x5929)
    $clear=Native-Label @(0x6e05,0x9664)
    $defaultLabel=$triggerLabel + ([char]0xff1a) + (Get-Date).ToString('yyyy-MM-dd',[Globalization.CultureInfo]::InvariantCulture)
    $trigger=Wait-NativeUI { Find-NativeUI $defaultLabel ([Windows.Automation.ControlType]::Button) -Focusable } 'History calendar trigger'
    Click-ExactNativeControl $trigger 'open packaged History calendar'
    $null=Wait-NativeUI { Is-NativeVisibleRect (Find-NativeUI $today ([Windows.Automation.ControlType]::Button)) } 'visible custom calendar footer'
    $prevButton=Wait-NativeUI { Find-NativeUI $previous ([Windows.Automation.ControlType]::Button) -Focusable } 'previous month calendar control'
    Click-ExactNativeControl $prevButton 'previous month in packaged calendar'
    $nextButton=Wait-NativeUI { Find-NativeUI $next ([Windows.Automation.ControlType]::Button) -Focusable } 'next month calendar control'
    Click-ExactNativeControl $nextButton 'next month in packaged calendar'
    Native-Frame '09-history-calendar-native'
    Send-NativeKey '{ESC}'
    $null=Wait-NativeUI { !(Find-NativeUI $today ([Windows.Automation.ControlType]::Button)) -and (Is-NativeFocus (Find-NativeUI $defaultLabel ([Windows.Automation.ControlType]::Button))) } 'Escape dismisses calendar and restores History date trigger'
    Click-ExactNativeControl $trigger 'reopen History calendar to clear the default local date'
    $clearButton=Wait-NativeUI { Find-NativeUI $clear ([Windows.Automation.ControlType]::Button) -Focusable } 'clear the selected local date'
    Click-ExactNativeControl $clearButton 'show encrypted records from all dates'
    $null=Wait-NativeUI { !(Find-NativeUI $today ([Windows.Automation.ControlType]::Button)) -and (Is-NativeFocus (Find-NativeUI $triggerLabel ([Windows.Automation.ControlType]::Button))) } 'clear selects all dates and restores focus'
    Write-Output 'PASS: native History defaults to the local date, renders the themed calendar and clears to all dates without resetting.'
}

function Verify-NativeHistorySource {
    $sourceLabel=Native-Label @(0x6e90,0x6587,0x4ef6,0x4f4d,0x7f6e)
    $fixture=Join-Path $temporaryRoot 'mdl-history-appdata-v1'
    $directory=Join-Path $fixture (Native-Label @(0x793a,0x4f8b,0x20,0x6e90,0x6587,0x4ef6))
    $validPath=Join-Path $directory 'QA-link-9.txt'
    $missingPath=Join-Path $directory 'QA-link-8.txt'
    foreach ($p in @($fixture,$directory,$validPath)) {
        if ((Get-Item -LiteralPath $p).Attributes -band [IO.FileAttributes]::ReparsePoint) {
            throw 'A synthetic source fixture must not cross a reparse point.'
        }
    }
    if (!(Test-Path -LiteralPath $validPath -PathType Leaf) -or (Test-Path -LiteralPath $missingPath)) {
        throw 'The source fixture did not seed the expected existing and removed files.'
    }
    if (Find-NativeUI $sourceLabel $null) {
        throw 'The former inline source location disclosure was still present.'
    }
    $oldRow=Wait-NativeUI { Find-NativeHistoryNameBounds 'QA-link-7.txt' } 'visible legacy filename'
    Verify-NativeHistoryContext $oldRow $false '09-history-context-legacy-native'
    $missingRow=Wait-NativeUI { Find-NativeHistoryNameBounds 'QA-link-8.txt' } 'visible filename for the known removed source'
    Verify-NativeHistoryContext $missingRow $true '09-history-context-missing-reveal-native' $missingPath -SelectMissingFixture
    $current=Wait-NativeUI { Find-NativeHistoryNameBounds 'QA-link-9.txt' } 'visible filename for the existing source'
    Verify-NativeHistoryContext $current $true '09-history-context-present-native' $validPath -SelectPresentFixture
    Write-Output 'PASS: Full History has no inline source disclosure. Context fallback, missing-file status and the exact source path remain available.'
}

function Test-NativeHistoryRect($Rect,$App) {
    return ($Rect -and !$Rect.IsEmpty -and $Rect.Width -gt 2 -and $Rect.Height -gt 2 -and
        $Rect.Left -ge ($App.Left-2) -and $Rect.Right -le ($App.Right+2) -and
        $Rect.Top -ge ($App.Top-2) -and $Rect.Bottom -le ($App.Bottom+2))
}
function Find-NativeHistoryNameBounds([string]$FileName) {
    if ($process.HasExited -or ![MdlQaBackdrop]::HasExactForeground($script:nativeQaWindow,$process.Id)) { return $null }
    $root = [Windows.Automation.AutomationElement]::FromHandle($script:nativeQaWindow)
    $app = [MdlQaBackdrop]::AppBounds($script:nativeQaWindow)
    if (!$root -or $app.IsEmpty) { return $null }
    $byName = [Windows.Automation.PropertyCondition]::new([Windows.Automation.AutomationElement]::NameProperty,$FileName)
    $nodes = $root.FindAll([Windows.Automation.TreeScope]::Descendants,$byName)
    $best = $null
    for ($i=0;$i -lt [Math]::Min($nodes.Count,12);$i++) {
        $node=$nodes[$i]
        if ($node.Current.ControlType -eq [Windows.Automation.ControlType]::Button -or !(Is-NativeVisibleRect $node)) { continue }
        $rect=$node.Current.BoundingRectangle
        if ($node.Current.ControlType -eq [Windows.Automation.ControlType]::Text -and $rect.Width -le $app.Width*.64) { return $rect }
        if (!$best -or $rect.Width*$rect.Height -lt $best.Width*$best.Height) { $best=$rect }
    }
    # WebView2 may flatten styled static text into a document rather than
    # expose a leaf name (or return the enclosing row's bounding rectangle).
    $documentType=[Windows.Automation.PropertyCondition]::new([Windows.Automation.AutomationElement]::ControlTypeProperty,[Windows.Automation.ControlType]::Document)
    $docs=$root.FindAll([Windows.Automation.TreeScope]::Descendants,$documentType)
    for ($i=0;$i -lt [Math]::Min($docs.Count,4);$i++) {
        $pattern=$null
        try {
            if (!$docs[$i].TryGetCurrentPattern([Windows.Automation.TextPattern]::Pattern,[ref]$pattern)) { continue }
            $text=$pattern.DocumentRange.FindText($FileName,$false,$false)
            if ($text -and $text.GetText(128) -ceq $FileName) {
                foreach ($rect in $text.GetBoundingRectangles()) {
                    if (Test-NativeHistoryRect $rect $app) { return $rect }
                }
            }
        } catch [Windows.Automation.ElementNotAvailableException] { }
    }
    return $best
}
function Find-NativeHistoryCopy([string]$FileName,[string]$Label,[switch]$Compact) {
    $script:historyCopyProbe='no-owned-window'
    if ($process.HasExited -or ![MdlQaBackdrop]::HasExactForeground($script:nativeQaWindow,$process.Id)) { return $null }
    $root = [Windows.Automation.AutomationElement]::FromHandle($script:nativeQaWindow)
    $app = [MdlQaBackdrop]::AppBounds($script:nativeQaWindow)
    if (!$root -or $app.IsEmpty) { return $null }
    $nameBounds=Find-NativeHistoryNameBounds $FileName
    $conditions=@(
        [Windows.Automation.PropertyCondition]::new([Windows.Automation.AutomationElement]::NameProperty,$Label),
        [Windows.Automation.PropertyCondition]::new([Windows.Automation.AutomationElement]::ControlTypeProperty,[Windows.Automation.ControlType]::Button)
    )
    $condition=[Windows.Automation.AndCondition]::new([Windows.Automation.Condition[]]$conditions)
    $found=$root.FindAll([Windows.Automation.TreeScope]::Descendants,$condition)
    $visible=0
    $matches=@()
    $scale=[Math]::Max(1,[MdlQaBackdrop]::WindowDpi($script:nativeQaWindow)/96.0)
    $limit=if ($Compact) { 8 } else { 26 }
    for ($i=0;$i -lt [Math]::Min($found.Count,12);$i++) {
        $copy=$found[$i]
        if (!$copy.Current.IsEnabled -or !(Is-NativeVisibleRect $copy)) { continue }
        $visible++
        if (!$nameBounds) { continue }
        $bounds=$copy.Current.BoundingRectangle
        if ($bounds.Left -lt ($app.Left+$app.Width*.60) -or $bounds.Left -lt ($nameBounds.Left+18*$scale)) { continue }
        $delta=[Math]::Abs(($nameBounds.Top+$nameBounds.Height/2)-($bounds.Top+$bounds.Height/2))/$scale
        if ($delta -le $limit) { $matches += [pscustomobject]@{NameBounds=$nameBounds;Copy=$copy;Delta=$delta} }
    }
    $script:historyCopyProbe="visible-name=$([bool]$nameBounds); labeled-buttons=$($found.Count); visible-buttons=$visible; right-row-candidates=$($matches.Count)"
    $ordered=@($matches | Sort-Object Delta)
    if ($ordered.Count -eq 0) { return $null }
    if ($ordered.Count -gt 1 -and $ordered[1].Delta-$ordered[0].Delta -lt 4) { return $null }
    return $ordered[0]
}
function Click-NativeHistoryName($Bounds) {
    $app = [MdlQaBackdrop]::AppBounds($script:nativeQaWindow)
    if (!(Test-NativeHistoryRect $Bounds $app) -or ![MdlQaBackdrop]::FocusExact($script:nativeQaWindow,$process.Id)) {
        throw 'The exact filename hit area is not safe to click.'
    }
    $x=[int]($Bounds.Left+[Math]::Min(16,$Bounds.Width/2))
    $y=[int]($Bounds.Top+$Bounds.Height/2)
    if (![MdlQaBackdrop]::ClickExact($script:nativeQaWindow,$process.Id,$x,$y)) {
        throw 'No filename click was sent outside the owned window.'
    }
}
function Test-NativeSourceTooltip([string]$SyntheticPath) {
    # In the chosen test states no source disclosure is open; exact visible
    # path text can only belong to its app-owned tooltip. Some WebView2
    # versions flatten role=tooltip into a Text node.
    return ($SyntheticPath -and (Is-NativeVisibleRect (Find-NativeUI $SyntheticPath $null)))
}
function Verify-NativeHistoryContext($Bounds,[bool]$CanReveal,[string]$Frame,[string]$TooltipPath='', [switch]$SelectMissingFixture,[switch]$SelectPresentFixture) {
    $app=[MdlQaBackdrop]::AppBounds($script:nativeQaWindow)
    if (!(Test-NativeHistoryRect $Bounds $app) -or ![MdlQaBackdrop]::FocusExact($script:nativeQaWindow,$process.Id)) {
        throw 'The synthetic history row is not in the exact owned foreground.'
    }
    $x=[int]($Bounds.Left+[Math]::Min(16,$Bounds.Width/2))
    $y=[int]($Bounds.Top+$Bounds.Height/2)
    $hintObserved=$false
    if($TooltipPath){
        if(![MdlQaBackdrop]::MoveExact($script:nativeQaWindow,$process.Id,$x,$y)){
            throw 'Could not hover the intended synthetic history row within its owned window.'
        }
        try {
            $null=Wait-NativeUI { Test-NativeSourceTooltip $TooltipPath } 'the exact synthetic source tooltip after a native pointer move' 14
            $hintObserved=$true
        } catch {
            Write-Host 'LIMIT: WebView2 UIA did not expose this exact synthetic tooltip before opening the menu. The pre-open frame is visual evidence for review only.'
        }
        # Deliberately do not park the pointer: a normal native capture parks
        # it outside and would dismiss exactly the tooltip being measured.
        if(![MdlQaBackdrop]::WriteWindow($script:nativeQaWindow,$process.Id,(Join-Path $out "$Frame-tooltip-before.png"),$false)){
            Write-Host ('LIMIT: the hover frame could not be captured with native foreground ownership: ' + [MdlQaBackdrop]::CaptureFailure())
        }
    }
    if (![MdlQaBackdrop]::RightClickExact($script:nativeQaWindow,$process.Id,$x,$y)) {
        throw 'Could not right-click the exact synthetic history row.'
    }
    $text=Native-Label @(0x5728,0x76ee,0x5f55,0x4e2d,0x663e,0x793a)
    $item=Wait-NativeUI {
        $c=Find-NativeUI $text $null
        if((Is-NativeVisibleRect $c)-and [bool]$c.Current.IsEnabled -eq $CanReveal){$c}
    } 'history context source action appears with expected availability'
    if (!(Test-NativeHistoryRect $item.Current.BoundingRectangle $app)){
        throw 'The source context action crossed the native window bounds.'
    }
    if($TooltipPath -and (Test-NativeSourceTooltip $TooltipPath)){throw 'A history source tooltip remained visible under its open context menu.'}
    if($TooltipPath){
        if(![MdlQaBackdrop]::WriteWindow($script:nativeQaWindow,$process.Id,(Join-Path $out "$Frame.png"),$false)){
            Write-Host ('LIMIT: the menu frame could not be captured without moving the pointer: ' + [MdlQaBackdrop]::CaptureFailure())
        }
    } else {
        Native-Frame $Frame
    }
    if($SelectMissingFixture){
        Click-ExactNativeControl $item 'reveal only the known missing synthetic source'
        $message=Native-Label @(0x65e0,0x6cd5,0x6253,0x5f00,0x6e90,0x6587,0x4ef6,0x4f4d,0x7f6e,0xff0c,0x539f,0x6587,0x4ef6,0x53ef,0x80fd,0x5df2,0x79fb,0x52a8,0x6216,0x5220,0x9664,0x3002)
        $null=Wait-NativeUI { !(Find-NativeUI $text $null) -and (Is-NativeVisibleRect (Find-NativeUI $message $null)) } 'context Reveal closed the menu and reached the missing-source status in the app'
    } elseif($SelectPresentFixture){
        Click-ExactNativeControl $item 'reveal only the known existing synthetic source'
        $directory=[IO.Path]::GetDirectoryName($TooltipPath)
        if (Observe-QANativeExplorerSelection $directory $TooltipPath) {
            Write-Output 'PASS: actual local Explorer selected the single exact synthetic file with a Unicode-and-space parent.'
        } else {
            Write-Output 'LIMIT: the runner did not make the exact synthetic Explorer selection observable.'
        }
        if (![MdlQaBackdrop]::FocusExact($script:nativeQaWindow,$process.Id)) {
            throw 'Could not restore foreground to the exact QA app after Explorer.'
        }
        $null=Wait-NativeUI { !(Find-NativeUI $text $null) } 'existing source action closes the context menu'
    } else {
        Send-NativeKey '{ESC}'
        $null=Wait-NativeUI { !(Find-NativeUI $text $null) } 'Escape closes only the history row context menu'
    }
    if($TooltipPath){
        Start-Sleep -Milliseconds 350  # Longer than the normal hover delay; pointer has not moved.
        if(Test-NativeSourceTooltip $TooltipPath){throw 'Restoring history focus after the context menu reopened the source tooltip without new hover.'}
        Native-Frame "$Frame-after-dismissal"
        if($hintObserved){Write-Output 'PASS: an observed native source tooltip disappeared under the context menu and stayed closed after dismissal without new hover.'}
    }
}
function Get-NativeHomeRailOffsets {
    $outcome=@{}
    $p=$script:nativeQaWindow
    $area=[MdlQaBackdrop]::AppBounds($p)
    $scale=[MdlQaBackdrop]::WindowDpi($p)/96.0
    if ($area.IsEmpty -or $scale -le 0) { return $outcome }
    $names=[ordered]@{
        pin=(Native-Label @(0x7a97,0x53e3,0x7f6e,0x9876))
        settings=(Native-Label @(0x8bbe,0x7f6e))
        minimize=(Native-Label @(0x6700,0x5c0f,0x5316))
        close=(Native-Label @(0x5173,0x95ed))
        activity=(Native-Label @(0x67e5,0x770b,0x4e0a,0x4f20,0x8fdb,0x5ea6))
        drop=(Native-Label @(0x62d6,0x5165,0x6587,0x4ef6,0x6216,0x70b9,0x51fb,0x9009,0x62e9))
    }
    foreach ($key in $names.Keys) {
        try {
            $item=Find-NativeUI $names[$key] ([Windows.Automation.ControlType]::Button)
            if (!(Is-NativeVisibleRect $item)) { continue }
            $bounds=$item.Current.BoundingRectangle
            if ($key -ne 'drop' -and ($bounds.Top-$area.Top)/$scale -gt 52) { continue }
            # The outer window still expands toward the right when it fits,
            # but its chrome now follows the right content edge.
            $horizontal=if ($key -eq 'drop') { ($bounds.Left-$area.Left)/$scale } else { ($area.Right-$bounds.Right)/$scale }
            $outcome[$key]=@($horizontal,(($bounds.Top-$area.Top)/$scale))
        } catch {
            # The packaged WebView2 may not expose accessible controls on this
            # runner. Native HWND motion and pixel captures remain mandatory.
        }
    }
    return $outcome
}
function Assert-NativeHomeRail([hashtable]$Folded,[hashtable]$Expanded) {
    $count=0
    foreach ($key in $Folded.Keys) {
        if (!$Expanded.ContainsKey($key)) { continue }
        $count++
        if ([Math]::Abs($Folded[$key][0]-$Expanded[$key][0]) -gt 2.5 -or
            [Math]::Abs($Folded[$key][1]-$Expanded[$key][1]) -gt 2.5) {
            throw "Native Home $key shifted from its assigned edge (upload left; chrome right)."
        }
    }
    if ($count) { Write-Output "Verified stable native edge anchoring for $count available controls (upload left, chrome right)." }
    else { Write-Output 'LIMIT: no paired UI Automation controls available for separate rail offset checks; native HWND motion evidence remains required.' }
}
function Find-NativeMotionCrossing($Trace,[string]$Axis,[double]$Threshold) {
    $prev=$null
    foreach($point in $Trace){
        $v=[double]$point.$Axis
        if($null -ne $prev -and [double]$prev.$Axis -lt $Threshold -and $v -ge $Threshold){
            $part=($Threshold-[double]$prev.$Axis)/($v-[double]$prev.$Axis)
            return $prev.time + $part*($point.time-$prev.time)
        }
        $prev=$point
    }
    return $null
}
function Assert-NativeSynchronizedMotion([string]$Name,$Samples,$From,$To) {
    $dw=$To.Width-$From.Width
    $dh=$To.Height-$From.Height
    if([Math]::Abs($dw) -lt 25 -or [Math]::Abs($dh) -lt 25){throw "Both HWND dimensions must change during $Name."}
    $trace=@(foreach($s in $Samples){
        [pscustomobject]@{time=[double]$s.milliseconds;w=([int]$s.width-$From.Width)/$dw;h=([int]$s.height-$From.Height)/$dh}
    })
    $worst=($trace|ForEach-Object{[Math]::Abs($_.w-$_.h)}|Measure-Object -Maximum).Maximum
    if($worst -gt .19){throw ('Window width and height separated into distinct phases in {0} (normalized delta {1:F3}).' -f $Name,$worst)}
    $paired=0
    foreach($target in @(.14,.84)){
        $w=Find-NativeMotionCrossing $trace 'w' $target
        $h=Find-NativeMotionCrossing $trace 'h' $target
        if($null -ne $w -and $null -ne $h){
            if([Math]::Abs($w-$h) -gt 33){throw "The two HWND axes crossed a common progress marker too far apart in $Name."}
            $paired++
        }
    }
    $t20=Find-NativeMotionCrossing $trace 'w' .20
    $t50=Find-NativeMotionCrossing $trace 'w' .50
    $t80=Find-NativeMotionCrossing $trace 'w' .80
    $distinct=@($trace|Where-Object {$_.w -gt .05 -and $_.w -lt .95}|Select-Object -ExpandProperty w -Unique).Count
    if($paired -lt 2 -or $distinct -lt 4 -or $null -eq $t20 -or $null -eq $t50 -or $null -eq $t80){
        Write-Output ("LIMIT: short native sample for $Name (crossings=$paired; intermediate sizes=$distinct); no ease-out timing claim.")
        return
    }
    $early=$t50-$t20
    $late=$t80-$t50
    if($late -lt ($early-8)){throw ('Window motion sped up rather than gently slowing in {0}: early={1:F1}ms late={2:F1}ms.' -f $Name,$early,$late)}
    if($late -lt $early+5){
        Write-Output ('PASS: both HWND axes changed together in {0}. LIMIT: easing was not clearly distinguishable at this sample cadence (early={1:F1}ms; late={2:F1}ms).' -f $Name,$early,$late)
    } else {
        Write-Output ('PASS: both HWND axes changed together and motion decelerated in {0} (max axis delta={1:F3}, 20-50%={2:F1}ms, 50-80%={3:F1}ms).' -f $Name,$worst,$early,$late)
    }
}
function Assert-NativeHomeMotionAnchor([string]$Name,$Folded,$Expanded,[double]$Scale) {
    $work=[Windows.Forms.Screen]::FromHandle($script:nativeQaWindow).WorkingArea
    $inset=[Math]::Round(7*$Scale)
    $samples=@(Import-Csv -LiteralPath (Join-Path $out $Name))
    if ($samples.Count -lt 3) { throw 'The native motion trace was unexpectedly empty.' }
    if ($Name -match 'close[.]csv$') {
        Assert-NativeSynchronizedMotion $Name $samples $Expanded $Folded
    } else {
        Assert-NativeSynchronizedMotion $Name $samples $Folded $Expanded
    }
    $maxW=[Math]::Max($Expanded.Width,($samples | ForEach-Object { [int]$_.width } | Measure-Object -Maximum).Maximum)
    $maxH=[Math]::Max($Expanded.Height,($samples | ForEach-Object { [int]$_.height } | Measure-Object -Maximum).Maximum)
    if ($Folded.Left -lt ($work.Left+$inset) -or $Folded.Top -lt ($work.Top+$inset) -or
        $Folded.Left+$maxW -gt ($work.Right-$inset) -or $Folded.Top+$maxH -gt ($work.Bottom-$inset)) {
        Write-Output "Native motion edge constrained in $Name; left/top immobility is not expected on this monitor."
        return
    }
    foreach ($sample in $samples) {
        if ([Math]::Abs([int]$sample.x-$Folded.Left) -gt 1 -or [Math]::Abs([int]$sample.y-$Folded.Top) -gt 1) {
            throw "Native Home moved its left/top during $Name despite ample work area."
        }
    }
    Write-Output "Verified fixed left/top throughout $Name ($($samples.Count) actual HWND samples)."
}

function Measure-NativeCompactFooterGap($App,$Footer,[double]$Scale,[string]$Frame) {
    $gap=($App.Bottom-$Footer.Bottom)/$Scale
    $hitHeight=$Footer.Height/$Scale
    # 9 DIP Home padding + 2 DIP sizing allowance + shell border, plus
    # fractional centering in the 29-DIP footer row. The previous mix
    # left about 19 DIP of whitespace. Never pass by shrinking the hit box.
    if($gap -lt 9 -or $gap -gt 16 -or $hitHeight -lt 27 -or $hitHeight -gt 32){
        throw ('{0}: compact footer-to-window gap is {1:F2} DIP (expected 9 to 16), with {2:F2} DIP hit height (expected 27 to 32).' -f $Frame,$gap,$hitHeight)
    }
    Write-Host ('PASS: {0} matched a {1:F2} DIP footer-to-window gap and {2:F2} DIP native hit target.' -f $Frame,$gap,$hitHeight)
    return [Math]::Round($gap,2)
}

function Verify-HistoryNativePointer {
    $script:foldedNativeProbe = ''
    try {
        $null = Wait-NativeUI {
            $process.Refresh()
            $h=$process.MainWindowHandle
            if ($h -eq [IntPtr]::Zero -or ![MdlQaBackdrop]::IsWindowVisible($h)) { return $false }
            $r=[MdlQaBackdrop]::AppBounds($h)
            $dpi=[MdlQaBackdrop]::WindowDpi($h)
            $foreground=[MdlQaBackdrop]::HasExactForeground($h,$process.Id)
            $script:foldedNativeProbe="width=$($r.Width); height=$($r.Height); dpi=$dpi; exactForeground=$foreground"
            if ($dpi -le 0 -or ![MdlQaBackdrop]::FocusExact($h,$process.Id)) { return $false }
            $script:nativeQaWindow=$h
            (Native-WidthMatches 232) -and $r.Height/($dpi/96.0) -ge 184 -and $r.Height/($dpi/96.0) -le 270
        } 'rendered 232-DIP packaged Home fixture' 110
    } catch {
        Write-Warning ("Folded fixture geometry diagnostics: " + $script:foldedNativeProbe)
        throw
    }
    $app = [MdlQaBackdrop]::AppBounds($script:nativeQaWindow)
    $scale=[MdlQaBackdrop]::WindowDpi($script:nativeQaWindow)/96.0
    $p = $script:nativeQaWindow
    $pidTest = $process.Id
    Native-Frame '08-recent-five-collapsed-native'
    Assert-NativeBrandEdge '08-recent-five-collapsed-native'
    $foldedRail=Get-NativeHomeRailOffsets
    # Map the pointer-only fixture position to live DPI. Home lost 7 DIP of
    # bottom whitespace (13 -> 9 padding plus 5 -> 2 fit allowance), not
    # button height. Prefer accessible bounds in the full acceptance route.
    $copyX = [int]($app.Right-28*$scale)
    $filenameX = [int]($app.Left+36*$scale)
    $fileY = [int]($app.Bottom-62*$scale)
    $beforeCopy=[MdlQaBackdrop]::ClipboardSequence()
    $expect='https://download.example.invalid:9443/test-bucket/jobs/synthetic-9/QA-link-9.txt?X-Amz-Signature=fixture-only'
    if (![MdlQaBackdrop]::ClickExact($p,$pidTest,$copyX,$fileY)) { throw 'Copy pointer was not sent into the owned app.' }
    $null = Wait-NativeUI {
        [MdlQaBackdrop]::ClipboardSequence() -ne $beforeCopy -and (Get-Clipboard -Raw) -ceq $expect
    } 'native Copy returns the exact seeded link'
    Start-Sleep -Milliseconds 180
    if ([MdlQaBackdrop]::AppBounds($p) -ne $app) { throw 'Copy unexpectedly changed the native Home dimensions.' }
    if (![MdlQaBackdrop]::ClickExact($p,$pidTest,$filenameX,$fileY)) { throw 'Filename pointer was not sent into the owned app.' }
    Start-Sleep -Milliseconds 240
    if ([MdlQaBackdrop]::AppBounds($p) -ne $app) { throw 'Clicking the filename unexpectedly expanded Home.' }

    # Test an actual hit well left of the glyph; the obsolete 38-DIP zone fails this.
    $expandX=[int]($app.Left+[Math]::Max(14*$scale,[Math]::Min($app.Width/2,116*$scale)-50*$scale))
    $expandY=[int]($app.Bottom-26*$scale)
    $open=[MdlQaBackdrop]::EnterAndSampleSize($p,$pidTest,(Join-Path $out 'motion-home-native-resize.csv'),(Join-Path $out '12-home-drawer-open'),$expandX,$expandY)
    if ($open -lt 3) { throw 'Native pointer expansion did not sample three distinct HWND widths.' }
    $null=Wait-NativeUI { Native-WidthMatches 430 } '430-DIP expanded native Home'
    $expanded=[MdlQaBackdrop]::AppBounds($p)
    if ($expanded.Height -lt $app.Height+100*$scale -or ![Windows.Forms.Screen]::FromHandle($p).WorkingArea.Contains($expanded)) {
        throw 'Expanded native Home did not fit five records in the current monitor work area.'
    }
    Assert-NativeHomeMotionAnchor 'motion-home-native-resize.csv' $app $expanded $scale
    Assert-NativeHomeRail $foldedRail (Get-NativeHomeRailOffsets)
    Native-Frame '08-recent-five-native'
    Assert-NativeBrandEdge '08-recent-five-native'

    # Native pointer hits well inside the broad collapse cell, not the 46-DIP history cell.
    $collapseX=[int]($expanded.Left+[Math]::Min($expanded.Width*.43,116*$scale))
    $collapseY=[int]($expanded.Bottom-26*$scale)
    $close=[MdlQaBackdrop]::EnterAndSampleSize($p,$pidTest,(Join-Path $out 'motion-home-native-close.csv'),(Join-Path $out '12-home-drawer-close'),$collapseX,$collapseY)
    if ($close -lt 3) { throw 'Native pointer collapse did not sample three distinct HWND widths.' }
    $null=Wait-NativeUI {
        $r=[MdlQaBackdrop]::AppBounds($p)
        [Math]::Abs($r.Width-$app.Width) -le 3 -and [Math]::Abs($r.Height-$app.Height) -le 3
    } 'same app and original native dimensions after left-side collapse'
    Assert-NativeHomeMotionAnchor 'motion-home-native-close.csv' $app $expanded $scale
    $restored=[MdlQaBackdrop]::AppBounds($p)
    if ([Math]::Abs($restored.Left-$app.Left) -gt 1 -or [Math]::Abs($restored.Top-$app.Top) -gt 1) {
        throw 'Native Home did not restore its original left/top after collapse.'
    }
    Native-Frame '08-recent-collapsed-after-pointer-native'
    Assert-NativeBrandEdge '08-recent-collapsed-after-pointer-native'

    $reopen=[MdlQaBackdrop]::AppBounds($p)
    $otherSide=[int]($reopen.Left+[Math]::Min($reopen.Width-14*$scale,[Math]::Min($reopen.Width/2,116*$scale)+50*$scale))
    if (![MdlQaBackdrop]::ClickExact($p,$pidTest,$otherSide,[int]($reopen.Bottom-26*$scale))) { throw 'Native pointer could not reopen from the right side of the compact footer.' }
    $null=Wait-NativeUI { Native-WidthMatches 430 } 'reopened native Home'
    Start-Sleep -Milliseconds 220
    $expanded=[MdlQaBackdrop]::AppBounds($p)
    $historyX=[int]($expanded.Right-34*$scale)
    $historyY=[int]($expanded.Bottom-26*$scale)
    if (![MdlQaBackdrop]::ClickExact($p,$pidTest,$historyX,$historyY)) { throw 'Right-end history pointer was not sent into the owned app.' }
    $null=Wait-NativeUI {
        $r=[MdlQaBackdrop]::AppBounds($p)
        (Native-WidthMatches 430) -and ($r.Height -gt $expanded.Height+80*$scale)
    } 'far-right button navigates from expanded Home to the taller full-history page'
    Native-Frame '09-history-after-restart-native'
    Assert-NativeBrandEdge '09-history-after-restart-native'
    Write-Output ("PASS: exact-package HWND pointer copied the seeded link without expanding, filename click did not expand, " +
        "opened and closed by the left zone ($open and $close real width samples), returned to original dimensions, " +
        "and the separate far-right action opened the full-history page. Portably bundled binary was not built by this test.")
}

function Verify-NativeHistory {
    if (!$Desktop -or !$HistoryFixture) { return }
    # On this runner a second WebView process did not create a usable document
    # after the first QA process was forcibly stopped. Start the exact packaged
    # entry directly with files written earlier by the separate Rust seeder.
    # The fixture has no templates, so this still tests a fresh first launch.
    if (!$HistoryOnly) {
        $backText = Native-Label @(0x8fd4,0x56de)
        $back = Wait-NativeUI { Find-NativeUI $backText ([Windows.Automation.ControlType]::Button) } 'Settings Back control'
        Click-ExactNativeControl $back 'Settings Back control'
    }
    $label = Native-Label @(0x67e5,0x770b,0x5168,0x90e8,0x5386,0x53f2,0x8bb0,0x5f55)
    $oldHeader = Native-Label @(0x5386,0x53f2,0x8bb0,0x5f55)
    $oldToggle = Native-Label @(0x66f4,0x591a,0x6700,0x8fd1,0x8bb0,0x5f55)
    $expandRecent = Native-Label @(0x5c55,0x5f00,0x6700,0x8fd1,0x8bb0,0x5f55)
    $collapseRecent = Native-Label @(0x6536,0x8d77,0x6700,0x8fd1,0x8bb0,0x5f55)
    $copyLabel = Native-Label @(0x590d,0x5236,0x8fd9,0x6761,0x94fe,0x63a5)
    $unknown = Native-Label @(0x5230,0x671f,0x65f6,0x95f4,0x672a,0x77e5)
    $labelAdd = Native-Label @(0x6dfb,0x52a0,0x4e0a,0x4f20,0x6a21,0x677f)
    try {
        # The second instance owns its own fresh WebView2 profile. The mere
        # existence of an HWND does not mean the React document has booted.
        $add = Wait-NativeUI { Find-NativeUI $labelAdd ([Windows.Automation.ControlType]::Button) } 'restarted WebView document and first-run action' 125
        if ((Find-NativeUI $oldHeader ([Windows.Automation.ControlType]::Button)) -or
            (Find-NativeUI $oldToggle ([Windows.Automation.ControlType]::Button))) {
            throw 'The compact Home must not show duplicate history actions.'
        }
    } catch {
        Capture-VerifiedDesktop '08-history-fixture-diagnostic'
        throw
    }
    $toggle = Wait-NativeUI { $control=Find-NativeUI $expandRecent ([Windows.Automation.ControlType]::Button) -Focusable; if (Is-NativeVisibleRect $control) { $control } } 'separate recent-history footer button'
    $script:historyCopyProbe='not-attempted'
    try {
        $pair = Wait-NativeUI { Find-NativeHistoryCopy 'QA-link-9.txt' $copyLabel -Compact } 'newest plain filename and its right-hand Copy button'
    } catch {
        Write-Warning "Native compact history locator: $script:historyCopyProbe"
        throw
    }
    $addBounds = $add.Current.BoundingRectangle
    $nameBounds = $pair.NameBounds
    $copyBounds = $pair.Copy.Current.BoundingRectangle
    $toggleBounds = $toggle.Current.BoundingRectangle
    if (Is-NativeVisibleRect (Find-NativeUI $label ([Windows.Automation.ControlType]::Button))) { throw 'Compact Home displayed full history before expanding.' }
    $scale = [Math]::Max(1,[MdlQaBackdrop]::WindowDpi($script:nativeQaWindow)/96.0)
    $centerDelta = [Math]::Abs(($nameBounds.Top+$nameBounds.Height/2)-($copyBounds.Top+$copyBounds.Height/2))/$scale
    $compactApp=[MdlQaBackdrop]::AppBounds($script:nativeQaWindow)
    $leftGutter=($toggleBounds.Left-$compactApp.Left)/$scale
    $rightGutter=($compactApp.Right-$toggleBounds.Right)/$scale
    if (!(Is-NativeVisibleRect $add) -or $nameBounds.Top -lt ($addBounds.Bottom-2) -or $centerDelta -gt 5 -or
        [Math]::Abs($leftGutter-$rightGutter) -gt 2 -or $leftGutter -lt 7 -or $leftGutter -gt 18 -or
        $toggleBounds.Width/$scale -lt ($compactApp.Width/$scale)-36 -or
        $toggleBounds.Top -lt ([Math]::Max($nameBounds.Bottom,$copyBounds.Bottom)-2)) {
        throw 'Compact history needs filename/Copy on one row and the separate full inner-width disclosure below.'
    }
    if ((Find-NativeUI 'QA-link-9.txt' ([Windows.Automation.ControlType]::Button)) -or
        (Is-NativeVisibleRect (Find-NativeUI $unknown $null))) {
        throw 'Compact history must not turn the filename into a button or show expanded metadata.'
    }
    for ($i=1;$i -le 8;$i++) {
        if (Find-NativeHistoryNameBounds "QA-link-$i.txt") { throw 'Old recent rows must default to collapsed.' }
    }
    $null = Wait-NativeUI { Native-WidthMatches 232 } 'collapsed recent home returns to the 232-DIP Windows layout' 60
    $folded = [MdlQaBackdrop]::AppBounds($script:nativeQaWindow)
    Native-Frame '08-recent-five-collapsed-native'
    Assert-NativeBrandEdge '08-recent-five-collapsed-native'
    $compactFooter=Wait-NativeUI { $edge=Find-NativeUI $expandRecent ([Windows.Automation.ControlType]::Button); if(Is-NativeVisibleRect $edge){$edge} } 'visible compact footer after a native frame'
    $null=Measure-NativeCompactFooterGap ([MdlQaBackdrop]::AppBounds($script:nativeQaWindow)) $compactFooter.Current.BoundingRectangle $scale '08-recent-five-collapsed-native'
    $historyFixture=Join-Path $temporaryRoot 'mdl-history-appdata-v1'
    $historySourceDir=Join-Path $historyFixture (Native-Label @(0x793a,0x4f8b,0x20,0x6e90,0x6587,0x4ef6))
    Verify-NativeHistoryContext $nameBounds $true '08-history-context-compact-native' (Join-Path $historySourceDir 'QA-link-9.txt')
    $foldedRail=Get-NativeHomeRailOffsets

    Click-NativeHistoryName $pair.NameBounds
    Start-Sleep -Milliseconds 270
    if (!(Native-WidthMatches 232) -or ([MdlQaBackdrop]::AppBounds($script:nativeQaWindow)) -ne $folded -or
        (Find-NativeHistoryNameBounds 'QA-link-8.txt')) {
        throw 'The newest filename itself must not expand the recent-history drawer.'
    }
    $pair = Wait-NativeUI { Find-NativeHistoryCopy 'QA-link-9.txt' $copyLabel -Compact } 'compact Copy button remains available'
    $pair.Copy.SetFocus()
    $null = Wait-NativeUI { Is-NativeFocus $pair.Copy } 'right-hand compact Copy keyboard focus'
    $beforeCopy = [MdlQaBackdrop]::ClipboardSequence()
    $expectedCopy = 'https://download.example.invalid:9443/test-bucket/jobs/synthetic-9/QA-link-9.txt?X-Amz-Signature=fixture-only'
    Send-NativeKey '{ENTER}'
    $null = Wait-NativeUI {
        [MdlQaBackdrop]::ClipboardSequence() -ne $beforeCopy -and (Get-Clipboard -Raw) -ceq $expectedCopy
    } 'compact Copy wrote the exact seeded synthetic newest link without logging it'
    $toggle = Find-NativeUI $expandRecent ([Windows.Automation.ControlType]::Button) -Focusable
    $toggle.SetFocus()
    $null = Wait-NativeUI { Is-NativeFocus (Find-NativeUI $expandRecent ([Windows.Automation.ControlType]::Button)) } 'focus on expand recent history footer'
    $motion = [MdlQaBackdrop]::EnterAndSampleSize($script:nativeQaWindow,$process.Id,
        (Join-Path $out 'motion-home-native-resize.csv'),(Join-Path $out '12-home-drawer-open'))
    if ($motion -lt 3) { throw 'Native home expansion did not exhibit enough distinct widths on the animation-enabled runner.' }
    $null = Wait-NativeUI {
        (Find-NativeHistoryNameBounds 'QA-link-5.txt') -and
        ([MdlQaBackdrop]::AppBounds($script:nativeQaWindow)).Height -gt $folded.Height + 25 -and
        (Native-WidthMatches 430)
    } 'four earlier recent rows appear and real native window grows wider and taller' 60
    $expanded = [MdlQaBackdrop]::AppBounds($script:nativeQaWindow)
    if (![Windows.Forms.Screen]::FromHandle($script:nativeQaWindow).WorkingArea.Contains($expanded)) {
        throw 'Expanded home window crossed the monitor work area.'
    }
    Assert-NativeHomeMotionAnchor 'motion-home-native-resize.csv' $folded $expanded $scale
    Assert-NativeHomeRail $foldedRail (Get-NativeHomeRailOffsets)
    $seenCopies=@()
    for ($i=5;$i -le 9;$i++) {
        $rowFile = "QA-link-$i.txt"
        $rowPair = Wait-NativeUI { Find-NativeHistoryCopy $rowFile $copyLabel } "expanded recent row $i, including its own right-hand Copy"
        if ($rowPair.Delta -gt 4) {
            throw 'The right-hand Copy action must align to the filename line, not the center of the expanded record.'
        }
        foreach ($seen in $seenCopies) {
            if ([Windows.Automation.Automation]::Compare($rowPair.Copy,$seen)) {
                throw 'Expanded history reused one Copy control for different visible records.'
            }
        }
        $seenCopies += $rowPair.Copy
        if($i -eq 7){Verify-NativeHistoryContext $rowPair.NameBounds $false '08-history-context-legacy-native'}
    }
    for ($i=1;$i -le 4;$i++) {
        if (Find-NativeHistoryNameBounds "QA-link-$i.txt") { throw 'The recent drawer exceeded its five-row limit.' }
    }
    $expandedToggle = Wait-NativeUI {
        $t=Find-NativeUI $collapseRecent ([Windows.Automation.ControlType]::Button) -Focusable
        if (Is-NativeVisibleRect $t) { $t }
    } 'expanded footer changes its accessible name to collapse'
    $first = $expandedToggle.Current.BoundingRectangle
    $full = Wait-NativeUI { $a=Find-NativeUI $label ([Windows.Automation.ControlType]::Button) -Focusable; if (Is-NativeVisibleRect $a) { $a } } 'complete history next to collapse in the footer'
    $fullBounds = $full.Current.BoundingRectangle
    $sideGap = ($fullBounds.Left-$first.Right)/$scale
    $verticalGap = [Math]::Abs(($fullBounds.Top+$fullBounds.Height/2)-($first.Top+$first.Height/2))/$scale
    $rightInset = ($expanded.Right-$fullBounds.Right)/$scale
    $historyWidth = $fullBounds.Width/$scale
    if ($sideGap -lt 5 -or $sideGap -gt 12 -or $verticalGap -gt 4 -or
        [Math]::Abs($historyWidth-46) -gt 3 -or [Math]::Abs($rightInset-11) -gt 4 -or
        $first.Width -lt ($expanded.Width*0.72)) {
        throw 'The broad left collapse zone and the small independently clickable far-right history zone must share one footer.'
    }
    $last = Find-NativeHistoryNameBounds 'QA-link-5.txt'
    if ($first.Top -lt ($last.Bottom-2)) { throw 'The expanded disclosure must stay on a separate footer after the last visible record.' }
    if (![MdlQaBackdrop]::WheelExact($script:nativeQaWindow,$process.Id,[int]($last.Left+$last.Width/2),[int]($last.Top+$last.Height/2))) {
        throw 'Refusing a scroll wheel event outside the exact packaged test window.'
    }
    Start-Sleep -Milliseconds 240
    $afterWheel = (Find-NativeUI $collapseRecent ([Windows.Automation.ControlType]::Button)).Current.BoundingRectangle
    if ([Math]::Abs($first.Top-$afterWheel.Top) -gt 1 -or !(Is-NativeVisibleRect (Find-NativeUI $labelAdd ([Windows.Automation.ControlType]::Button)))) {
        throw 'The fully fitting home surface scrolled when all five rows already fit.'
    }
    Native-Frame '08-recent-five-native'
    Assert-NativeBrandEdge '08-recent-five-native'
    $toggle = Find-NativeUI $collapseRecent ([Windows.Automation.ControlType]::Button) -Focusable
    $toggle.SetFocus()
    $null = Wait-NativeUI { Is-NativeFocus (Find-NativeUI $collapseRecent ([Windows.Automation.ControlType]::Button)) } 'expanded footer regains focus'
    $null = [MdlQaBackdrop]::EnterAndSampleSize($script:nativeQaWindow,$process.Id,
        (Join-Path $out 'motion-home-native-close.csv'),(Join-Path $out '12-home-drawer-close'))
    $null = Wait-NativeUI {
        $foldedToggle=Find-NativeUI $expandRecent ([Windows.Automation.ControlType]::Button) -Focusable
        !(Find-NativeHistoryNameBounds 'QA-link-8.txt') -and
        (Is-NativeVisibleRect $foldedToggle) -and (Is-NativeFocus $foldedToggle) -and
        [Windows.Automation.Automation]::Compare($toggle,$foldedToggle) -and
        [Math]::Abs(([MdlQaBackdrop]::AppBounds($script:nativeQaWindow)).Height-$folded.Height) -le 3 -and
        [Math]::Abs(([MdlQaBackdrop]::AppBounds($script:nativeQaWindow)).Width-$folded.Width) -le 3
    } 'same footer retains focus, changes to expand and returns to one visible record at original HWND height' 60
    Assert-NativeHomeMotionAnchor 'motion-home-native-close.csv' $folded $expanded $scale
    $restored=[MdlQaBackdrop]::AppBounds($script:nativeQaWindow)
    if ([Math]::Abs($restored.Left-$folded.Left) -gt 1 -or [Math]::Abs($restored.Top-$folded.Top) -gt 1) {
        throw 'Native Home did not restore its original left/top after collapse.'
    }

    $toggle = Wait-NativeUI { Find-NativeUI $expandRecent ([Windows.Automation.ControlType]::Button) -Focusable } 'separate footer button after re-collapse'
    Click-ExactNativeControl $toggle 'expand recent history from its footer again'
    $button = Wait-NativeUI { Find-NativeUI $label ([Windows.Automation.ControlType]::Button) -Focusable } 'full history action on expanded Home'
    Optional-ScrollNative $button
    Click-ExactNativeControl $button 'full history action on expanded Home'
    Verify-NativeHistoryDate
    $null = Wait-NativeUI { Find-NativeUI 'QA-link-1.txt' $null } 'older entry from the encrypted history after a new app process'
    Native-Frame '09-history-after-restart-native'
    Assert-NativeBrandEdge '09-history-after-restart-native'
    Write-Host "PASS: native compact Home puts the newest plain filename and working keyboard Copy on one row, with a separate disclosure below. The filename does not expand it. The disclosure shows four older records, each with Copy (HWND $($folded.Width)x$($folded.Height) -> $($expanded.Width)x$($expanded.Height); $motion sampled widths), no unnecessary outer scrolling, and restores the original height. Full history still opens older encrypted records."
    if (!$HistoryOnly) { Verify-NativeHistorySource }
}

function Verify-PackagedExplorerHandoff {
    # Keep this check additive: same packaged app, same scoped profile; no external targets.
    if (!$Desktop) { return }
    $owner = $process.Id
    $unicode = Native-Label @(0x822a,0x62cd)
    $inputs = @((Join-Path $run ('QA '+$unicode+' 1.txt')),(Join-Path $run 'QA file 2.txt'))
    $closeLabel = Native-Label @(0x5173,0x95ed)
    $background = Native-Label @(0x8f6c,0x5165,0x540e,0x53f0)
    $notUploaded = Native-Label @(0x6587,0x4ef6,0x5c1a,0x672a,0x4e0a,0x4f20,0xff0c,0x8bf7,0x5148,0x8bbe,0x7f6e,0x9ed8,0x8ba4,0x6a21,0x677f,0x3002)
    Set-NativePin $true
    $closeBtn = Wait-NativeUI { Find-NativeUI $closeLabel ([Windows.Automation.ControlType]::Button) } 'titlebar Close button'
    $closeBtn.SetFocus()
    $null = Wait-NativeUI { Is-NativeFocus (Find-NativeUI $closeLabel ([Windows.Automation.ControlType]::Button)) } 'Close button focus'
    Send-NativeKey '{ENTER}'
    $trayChoice = Wait-NativeUI { Find-NativeUI $background ([Windows.Automation.ControlType]::Button) } 'first-close background choice'
    Click-ExactNativeControl $trayChoice 'visible first-close background action'
    try {
        $null = Wait-NativeUI { ![MdlQaBackdrop]::IsWindowVisible($script:nativeQaWindow) } 'same app entered tray'
    } catch {
        $failure = $_
        $stillOpen = $false
        try { $stillOpen = [bool](Find-NativeUI $background ([Windows.Automation.ControlType]::Button)) } catch {}
        $exactForeground = [MdlQaBackdrop]::HasExactForeground($script:nativeQaWindow,$owner)
        Write-Warning "Native background action did not hide original HWND: choice-visible=$stillOpen; foreground-owned=$exactForeground."
        try { Capture-VerifiedDesktop '10-explorer-tray-transition-diagnostic-native' } catch {}
        throw $failure
    }
    foreach ($file in $inputs) { [IO.File]::WriteAllText($file,'synthetic no-upload fixture') }
    $children = @()
    try {
        foreach ($file in $inputs) {
            $info = [Diagnostics.ProcessStartInfo]::new($exe)
            $info.UseShellExecute = $false
            $info.WorkingDirectory = $portable
            $info.Arguments = '--explorer-upload -- "'+$file+'"'
            $info.EnvironmentVariables['LOCALAPPDATA'] = $local
            $children += [Diagnostics.Process]::Start($info)
        }
        foreach ($child in $children) {
            if (!$child.WaitForExit(7000) -or $child.ExitCode -ne 0) { throw 'The packaged Explorer launcher did not exit after handoff.' }
        }
        $null = Wait-NativeUI { [MdlQaBackdrop]::IsWindowVisible($script:nativeQaWindow) } 'original window restored from the tray by Explorer handoff'
        $null = Wait-NativeUI { Find-NativeUI $notUploaded $null } 'explicit no-default, no-upload state in original PID'
        if (![MdlQaBackdrop]::AlwaysOnTop($script:nativeQaWindow)) { throw 'Topmost window style was lost on tray restore.' }

        if ($process.HasExited -or $owner -ne $process.Id) { throw 'Original packaged app instance did not survive Explorer handoff.' }
        Native-Frame '10-explorer-no-default-native'
        Write-Output 'PASS: packaged app accepted two Unicode or spaced Explorer command-line launches into one tray instance, restored that same native window, and asked for a default template without uploading.'
    } finally {
        foreach ($child in $children) {
            if (!$child.HasExited) { try { $child.Kill() } catch {} }
            $child.Dispose()
        }
    }
}

function Set-QANativeTemplateField([string]$Label,[string]$Value,[switch]$QuietValue) {
    $edit = Wait-NativeUI { Find-NativeUI $Label ([Windows.Automation.ControlType]::Edit) } 'synthetic template editor field'
    Optional-ScrollNative $edit
    $edit.SetFocus()
    $null = Wait-NativeUI { Is-NativeFocus $edit } 'focus on synthetic template editor'
    Send-NativeKey '^a'
    Send-NativeKey $Value -QuietValue:$QuietValue
}
function Add-QANativeTemplate([string]$Name,[string]$Suffix) {
    $addLabel = Native-Label @(0x65b0,0x589e,0x6a21,0x677f)
    $saveLabel = Native-Label @(0x4fdd,0x5b58,0x6a21,0x677f)
    $managerBackLabel = Native-Label @(0x8fd4,0x56de,0x8bbe,0x7f6e)
    $add = Wait-NativeUI { Find-NativeUI $addLabel ([Windows.Automation.ControlType]::Button) } 'manager new template button'
    Click-ExactNativeControl $add 'manager new template button'
    Set-QANativeTemplateField (Native-Label @(0x6a21,0x677f,0x540d,0x79f0)) $Name
    Set-QANativeTemplateField (Native-Label @(0x4e0a,0x4f20,0x5730,0x5740)) "https://upload-$Suffix.example.invalid"
    Set-QANativeTemplateField (Native-Label @(0x4e0b,0x8f7d,0x94fe,0x63a5,0x5730,0x5740)) "https://download-$Suffix.example.invalid"
    Set-QANativeTemplateField 'Access Key' "qa-synthetic-$Suffix" -QuietValue
    Set-QANativeTemplateField 'Secret Key' "qa-secret-$Suffix" -QuietValue
    Set-QANativeTemplateField 'Bucket' "qa-bucket-$Suffix"
    $save = Wait-NativeUI { Find-NativeUI $saveLabel ([Windows.Automation.ControlType]::Button) } 'save synthetic template'
    Optional-ScrollNative $save
    $save.SetFocus()
    $null = Wait-NativeUI { Is-NativeFocus $save } 'focus on synthetic Save'
    Send-NativeKey '{ENTER}'
    $null = Wait-NativeUI {
        (Find-NativeUI $managerBackLabel ([Windows.Automation.ControlType]::Button)) -and
        (Find-NativeUI $Name ([Windows.Automation.ControlType]::Button)) -and
        !(Find-NativeUI $saveLabel ([Windows.Automation.ControlType]::Button))
    } 'saving returned to template manager with the new row' 55
}
function Read-QANativeTemplateOrder {
    $cipher = [IO.File]::ReadAllBytes((Join-Path $local 'MinioDropLink/templates.dat'))
    $plain = [Security.Cryptography.ProtectedData]::Unprotect($cipher,$null,[Security.Cryptography.DataProtectionScope]::CurrentUser)
    try {
        $book = [Text.Encoding]::UTF8.GetString($plain) | ConvertFrom-Json
        $names = @($book.Templates | ForEach-Object { $_.Name })
        $defaultId = Property $book 'ExplorerDefaultTemplateId'
        $defaultRow = @($book.Templates | Where-Object { $_.TemplateId -ceq $defaultId })
        # Return only non-sensitive identity and order, not endpoints or fixture credentials.
        $defaultName = if ($defaultRow.Count -eq 1) { $defaultRow[0].Name } else { $null }
        return [pscustomobject]@{Names=$names; DefaultName=$defaultName}
    } finally { [Array]::Clear($plain,0,$plain.Length) }
}
function Test-QANativeCredentialField([string]$Label,[string]$Expected) {
    $edit = Find-NativeUI $Label ([Windows.Automation.ControlType]::Edit)
    if (!$edit -or !$edit.Current.IsEnabled -or
        $edit.GetCurrentPropertyValue([Windows.Automation.AutomationElement]::IsPasswordProperty) -ne $false) {
        return $false
    }
    $pattern = $null
    if (!$edit.TryGetCurrentPattern([Windows.Automation.ValuePattern]::Pattern,[ref]$pattern)) { return $false }
    return [String]::Equals($pattern.Current.Value,$Expected,[StringComparison]::Ordinal)
}
function Assert-QANativeNoCredentialsOutsideEditor {
    foreach ($label in @('Access Key','Secret Key')) {
        if (Find-NativeUI $label ([Windows.Automation.ControlType]::Edit)) {
            throw 'An edit control for template credentials remained reachable outside its editor.'
        }
    }
    foreach ($label in @('qa-synthetic-a','qa-secret-a','qa-synthetic-b','qa-secret-b')) {
        if (Find-NativeUI $label $null) { throw 'A synthetic credential leaked into non-editor accessible text.' }
    }
}
function Open-QANativeSavedTemplate([string]$Name,[string]$Suffix) {
    $editor = Native-Label @(0x7f16,0x8f91,0x6a21,0x677f)
    $row = Wait-NativeUI { Find-NativeUI $Name ([Windows.Automation.ControlType]::Button) } 'saved synthetic template manager row'
    Click-ExactNativeControl $row 'saved synthetic template editor'
    $null = Wait-NativeUI {
        (Find-NativeUI $editor $null) -and
        (Test-QANativeCredentialField 'Access Key' "qa-synthetic-$Suffix") -and
        (Test-QANativeCredentialField 'Secret Key' "qa-secret-$Suffix")
    } 'saved editor exposes only this synthetic template in enabled plaintext fields' 65
    foreach ($label in @('Access Key','Secret Key')) {
        $field = Find-NativeUI $label ([Windows.Automation.ControlType]::Edit)
        Optional-ScrollNative $field
        $field.SetFocus()
        $null = Wait-NativeUI { (Is-NativeFocus $field) -and (Is-NativeVisibleRect $field) } 'saved credential field is visible and keyboard focusable'
    }
}
function Return-QANativeSavedTemplate {
    $labelBack = Native-Label @(0x8fd4,0x56de)
    $managerBackLabel = Native-Label @(0x8fd4,0x56de,0x8bbe,0x7f6e)
    $back = Wait-NativeUI { Find-NativeUI $labelBack ([Windows.Automation.ControlType]::Button) } 'back from synthetic credential editor'
    Click-ExactNativeControl $back 'back from synthetic credential editor'
    $null = Wait-NativeUI { Find-NativeUI $managerBackLabel ([Windows.Automation.ControlType]::Button) } 'manager after closing the saved editor'
    Assert-QANativeNoCredentialsOutsideEditor
}
function Verify-NativeTemplateCredentials {
    # The native capture process owns a private runtime profile, not the
    # runner's regular profile. Only the two synthetic records above are read.
    if ($env:RUNNER_ENVIRONMENT -ne 'github-hosted') {
        throw 'Credential UIA checks are permitted only in a disposable GitHub-hosted Windows runner.'
    }
    Assert-QANativeNoCredentialsOutsideEditor
    Open-QANativeSavedTemplate 'CI Alpha' 'a'
    Return-QANativeSavedTemplate
    Open-QANativeSavedTemplate 'CI Bravo' 'b'
    Return-QANativeSavedTemplate
    $managerBackLabel = Native-Label @(0x8fd4,0x56de,0x8bbe,0x7f6e)
    $managerEntry = Native-Label @(0x6a21,0x677f,0x7ba1,0x7406)
    $out = Wait-NativeUI { Find-NativeUI $managerBackLabel ([Windows.Automation.ControlType]::Button) } 'back from template manager'
    Click-ExactNativeControl $out 'back from template manager'
    $in = Wait-NativeUI { Find-NativeUI $managerEntry ([Windows.Automation.ControlType]::Button) } 'return to the template manager'
    Assert-QANativeNoCredentialsOutsideEditor
    Click-ExactNativeControl $in 'return to the template manager'
    Open-QANativeSavedTemplate 'CI Alpha' 'a'
    Return-QANativeSavedTemplate
    # Intentionally no screenshot while the credentials are visible.
    Write-Output 'PASS: native UIA switched saved template A to B and reopened A; only the active saved editor displayed its enabled plaintext fields. The manager and settings did not expose these fixture values.'
}
function Get-QAHomeButton([string]$Label) {
    return Wait-NativeUI {
        $n=Find-NativeUI $Label ([Windows.Automation.ControlType]::Button)
        if (Is-NativeVisibleRect $n) { $n }
    } 'visible known control in the synthetic Home layout'
}
function Assert-NativeInk([string]$Frame,[string]$Kind,$Rect,$App,[double]$Scale,[switch]$Accent,[switch]$Dots) {
    $ink=[MdlQaBackdrop]::ReadInk((Join-Path $out "$Frame.png"),$App,$Rect.Left,$Rect.Top,$Rect.Right,$Rect.Bottom,$Scale,[bool]$Accent)
    if (!$ink -or $ink.Pixels -lt 4 -or $ink.Width/$Scale -lt 4 -or $ink.Width/$Scale -gt 27 -or
        [Math]::Abs($ink.CenterX-($Rect.Left+$Rect.Width/2))/$Scale -gt 4 -or
        [Math]::Abs($ink.CenterY-($Rect.Top+$Rect.Height/2))/$Scale -gt 6 -or ($Dots -and $ink.Groups -ne 3)) {
        $counts=if ($ink) {"pixels=$($ink.Pixels); groups=$($ink.Groups); width=$([Math]::Round($ink.Width/$Scale,1)); dx=$([Math]::Round(($ink.CenterX-($Rect.Left+$Rect.Width/2))/$Scale,1))"} else {'no controlled pixel crop'}
        throw "Native $Kind visible glyph was not centered/recognizable in $Frame ($counts)."
    }
    return [pscustomobject]@{kind=$Kind; pixels=$ink.Pixels; groups=$ink.Groups; widthDip=[Math]::Round($ink.Width/$Scale,2);
        centerDeltaDip=[Math]::Round(($ink.CenterX-($Rect.Left+$Rect.Width/2))/$Scale,2)}
}
function Get-QARecentRowBounds {
    $label=Native-Label @(0x6700,0x8fd1,0x5b8c,0x6210)
    $root=[Windows.Automation.AutomationElement]::FromHandle($script:nativeQaWindow)
    $cond=[Windows.Automation.PropertyCondition]::new([Windows.Automation.AutomationElement]::NameProperty,$label)
    $nodes=$root.FindAll([Windows.Automation.TreeScope]::Descendants,$cond)
    for($i=0;$i -lt [Math]::Min(6,$nodes.Count);$i++){
        $node=$nodes[$i]
        if (!(Is-NativeVisibleRect $node) -or !(Find-NativeUI 'QA-link-9.txt' $null -within $node)) { continue }
        $list=$node.Current.BoundingRectangle
        if($list.Width -ge 100){return $list}
    }
    return $null
}
function Test-QAConfiguredHomeSnapshot([string]$Theme,[string]$Phase,[string]$RouteLabel) {
    $expanded=$Phase -eq 'expanded'
    $expectedWidth=if ($expanded) { 430 } else { 232 }
    $null=Wait-NativeUI { Native-WidthMatches $expectedWidth } 'settled configured native Home dimensions' 65
    $frame="13-home-$Theme-$Phase-native"
    Native-Frame $frame | Out-Host
    Assert-NativeBrandEdge $frame
    $app=[MdlQaBackdrop]::AppBounds($script:nativeQaWindow)
    $scale=[MdlQaBackdrop]::WindowDpi($script:nativeQaWindow)/96.0
    $dropLabel=Native-Label @(0x62d6,0x5165,0x6587,0x4ef6,0x6216,0x70b9,0x51fb,0x9009,0x62e9)
    $drop=(Get-QAHomeButton $dropLabel).Current.BoundingRectangle
    $expandLabel=Native-Label @(0x5c55,0x5f00,0x6700,0x8fd1,0x8bb0,0x5f55)
    $collapseLabel=Native-Label @(0x6536,0x8d77,0x6700,0x8fd1,0x8bb0,0x5f55)
    $fullLabel=Native-Label @(0x67e5,0x770b,0x5168,0x90e8,0x5386,0x53f2,0x8bb0,0x5f55)
    $foldLabel=if($expanded){$collapseLabel}else{$expandLabel}
    $toggle=(Get-QAHomeButton $foldLabel).Current.BoundingRectangle
    $footerGapDip=if(!$expanded){Measure-NativeCompactFooterGap $app $toggle $scale $frame}else{$null}
    $footerRight=$toggle.Right
    if($expanded){
        $history=(Get-QAHomeButton $fullLabel).Current.BoundingRectangle
        if([Math]::Abs($history.Width/$scale-46) -gt 2.5 -or ($history.Left-$toggle.Right)/$scale -lt 4 -or
            [Math]::Abs(($history.Top+$history.Height/2)-($toggle.Top+$toggle.Height/2))/$scale -gt 3){
            throw 'The independent 46-DIP history action and disclosure must share one footer row.'
        }
        $footerRight=$history.Right
    } elseif(Is-NativeVisibleRect (Find-NativeUI $fullLabel ([Windows.Automation.ControlType]::Button))){
        throw 'The independent history action was visible while the drawer was closed.'
    }
    if([Math]::Abs(($toggle.Left-$drop.Left)/$scale) -gt 2.5 -or [Math]::Abs(($footerRight-$drop.Right)/$scale) -gt 2.5){
        throw "Native $Phase footer and drop zone do not share their inner edges."
    }
    $row=Get-QARecentRowBounds
    if($row){
        if([Math]::Abs(($row.Left-$drop.Left)/$scale) -gt 2.5 -or [Math]::Abs(($row.Right-$drop.Right)/$scale) -gt 2.5){
            throw "Native $Phase history and drop zone do not share their inner edges."
        }
    } else {
        Write-Host "LIMIT: $frame UIA did not expose the history list container. Its rendered rows are in the native screenshot; their exact edges were not automatically asserted."
    }
    $glyph=@((Assert-NativeInk $frame 'upload mark' $drop $app $scale -Accent),
            (Assert-NativeInk $frame 'footer mark' $toggle $app $scale -Dots:(!$expanded)))
    $actions=[ordered]@{
        template=$RouteLabel
        activity=(Native-Label @(0x67e5,0x770b,0x4e0a,0x4f20,0x8fdb,0x5ea6))
        pin=(Native-Label @(0x7a97,0x53e3,0x7f6e,0x9876))
        settings=(Native-Label @(0x8bbe,0x7f6e))
        minimize=(Native-Label @(0x6700,0x5c0f,0x5316))
        close=(Native-Label @(0x5173,0x95ed))
    }
    $byName=[ordered]@{}
    $previous=$null
    foreach($key in $actions.Keys){
        $current=(Get-QAHomeButton $actions[$key]).Current.BoundingRectangle
        if(($current.Top-$app.Top)/$scale -gt 43 -or $current.Bottom -gt $drop.Top -or
            ($previous -and ($current.Left -lt $previous.Right-1 -or
                [Math]::Abs(($current.Top+$current.Height/2)-($previous.Top+$previous.Height/2))/$scale -gt 2.5))){
            throw "Native $Phase title action $key wraps, overlaps, or sits off the shared row."
        }
        $byName[$key]=[Math]::Round(($app.Right-$current.Right)/$scale,2)
        $glyph+=Assert-NativeInk $frame "titlebar $key" $current $app $scale
        $previous=$current
    }
    if($byName.close -lt 5 -or $byName.close -gt 16){
        throw "Native $Phase close control is not in the right chrome gutter."
    }
    $luma=Header-Lightness $frame
    if(($Theme -eq 'light' -and $luma -lt 140) -or ($Theme -eq 'dark' -and $luma -gt 125)){
        throw "Native captured $Phase frame did not show the requested $Theme palette ($luma)."
    }
    $report=[pscustomobject]@{theme=$Theme;phase=$Phase;widthPx=$app.Width;heightPx=$app.Height;scale=$scale;
        historyEdgesVerified=[bool]$row;footerGapDip=$footerGapDip;rightActionOffsetsDip=$byName;glyphs=$glyph}
    $report | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath (Join-Path $out "$frame.json") -Encoding UTF8
    Write-Host "PASS: packaged native $Theme $Phase Home at $expectedWidth DIP, checked footer/drop alignment, actual centered marks, and six painted titlebar actions."
    return $report
}
function Verify-QAConfiguredHomeLayouts([string]$Theme,[string]$RouteLabel) {
    if(!$HistoryFixture){Write-Host 'LIMIT: no recent-record fixture supplied; configured Home drawer layouts not measured.';return}
    Assert-QANativeNoCredentialsOutsideEditor
    $fold=Test-QAConfiguredHomeSnapshot $Theme 'compact' $RouteLabel
    $expandLabel=Native-Label @(0x5c55,0x5f00,0x6700,0x8fd1,0x8bb0,0x5f55)
    $collapseLabel=Native-Label @(0x6536,0x8d77,0x6700,0x8fd1,0x8bb0,0x5f55)
    Click-ExactNativeControl (Get-QAHomeButton $expandLabel) 'configured footer opens recent history'
    $wide=Test-QAConfiguredHomeSnapshot $Theme 'expanded' $RouteLabel
    Click-ExactNativeControl (Get-QAHomeButton $collapseLabel) 'configured footer closes recent history'
    $closed=Test-QAConfiguredHomeSnapshot $Theme 'reclosed' $RouteLabel
    foreach($key in $fold.rightActionOffsetsDip.Keys){
        if([Math]::Abs($fold.rightActionOffsetsDip[$key]-$wide.rightActionOffsetsDip[$key]) -gt 2.5 -or
            [Math]::Abs($fold.rightActionOffsetsDip[$key]-$closed.rightActionOffsetsDip[$key]) -gt 2.5){
            throw "Native $Theme titlebar $key does not keep its right-edge anchor through expansion and closing."
        }
    }
    if([Math]::Abs($fold.heightPx-$closed.heightPx) -gt 3){throw 'Configured Home did not recover its prior height.'}
}
function Set-QAHomeLightTheme {
    $settingsLabel=Native-Label @(0x8bbe,0x7f6e)
    $generalLabel=Native-Label @(0x901a,0x7528)
    $labelBack=Native-Label @(0x8fd4,0x56de)
    $labelTheme=Native-Label @(0x5916,0x89c2)
    $labelSystem=Native-Label @(0x8ddf,0x968f,0x7cfb,0x7edf)
    $labelLight=Native-Label @(0x6d45,0x8272)
    $labelDark=Native-Label @(0x6697,0x8272)
    $labelAbout=Native-Label @(0x5173,0x4e8e)
    Click-ExactNativeControl (Get-QAHomeButton $settingsLabel) 'settings to switch the synthetic Home palette'
    Click-ExactNativeControl (Get-QAHomeButton $generalLabel) 'General to switch the synthetic Home palette'
    $null=Open-NativeThemePicker
    Send-NativeKey '{HOME}'
    Send-NativeKey '{DOWN}'
    Send-NativeKey '{ENTER}'
    $null=Wait-NativeUI { Native-ClosedPicker } 'light theme selection returns focus in General'
    Click-ExactNativeControl (Get-QAHomeButton $labelBack) 'General back after light theme'
    $null=Wait-NativeUI { Current-AboutButton } 'settings landing after applying light theme'
    Click-ExactNativeControl (Get-QAHomeButton $labelBack) 'Home after light theme'
}
function Assert-QATransferFrames([string]$Prefix,[int]$Count,$App,$IdleRect) {
    # Compare only the real idle panel content, excluding the trigger/hover
    # pixels. Native capture inputs were guarded by the same exact HWND/PID.
    $x=[int][Math]::Floor($IdleRect.Left-$App.Left)
    $y=[int][Math]::Floor($IdleRect.Top-$App.Top)
    $w=[int][Math]::Ceiling($IdleRect.Width)
    $h=[int][Math]::Ceiling($IdleRect.Height)
    $metric=[MdlQaBackdrop]::TransitionMix($Prefix,$Count,$x,$y,$w,$h)
    if(!$metric -or $metric.SignalPixels -lt 8){
        Write-Host 'LIMIT: the idle panel did not supply enough changed pixels at its known screen bounds for transition measurement.'
    } elseif($metric.DistinctSteps -lt 2) {
        Write-Host ("LIMIT: sampled compositor endpoints differ but intermediate states could not be separated (samples={0}; peakGapMs={1}; signal pixels={2}); not proof of smooth motion." -f
            $metric.DistinctSteps,$metric.PeakGap,$metric.SignalPixels)
    } else {
        Write-Host ("PASS: actual idle-panel compositor trace found {0} distinct intermediate paint levels (10 to 90 percent between stable endpoints; signal pixels={1}; peakGapMs={2})." -f
            $metric.DistinctSteps,$metric.SignalPixels,$metric.PeakGap)
    }
}
function Verify-QAIdleTransfer([string]$Theme) {
    $openLabel=Native-Label @(0x67e5,0x770b,0x4e0a,0x4f20,0x8fdb,0x5ea6)
    $closeLabel=Native-Label @(0x6536,0x8d77,0x4e0a,0x4f20,0x8fdb,0x5ea6)
    $idleLabel=Native-Label @(0x6682,0x65e0,0x4e0a,0x4f20)
    $null=Wait-NativeUI { Native-WidthMatches 232 } 'settled configured Home before opening idle progress'
    Native-Frame "13-home-$Theme-idle-transfer-before-native"
    $p=$script:nativeQaWindow
    $before=[MdlQaBackdrop]::AppBounds($p)
    $count=26
    $openPrefix=Join-Path $out "14-transfer-$Theme-open"
    $closePrefix=Join-Path $out "14-transfer-$Theme-close"
    $trigger=Get-QAHomeButton $openLabel
    $r=$trigger.Current.BoundingRectangle
    if(![MdlQaBackdrop]::RecordExact($p,$process.Id,[int]($r.Left+$r.Width/2),[int]($r.Top+$r.Height/2),$openPrefix,$false,$count)){
        throw 'Opening progress was not captured in the same foreground HWND at fixed position and size.'
    }
    $idle=Wait-NativeUI { $n=Find-NativeUI $idleLabel $null; if(Is-NativeVisibleRect $n){$n} } 'configured idle transfer shows no uploads'
    $idleRect=$idle.Current.BoundingRectangle
    Native-Frame "13-home-$Theme-idle-transfer-native"
    if([MdlQaBackdrop]::AppBounds($p) -ne $before){throw 'Opening progress resized or moved the Home HWND.'}
    $null=Get-QAHomeButton $closeLabel
    if(![MdlQaBackdrop]::RecordExact($p,$process.Id,0,0,$closePrefix,$true,$count)){
        throw 'Dismissing progress with Escape was not captured in the same foreground HWND at fixed position and size.'
    }
    $null=Wait-NativeUI {
        $trigger=Find-NativeUI $openLabel ([Windows.Automation.ControlType]::Button)
        (Is-NativeVisibleRect $trigger) -and !(Is-NativeVisibleRect (Find-NativeUI $idleLabel $null))
    } 'Escape closes the overlay without leaving Home'
    Native-Frame "13-home-$Theme-idle-transfer-closed-native"
    if([MdlQaBackdrop]::AppBounds($p) -ne $before){throw 'Closing progress resized or moved the Home HWND.'}
    Assert-QATransferFrames $openPrefix $count $before $idleRect
    Assert-QATransferFrames $closePrefix $count $before $idleRect
}
function Verify-NativeTemplateManager {
    # Run after the no-default Explorer QA, which must see an untouched empty
    # profile. No template below can reach a network: endpoints are .invalid
    # and this phase invokes only settings controls, never a transfer action.
    $managerBackLabel = Native-Label @(0x8fd4,0x56de,0x8bbe,0x7f6e)
    $null = Wait-NativeUI { Find-NativeUI $managerBackLabel ([Windows.Automation.ControlType]::Button) } 'Explorer no-default setup opens template manager directly'
    Add-QANativeTemplate 'CI Alpha' 'a'
    Add-QANativeTemplate 'CI Bravo' 'b'
    $first = Read-QANativeTemplateOrder
    if ($first.Names.Count -ne 2 -or $first.DefaultName) {
        throw 'Saving two named templates did not preserve the explicit unset default.'
    }
    $firstName = $first.Names[0]
    $secondName = $first.Names[1]
    $defaultLabel = Native-Label @(0x8bbe,0x4e3a,0x9ed8,0x8ba4)
    $defaultButton = Wait-NativeUI { Find-NativeUI $defaultLabel ([Windows.Automation.ControlType]::Button) } 'first template explicit default button'
    Click-ExactNativeControl $defaultButton 'set first template as default'
    $null = Wait-NativeUI { (Read-QANativeTemplateOrder).DefaultName -ceq $firstName } 'explicit first default saved into DPAPI'
    $pin = (Native-Label @(0x5c06,0x20)) + $secondName + (Native-Label @(0x20,0x7f6e,0x9876,0x5e76,0x8bbe,0x4e3a,0x9ed8,0x8ba4))
    $secondButton = Wait-NativeUI { Find-NativeUI $pin ([Windows.Automation.ControlType]::Button) } 'promote second template action'
    Click-ExactNativeControl $secondButton 'promote second template and set default'
    $null = Wait-NativeUI {
        $meta = Read-QANativeTemplateOrder
        $top = Find-NativeUI $secondName ([Windows.Automation.ControlType]::Button)
        $next = Find-NativeUI $firstName ([Windows.Automation.ControlType]::Button)
        ($meta.Names -join ',') -ceq "$secondName,$firstName" -and $meta.DefaultName -ceq $secondName -and
        $top -and $next -and $top.Current.BoundingRectangle.Top -lt $next.Current.BoundingRectangle.Top
    } 'promoted row visibly first and protected default follows exact order'
    Wait-NativeFixedSettings 'Populated template manager'
    Native-Frame '10-template-order-default-native'
    Assert-NativeBrandEdge '10-template-order-default-native'
    $move = (Native-Label @(0x4e0b,0x79fb,0x20)) + $secondName
    $down = Wait-NativeUI { Find-NativeUI $move ([Windows.Automation.ControlType]::Button) } 'move-down action on promoted template'
    Click-ExactNativeControl $down 'move the promoted template back down'
    $null = Wait-NativeUI {
        $meta = Read-QANativeTemplateOrder
        ($meta.Names -join ',') -ceq "$firstName,$secondName" -and $meta.DefaultName -ceq $firstName
    } 'moving the first row down persists the new first template as default'
    Write-Output 'PASS: native editor saved two disposable templates back to their manager; no implicit default on save, explicit default, promotion and move-down preserve rendered order and the DPAPI default identity.'
    Verify-NativeTemplateCredentials

    # The actual configured compact screen exposes the template in the
    # titlebar, never in the drop target. No synthetic upload is invoked.
    $managerBack = Wait-NativeUI { Find-NativeUI $managerBackLabel ([Windows.Automation.ControlType]::Button) } 'manager back before configured Home'
    Click-ExactNativeControl $managerBack 'return to settings after fixture setup'
    $goHomeLabel = Native-Label @(0x8fd4,0x56de)
    $goHome = Wait-NativeUI { Find-NativeUI $goHomeLabel ([Windows.Automation.ControlType]::Button) } 'settings back before configured Home'
    Click-ExactNativeControl $goHome 'return to configured compact Home'
    $uploadRouteLabel=(Native-Label @(0x4e0a,0x4f20,0x6a21,0x677f,0xff1a)) + 'CI Alpha ' + [char]0x00b7 + ' qa-bucket-a'
    $dropLabel=Native-Label @(0x62d6,0x5165,0x6587,0x4ef6,0x6216,0x70b9,0x51fb,0x9009,0x62e9)
    $route = Wait-NativeUI { $el=Find-NativeUI $uploadRouteLabel ([Windows.Automation.ControlType]::Button) -Focusable; if (Is-NativeVisibleRect $el) { $el } } 'template icon in configured compact titlebar'
    $drop = Wait-NativeUI { $el=Find-NativeUI $dropLabel ([Windows.Automation.ControlType]::Button); if (Is-NativeVisibleRect $el) { $el } } 'configured upload target'
    if ($route.Current.BoundingRectangle.Bottom -gt $drop.Current.BoundingRectangle.Top) {
        throw 'The template selector overlaps the compact upload box.'
    }
    Native-Frame '11-configured-compact-home-native'
    Assert-NativeBrandEdge '11-configured-compact-home-native'
    Click-ExactNativeControl $route 'titlebar template selector'
    $null = Wait-NativeUI {
        $picker=Find-NativeUI $uploadRouteLabel ([Windows.Automation.ControlType]::List)
        if (Is-NativeVisibleRect $picker) { $picker }
    } 'valid template popup in configured compact native surface'
    Native-Frame '11-configured-compact-template-menu-native'
    Send-NativeKey '{ESC}'
    $null=Wait-NativeUI { !(Find-NativeUI $uploadRouteLabel ([Windows.Automation.ControlType]::List)) } 'configured Home dismissed its template listbox'
    Write-Output 'PASS: configured compact Home keeps the template icon completely above the upload box; the genuine Windows WebView2 opens its listbox inside the native outer bounds.'
    Verify-QAConfiguredHomeLayouts 'dark' $uploadRouteLabel
    Verify-QAIdleTransfer 'dark'
    Set-QAHomeLightTheme
    Verify-QAConfiguredHomeLayouts 'light' $uploadRouteLabel
    Verify-QAIdleTransfer 'light'
    Write-Output 'LIMIT: these native screenshots exercise configured idle and drawer states; this fixture never starts an active upload, and this is not mixed-monitor or actual desktop Acrylic validation.'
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
    private int split = int.MinValue;
    [DllImport("dwmapi.dll")] private static extern int DwmFlush();
    [DllImport("winmm.dll")] private static extern uint timeBeginPeriod(uint milliseconds);
    [DllImport("winmm.dll")] private static extern uint timeEndPeriod(uint milliseconds);
    public static bool CaptureSplit(IntPtr handle,int pid,string prefix) {
        if(instance==null || !FocusExact(handle,pid))return false;
        var app=AppBounds(handle);
        var area=Rectangle.Inflate(app,6,6);
        if(app.Width<160 || app.Height<80 || !Screen.PrimaryScreen.WorkingArea.Contains(area))return false;
        var csv=new System.Collections.Generic.List<string>();
        csv.Add("phase,x_screen,y_screen,r,g,b,split_screen_x,x_app,y_app");
        try {
            for(int phase=0;phase<2;phase++){
                int edge=app.Left+(phase==0?app.Width*3/8:app.Width*5/8);
                instance.Invoke((Action)(() => { instance.split=edge; instance.Refresh(); }));
                DwmFlush(); Thread.Sleep(350);
                if(!HasExactForeground(handle,pid)||AppBounds(handle)!=app)return false;
                using(var frame=new Bitmap(area.Width,area.Height)){
                    using(var g=Graphics.FromImage(frame)){g.CopyFromScreen(area.Location,Point.Empty,area.Size);}
                    // Verify that a sharp synthetic reference is really visible above the app.
                    if(frame.GetPixel(2,0).R>30 || frame.GetPixel(frame.Width-3,0).R<225)return false;
                    frame.Save(prefix+"-"+phase+".png",ImageFormat.Png);
                    foreach(int y in new[]{-6,0,1,3,7,12,18,24,30,36,48,60}){
                        for(int x=-6;x<app.Width+6;x++){
                            var c=frame.GetPixel(x+6,y+6);
                            csv.Add(phase+","+(app.Left+x)+","+(app.Top+y)+","+c.R+","+c.G+","+c.B+","+edge+","+x+","+y);
                        }
                    }
                }
            }
            System.IO.File.WriteAllLines(prefix+".csv",csv.ToArray());
            return true;
        } finally { instance.Invoke((Action)(() => { instance.split=int.MinValue; instance.Refresh(); })); }
    }
    private static volatile bool available;
    [StructLayout(LayoutKind.Sequential)] private struct RECT { public int left, top, right, bottom; }
    [StructLayout(LayoutKind.Sequential)] private struct POINT { public int x, y; }
    [DllImport("user32.dll")] private static extern IntPtr WindowFromPoint(POINT point);
    [DllImport("user32.dll")] private static extern bool SetCursorPos(int x,int y);
    [DllImport("user32.dll")] private static extern bool GetCursorPos(out POINT point);
    [DllImport("user32.dll",CharSet=CharSet.Unicode)] private static extern int GetClassName(IntPtr window,System.Text.StringBuilder name,int capacity);
    [DllImport("user32.dll")] private static extern void mouse_event(uint flags,uint dx,uint dy,uint data,UIntPtr extraInfo);
    [DllImport("user32.dll")] private static extern void keybd_event(byte vk,byte scan,uint flags,UIntPtr extraInfo);
    [DllImport("user32.dll")] private static extern bool GetWindowRect(IntPtr window, out RECT r);
    [DllImport("user32.dll")] private static extern bool SetForegroundWindow(IntPtr window);
    [DllImport("user32.dll")] private static extern bool SetWindowPos(IntPtr h, IntPtr after, int x, int y, int cx, int cy, uint flags);
    [DllImport("user32.dll")] private static extern IntPtr GetForegroundWindow();
    [DllImport("user32.dll")] private static extern uint GetDpiForWindow(IntPtr handle);
    [DllImport("user32.dll",EntryPoint="GetClipboardSequenceNumber")] public static extern uint ClipboardSequence();
    [DllImport("user32.dll",EntryPoint="SystemParametersInfoW")] private static extern bool GetMotion(uint action,uint param,out int value,uint flags);
    [DllImport("user32.dll",EntryPoint="SystemParametersInfoW")] private static extern bool SetMotion(uint action,uint param,IntPtr value,uint flags);
    public static int ClientMotion() {
        int isOn; return GetMotion(0x1042,0,out isOn,0)?(isOn!=0?1:0):-1;
    }
    public static bool SetClientMotion(bool isOn) {
        // Broadcast in this disposable desktop only, without SPIF_UPDATEINIFILE.
        return SetMotion(0x1043,0,isOn?new IntPtr(1):IntPtr.Zero,2)&&ClientMotion()==(isOn?1:0);
    }
    [DllImport("user32.dll")] private static extern IntPtr GetAncestor(IntPtr window,uint flags);
    [DllImport("user32.dll")] private static extern uint GetWindowThreadProcessId(IntPtr window,out uint processId);
    [DllImport("user32.dll", EntryPoint="GetWindowLongPtrW")] private static extern IntPtr GetWindowLongPtr(IntPtr handle,int index);
    private sealed class DrawerFrame {
        public Bitmap Image;
        public long Milliseconds;
        public Rectangle Bounds;
    }
    [DllImport("user32.dll")] private static extern IntPtr GetTopWindow(IntPtr window);
    [DllImport("user32.dll")] private static extern IntPtr GetWindow(IntPtr window,uint command);
    private static bool NoOtherVisibleWindow(Rectangle area,IntPtr app,IntPtr backdrop) {
        // Conservative z-order exclusion also rejects foreign windows too
        // small to be detected by the regular synthetic hit-test grid.
        var win=GetTopWindow(IntPtr.Zero);
        for(int hops=0;win!=IntPtr.Zero && hops<512;hops++) {
            if(win==backdrop)return true;
            if(win!=app && IsWindowVisible(win) && AppBounds(win).IntersectsWith(area))return false;
            win=GetWindow(win,2); // GW_HWNDNEXT, lower in z order
        }
        return false;
    }
    private static void TryDrawerFrame(System.Collections.Generic.List<DrawerFrame> frames,IntPtr handle,int pid,IntPtr backdrop,Rectangle bounds,long time) {
        Bitmap image=null;
        try {
            var area=Rectangle.Inflate(bounds,6,6);
            if(backdrop==IntPtr.Zero || area.Width<100 || area.Height<60 || area.Width>1200 || area.Height>1000 ||
                !Screen.PrimaryScreen.WorkingArea.Contains(area) || !HasExactForeground(handle,pid) ||
                AppBounds(handle)!=bounds || !NoOtherVisibleWindow(area,handle,backdrop) || !OwnedCrop(area,handle,backdrop)) return;
            image=new Bitmap(area.Width,area.Height);
            using(var dc=Graphics.FromImage(image))dc.CopyFromScreen(area.Location,Point.Empty,area.Size);
            if(!HasExactForeground(handle,pid) || AppBounds(handle)!=bounds || !NoOtherVisibleWindow(area,handle,backdrop) || !OwnedCrop(area,handle,backdrop)) return;
            int w=image.Width,h=image.Height;
            if(!Known(image.GetPixel(0,0))||!Known(image.GetPixel(w-1,0))||!Known(image.GetPixel(0,h-1))||
                !Known(image.GetPixel(w-1,h-1))||Known(image.GetPixel(w/2,h/2))) return;
            frames.Add(new DrawerFrame{Image=image,Milliseconds=time,Bounds=bounds});
            image=null;
        } catch(Exception) {
            // Drawing is optional, unlike actual native size and UIA checks.
        } finally {if(image!=null)image.Dispose();}
    }
    public static int EnterAndSampleSize(IntPtr handle,int expectedProcess,string csvFile,string framePrefix) {
        return EnterAndSampleSize(handle,expectedProcess,csvFile,framePrefix,-1,-1);
    }
    public static int EnterAndSampleSize(IntPtr handle,int expectedProcess,string csvFile,string framePrefix,int clickX,int clickY) {
        if(!HasExactForeground(handle,expectedProcess))return 0;
        var bounds=AppBounds(handle);
        if(bounds.IsEmpty)return 0;
        var work=Screen.FromHandle(handle).WorkingArea;
        var sizes=new System.Collections.Generic.HashSet<int>();
        var rows=new System.Collections.Generic.List<string>();
        rows.Add("milliseconds,x,y,width,height");
        var frames=new System.Collections.Generic.List<DrawerFrame>();
        IntPtr backdrop=IntPtr.Zero;
        if(framePrefix!=null && framePrefix.Length!=0 && instance!=null && Ready.WaitOne(0) &&
            System.Environment.GetEnvironmentVariable("GITHUB_ACTIONS")=="true" &&
            System.Environment.GetEnvironmentVariable("RUNNER_ENVIRONMENT")=="github-hosted") {
            try {backdrop=(IntPtr)instance.Invoke((Func<IntPtr>)(()=>instance.Handle));} catch(Exception){}
        }
        if(backdrop!=IntPtr.Zero) {
            if(ParkOwnedPointer(handle,expectedProcess,backdrop,true))Thread.Sleep(90);
            TryDrawerFrame(frames,handle,expectedProcess,backdrop,bounds,-1);
        }
        bool precise=timeBeginPeriod(1)==0;
        try {
            if(!HasExactForeground(handle,expectedProcess))return 0;
            long nextFrame=20;
            var watch=System.Diagnostics.Stopwatch.StartNew();
            if(clickX>=0 && clickY>=0) {
                if(!ClickExact(handle,expectedProcess,clickX,clickY))return 0;
                if(backdrop!=IntPtr.Zero)ParkOwnedPointer(handle,expectedProcess,backdrop,true);
            } else {
                keybd_event(0x0d,0,0,UIntPtr.Zero);keybd_event(0x0d,0,2,UIntPtr.Zero);
            }
            do {
                if(!HasExactForeground(handle,expectedProcess))return 0;
                var r=AppBounds(handle);
                if(r.IsEmpty||!work.Contains(r))return 0;
                sizes.Add(r.Width);
                long elapsed=watch.ElapsedMilliseconds;
                rows.Add(elapsed+","+r.X+","+r.Y+","+r.Width+","+r.Height);
                if(backdrop!=IntPtr.Zero && elapsed>=nextFrame && elapsed<=350 && frames.Count<9) {
                    nextFrame=elapsed+40;
                    TryDrawerFrame(frames,handle,expectedProcess,backdrop,r,elapsed);
                }
                Thread.Sleep(8);
            } while(watch.ElapsedMilliseconds<460);
            System.IO.File.WriteAllLines(csvFile,rows.ToArray());
            if(backdrop!=IntPtr.Zero) {
                TryDrawerFrame(frames,handle,expectedProcess,backdrop,AppBounds(handle),watch.ElapsedMilliseconds);
                for(int k=0;k<frames.Count;k++) {
                    var f=frames[k]; var r=f.Bounds;
                    var time=f.Milliseconds<0?"before":f.Milliseconds.ToString("D3")+"ms";
                    var file=framePrefix+"-"+k.ToString("D2")+"-"+time+"-"+r.X+"_"+r.Y+"-"+r.Width+"x"+r.Height+".png";
                    try { f.Image.Save(file,ImageFormat.Png); }
                    catch(Exception) { try {System.IO.File.Delete(file);}catch(Exception){} }
                }
            }
            return sizes.Count;
        } finally {
            if(precise)timeEndPeriod(1);
            foreach(var frame in frames)frame.Image.Dispose();
        }
    }
    public static bool AlwaysOnTop(IntPtr handle) { return (GetWindowLongPtr(handle,-20).ToInt64()&8L)!=0; }
    public static uint WindowDpi(IntPtr handle) { return GetDpiForWindow(handle); }
    [DllImport("user32.dll")] public static extern bool IsWindowVisible(IntPtr handle);
    public static Rectangle AppBounds(IntPtr handle) {
        RECT r;
        return GetWindowRect(handle,out r)?Rectangle.FromLTRB(r.left,r.top,r.right,r.bottom):Rectangle.Empty;
    }
    public static bool HasExactForeground(IntPtr handle,int expectedProcess) {
        if(handle==IntPtr.Zero)return false;
        IntPtr foreground=GetForegroundWindow();
        if(foreground==IntPtr.Zero || GetAncestor(foreground,2)!=handle)return false;
        uint owner;
        GetWindowThreadProcessId(handle,out owner);
        return owner==(uint)expectedProcess;
    }
    public static bool ClickExact(IntPtr handle,int expectedProcess,int x,int y) {
        var p=new POINT { x=x, y=y };
        if(!HasExactForeground(handle,expectedProcess) || !AppBounds(handle).Contains(x,y) || !SetCursorPos(x,y))return false;
        var child=WindowFromPoint(p);
        if(child==IntPtr.Zero || GetAncestor(child,2)!=handle || !HasExactForeground(handle,expectedProcess))return false;
        mouse_event(0x0002,0,0,0,UIntPtr.Zero);
        mouse_event(0x0004,0,0,0,UIntPtr.Zero);
        return true;
    }
    public static bool MoveExact(IntPtr handle,int expectedProcess,int x,int y) {
        var p=new POINT { x=x, y=y };
        if(!HasExactForeground(handle,expectedProcess) || !AppBounds(handle).Contains(x,y))return false;
        var child=WindowFromPoint(p);
        if(child==IntPtr.Zero || GetAncestor(child,2)!=handle || !SetCursorPos(x,y))return false;
        return HasExactForeground(handle,expectedProcess) && TopWindowAt(x,y)==handle;
    }
    public static bool RightClickExact(IntPtr handle,int expectedProcess,int x,int y) {
        if(!MoveExact(handle,expectedProcess,x,y))return false;
        mouse_event(0x0008,0,0,0,UIntPtr.Zero);
        mouse_event(0x0010,0,0,0,UIntPtr.Zero);
        return true;
    }
    public static bool WheelExact(IntPtr handle,int expectedProcess,int x,int y) {
        if(!HasExactForeground(handle,expectedProcess) || !AppBounds(handle).Contains(x,y) || !SetCursorPos(x,y))return false;
        var child=WindowFromPoint(new POINT { x=x, y=y });
        if(child==IntPtr.Zero || GetAncestor(child,2)!=handle || !HasExactForeground(handle,expectedProcess))return false;
        mouse_event(0x0800,0,0,unchecked((uint)(-360)),UIntPtr.Zero);
        return true;
    }
    public static bool RecordExact(IntPtr handle,int expectedProcess,int x,int y,string prefix,bool escape) {
        return RecordExact(handle,expectedProcess,x,y,prefix,escape,46);
    }
    public static bool RecordExact(IntPtr handle,int expectedProcess,int x,int y,string prefix,bool escape,int sampleCount) {
        if(sampleCount<16||sampleCount>46||!HasExactForeground(handle,expectedProcess))return false;
        var area=AppBounds(handle);
        if(area.Width<100 || area.Height<80 || !Screen.PrimaryScreen.WorkingArea.Contains(area))return false;
        var frames=new System.Collections.Generic.List<Bitmap>();
        var times=new System.Collections.Generic.List<long>();
        var clock=new System.Diagnostics.Stopwatch();
        // Windows may otherwise round every short wait up to a 15.6 ms tick,
        // which together with GDI can skip most of the closing animation.
        // Balance the timer request even if the isolated capture is interrupted.
        bool preciseTimer=timeBeginPeriod(1)==0;
        try {
            for(int i=0;i<sampleCount;i++){
                if(!HasExactForeground(handle,expectedProcess)||AppBounds(handle)!=area)return false;
                if(i==1){
                    clock.Start();
                    if(escape){keybd_event(0x1b,0,0,UIntPtr.Zero);keybd_event(0x1b,0,2,UIntPtr.Zero);}
                    else if(!ClickExact(handle,expectedProcess,x,y)) return false;
                }
                var b=new Bitmap(area.Width,area.Height);
                frames.Add(b);times.Add(i==0?-1:clock.ElapsedMilliseconds);
                using(var g=Graphics.FromImage(b)){g.CopyFromScreen(area.Location,Point.Empty,area.Size);}
                int rest=(int)(i*11-clock.ElapsedMilliseconds);
                if(i>0 && rest>0)Thread.Sleep(rest);
            }
            for(int i=0;i<frames.Count;i++)frames[i].Save(prefix+"-"+i.ToString("D2")+".png",ImageFormat.Png);
            System.IO.File.WriteAllLines(prefix+".csv",times.ConvertAll(v=>v.ToString()).ToArray());
            return true;
        } finally {
            if(preciseTimer)timeEndPeriod(1);
            foreach(var b in frames)b.Dispose();
        }
    }
    public sealed class TransferMetric {
        public int SignalPixels, DistinctSteps;
        public long PeakGap;
    }
    public static TransferMetric TransitionMix(string prefix,int count,int x,int y,int w,int h) {
        string[] ts=System.IO.File.ReadAllLines(prefix+".csv");
        if(ts.Length!=count||count<3||x<0||y<0||w<2||h<2)return null;
        using(var start=new Bitmap(prefix+"-00.png"))
        using(var end=new Bitmap(prefix+"-"+(count-1).ToString("D2")+".png")){
            if(start.Size!=end.Size||x+w>start.Width||y+h>start.Height)return null;
            var points=new System.Collections.Generic.List<Point>();
            var from=new System.Collections.Generic.List<Color>();
            var to=new System.Collections.Generic.List<Color>();
            for(int j=y;j<y+h;j++)for(int i=x;i<x+w;i++){
                Color a=start.GetPixel(i,j),b=end.GetPixel(i,j);
                if(Math.Max(Math.Max(Math.Abs(b.R-a.R),Math.Abs(b.G-a.G)),Math.Abs(b.B-a.B))<36)continue;
                points.Add(new Point(i,j));from.Add(a);to.Add(b);
            }
            var result=new TransferMetric { SignalPixels=points.Count };
            if(points.Count<8)return result;
            var levels=new System.Collections.Generic.HashSet<int>();
            long prior=-1;
            for(int k=1;k<count-1;k++){
                long time;if(!long.TryParse(ts[k],out time))return null;
                if(prior>=0&&time<220)result.PeakGap=Math.Max(result.PeakGap,time-prior);
                prior=time;
                if(time>260)continue;
                using(var mid=new Bitmap(prefix+"-"+k.ToString("D2")+".png")){
                    if(mid.Size!=start.Size)return null;
                    double projection=0,power=0;
                    for(int i=0;i<points.Count;i++){
                        Color a=from[i],b=to[i],v=mid.GetPixel(points[i].X,points[i].Y);
                        int dr=b.R-a.R,dg=b.G-a.G,db=b.B-a.B;
                        projection+=dr*(v.R-a.R)+dg*(v.G-a.G)+db*(v.B-a.B);
                        power+=dr*dr+dg*dg+db*db;
                    }
                    double level=projection/power;
                    if(level>.10&&level<.90)levels.Add((int)Math.Floor(level*10));
                }
            }
            result.DistinctSteps=levels.Count;
            return result;
        }
    }
    public static bool FocusExact(IntPtr handle,int expectedProcess) {
        uint owner;
        if(handle==IntPtr.Zero || GetWindowThreadProcessId(handle,out owner)==0 || owner!=(uint)expectedProcess)return false;
        SetWindowPos(handle,IntPtr.Zero,0,0,0,0,0x13);
        SetForegroundWindow(handle);
        for(int i=0;i<10;i++){
            if(HasExactForeground(handle,expectedProcess))return true;
            Thread.Sleep(90);
        }
        return false;
    }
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
        if(split!=int.MinValue){
            e.Graphics.Clear(Color.FromArgb(16,16,16));
            int x=split-Left;
            using(var light=new SolidBrush(Color.FromArgb(240,240,240))) e.Graphics.FillRectangle(light,x,0,ClientSize.Width-x,ClientSize.Height);
            return;
        }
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
    private static string captureFailure = "not-attempted";
    public static string CaptureFailure() { return captureFailure; }
    private static IntPtr TopWindowAt(int x,int y) {
        var hit=WindowFromPoint(new POINT{x=x,y=y});
        return hit==IntPtr.Zero?IntPtr.Zero:GetAncestor(hit,2);
    }
    private static bool ParkOwnedPointer(IntPtr app,int expectedProcess,IntPtr backdrop,bool allowResize) {
        if(backdrop==IntPtr.Zero || !HasExactForeground(app,expectedProcess))return false;
        var window=AppBounds(app);
        if(window.IsEmpty)return false;
        var work=Screen.PrimaryScreen.WorkingArea;
        var near=Rectangle.Inflate(window,12,12);
        double scale=Math.Max(1.0,GetDpiForWindow(app)/96.0);
        int expansion=(int)Math.Ceiling(220*scale);
        // In motion mode stay outside even the possible horizontal growth
        // of the 232 -> 430 DIP window, independent of its animated height.
        foreach(int offset in new[]{18,34,68}) {
            int[] columns={work.Left+offset,work.Right-1-offset};
            if(Math.Abs(columns[0]-(window.Left+window.Width/2))<Math.Abs(columns[1]-(window.Left+window.Width/2)))
                Array.Reverse(columns);
            foreach(int x in columns) foreach(int y in new[]{work.Top+offset,work.Bottom-1-offset,work.Top+work.Height/2}) {
                if(!work.Contains(x,y) || near.Contains(x,y) ||
                   (allowResize && x>=window.Left-expansion && x<=window.Right+expansion) ||
                   TopWindowAt(x,y)!=backdrop || !HasExactForeground(app,expectedProcess)) continue;
                POINT actual;
                if(SetCursorPos(x,y)&&GetCursorPos(out actual)&&actual.x==x&&actual.y==y&&TopWindowAt(x,y)==backdrop)
                    return true;
            }
        }
        return false;
    }
    private static string OwnerCategory(IntPtr owner,IntPtr app,IntPtr backdrop) {
        if(owner==IntPtr.Zero)return "none";
        if(owner==app)return "app";
        if(owner==backdrop)return "fixture";
        // Never log arbitrary window classes, titles, owner IDs, or paths.
        var name=new System.Text.StringBuilder(96);
        if(GetClassName(owner,name,name.Capacity)==0)return "other";
        var kind=name.ToString();
        if(kind.Equals("tooltips_class32",StringComparison.OrdinalIgnoreCase))return "tooltip";
        if(kind.StartsWith("Chrome_WidgetWin_",StringComparison.Ordinal))return "chrome-like";
        if(kind=="#32768")return "menu";
        if(kind=="Shell_TrayWnd"||kind=="Shell_SecondaryTrayWnd")return "taskbar";
        return "other";
    }
    private static string CropOwnershipFailure(Rectangle area,IntPtr app,IntPtr backdrop) {
        // The exterior samples must be the actual synthetic window, not
        // an obscuring window that happens to use a similar pixel color.
        foreach(int x in new[]{area.Left,area.Right-1}) foreach(int y in new[]{area.Top,area.Bottom-1}) {
            var corner=TopWindowAt(x,y);
            if(corner!=backdrop)return "corner-"+OwnerCategory(corner,app,backdrop);
        }
        var center=TopWindowAt(area.Left+area.Width/2,area.Top+area.Height/2);
        if(center!=app)return "center-"+OwnerCategory(center,app,backdrop);
        for(int y=area.Top;y<area.Bottom;y+=16) for(int x=area.Left;x<area.Right;x+=16) {
            var owner=TopWindowAt(x,y);
            if(owner!=app && owner!=backdrop)return "grid-"+OwnerCategory(owner,app,backdrop);
        }
        return null;
    }
    private static bool OwnedCrop(Rectangle area,IntPtr app,IntPtr backdrop) {
        return CropOwnershipFailure(area,app,backdrop)==null;
    }
    public sealed class Ink {
        public double CenterX, CenterY;
        public int Pixels, Width, Groups;
    }
    private static int Luma(Color c) { return (54*c.R+183*c.G+19*c.B)/256; }
    public static Ink ReadInk(string png, Rectangle app,double l,double t,double r,double b,double scale,bool accent) {
        // The screenshots use an exact six physical pixel margin. Do not
        // silently inspect unrelated pixels or a frame from another window size.
        using(var image=new Bitmap(png)) {
            if(image.Width!=app.Width+12||image.Height!=app.Height+12||scale<=0)return null;
            int x0=(int)Math.Ceiling(l-app.Left+6+Math.Min(accent?12:5,(r-l)/scale*.23)*scale);
            int x1=(int)Math.Floor(r-app.Left+6-Math.Min(accent?12:5,(r-l)/scale*.23)*scale);
            int y0=(int)Math.Ceiling(t-app.Top+6+Math.Min(accent?10:5,(b-t)/scale*.23)*scale);
            int y1=(int)Math.Floor(b-app.Top+6-Math.Min(accent?10:5,(b-t)/scale*.23)*scale);
            if(x0<6||y0<6||x1>image.Width-6||y1>image.Height-6||x1<=x0||y1<=y0)return null;
            var levels=new int[256];
            for(int y=y0;y<y1;y++) for(int x=x0;x<x1;x++) levels[Luma(image.GetPixel(x,y))]++;
            int sky=0,n=0,half=(x1-x0)*(y1-y0)/2;
            for(;sky<255;sky++){n+=levels[sky];if(n>half)break;}
            int loX=x1,hiX=x0,loY=y1,hiY=y0,pixels=0;
            bool[] columns=new bool[x1-x0];
            for(int y=y0;y<y1;y++) for(int x=x0;x<x1;x++) {
                var c=image.GetPixel(x,y);
                bool include=accent?(c.B-c.G>=29&&c.B-c.R>=17&&Math.Abs(Luma(c)-sky)>=22):Math.Abs(Luma(c)-sky)>=35;
                if(!include)continue;
                pixels++;columns[x-x0]=true;
                loX=Math.Min(loX,x);hiX=Math.Max(hiX,x);loY=Math.Min(loY,y);hiY=Math.Max(hiY,y);
            }
            if(pixels==0)return new Ink();
            int groups=0;bool prev=false;
            foreach(bool column in columns){if(column&&!prev)groups++;prev=column;}
            return new Ink { CenterX=(loX+hiX+1)/2.0+app.Left-6, CenterY=(loY+hiY+1)/2.0+app.Top-6,
                Pixels=pixels,Width=hiX-loX+1,Groups=groups };
        }
    }
    public static bool WriteWindow(IntPtr handle,int expectedProcess,string file) {
        return WriteWindow(handle,expectedProcess,file,true);
    }
    public static bool WriteWindow(IntPtr handle,int expectedProcess,string file,bool parkPointer) {
        captureFailure="synthetic-backdrop-unavailable";
        if(instance==null || !Ready.WaitOne(0) || instance.IsDisposed) return false;
        IntPtr backdrop;
        try { backdrop=(IntPtr)instance.Invoke((Func<IntPtr>)(()=>instance.Handle)); }
        catch(InvalidOperationException) { return false; }
        captureFailure="expected-pid-not-foreground";
        if(!FocusExact(handle,expectedProcess)) return false;
        bool parked=parkPointer&&ParkOwnedPointer(handle,expectedProcess,backdrop,false);
        // Tray restore can trigger an asynchronous 232->430 DIP animation.
        // Do not cache its old origin/extent before the compositor settles.
        Thread.Sleep(230);
        Rectangle previous=Rectangle.Empty;
        int unchanged=0;
        for(int attempt=0;attempt<22;attempt++) {
            if(attempt!=0) Thread.Sleep(65);
            if(!HasExactForeground(handle,expectedProcess)) {
                captureFailure="expected-pid-not-foreground"; return false;
            }
            if(!IsWindowVisible(handle)) { captureFailure="app-not-visible"; continue; }
            var bounds=AppBounds(handle);
            unchanged=bounds==previous?unchanged+1:0;
            previous=bounds;
            if(unchanged<2) { captureFailure="app-bounds-not-settled"; continue; }
            var area=Rectangle.Inflate(bounds,6,6);
            if(bounds.IsEmpty || area.Width<100 || area.Height<60 || !Screen.PrimaryScreen.WorkingArea.Contains(area)) {
                captureFailure="crop-outside-synthetic-work-area"; continue;
            }
            DwmFlush();
            if(AppBounds(handle)!=bounds) { unchanged=0;captureFailure="app-bounds-changed-before-capture";continue; }
            var ownership=CropOwnershipFailure(area,handle,backdrop);
            if(ownership!=null) {
                captureFailure="crop-not-owned:"+ownership+(parked?":pointer-parked":":pointer-unmoved");continue;
            }
            using(var bitmap=new Bitmap(area.Width,area.Height))
            using(var g=Graphics.FromImage(bitmap)){
                try{g.CopyFromScreen(area.Location,Point.Empty,area.Size);}
                catch(System.ComponentModel.Win32Exception){captureFailure="screen-copy-failed";continue;}
                if(!HasExactForeground(handle,expectedProcess) || AppBounds(handle)!=bounds || !OwnedCrop(area,handle,backdrop)) {
                    unchanged=0;captureFailure="crop-changed-during-capture";continue;
                }
                // Retain the original exact color-palette assertions.
                int w=bitmap.Width,h=bitmap.Height;
                if(!Known(bitmap.GetPixel(0,0))||!Known(bitmap.GetPixel(w-1,0))
                    ||!Known(bitmap.GetPixel(0,h-1))||!Known(bitmap.GetPixel(w-1,h-1))
                    ||Known(bitmap.GetPixel(w/2,h/2))) {
                    captureFailure="corner-palette-or-app-center-did-not-match";continue;
                }
                bitmap.Save(file,ImageFormat.Png);
                captureFailure="none";
                return true;
            }
        }
        return false;
    }
}
'@
}

try {
    foreach($p in @($portable,$local,$view)) { $null = New-Item -ItemType Directory -Force -Path $p }
    Expand-Archive -LiteralPath $zip -DestinationPath $portable -Force
    if ($Desktop) {
        $hasBackdrop = [MdlQaBackdrop]::Start()
        $originalMotion = [MdlQaBackdrop]::ClientMotion()
        if ($originalMotion -eq 0) {
            $restoreClientMotion = $false
            if (![MdlQaBackdrop]::SetClientMotion($true)) {
                Write-Warning 'Runner could not temporarily enable client-area animations; any stationary frames are not motion evidence.'
            }
        }
        Write-Host "Synthetic desktop animation setting: original=$originalMotion; sampled=$([MdlQaBackdrop]::ClientMotion())."
    }
    $exe = Join-Path $portable 'MinioDropLink.exe'
    # Use Chromium's OS-selected port; never take an address from a target description.
    $launch = [Diagnostics.ProcessStartInfo]::new($exe)
    $launch.UseShellExecute = $false
    $launch.WorkingDirectory = $portable
    if ($HistoryFixture) {
        # Keep the same disposable, Windows-tested WebView ancestry as the
        # ordinary first-run test. Only copy the nine encrypted history files
        # written by the separate fixture process, never any settings or secret.
        $from = Join-Path $temporaryRoot 'mdl-history-appdata-v1\MinioDropLink\history-v1'
        $sealed = @(Get-ChildItem -LiteralPath $from -File -ErrorAction Stop | Where-Object {
            $_.Name -match '^[0-9a-f]{32}\.dat$' -and !($_.Attributes -band [IO.FileAttributes]::ReparsePoint)
        })
        if ($sealed.Count -ne 9) { throw 'Expected exactly nine disposable encrypted history records.' }
        $to = New-Item -ItemType Directory -Path (Join-Path $local 'MinioDropLink\history-v1') -Force
        foreach ($item in $sealed) { Copy-Item -LiteralPath $item.FullName -Destination $to.FullName }
    }
    $launch.EnvironmentVariables.Remove('MINIODROPLINK_GLASS_PROBE')
    $launch.EnvironmentVariables['LOCALAPPDATA'] = $local
    $launch.EnvironmentVariables['WEBVIEW2_USER_DATA_FOLDER'] = $view
    if ($HistoryOnly -or $ConnectionOnly) {
        $launch.EnvironmentVariables.Remove('WEBVIEW2_ADDITIONAL_BROWSER_ARGUMENTS')
    } else {
        $launch.EnvironmentVariables['WEBVIEW2_ADDITIONAL_BROWSER_ARGUMENTS'] = '--remote-debugging-port=0 --remote-debugging-address=127.0.0.1'
    }
    foreach ($key in @('WEBVIEW2_PIPE_FOR_SCRIPT_DEBUGGER','WEBVIEW2_WAIT_FOR_SCRIPT_DEBUGGER','MINIODROPLINK_UPGRADE_QA')) {
        $launch.EnvironmentVariables.Remove($key)
    }
    if ($GlassProbe -and $GlassMode -eq 'preview') {
        $launch.Arguments = '--test-window-glass'
    } elseif ($GlassProbe) {
        $launch.EnvironmentVariables['MINIODROPLINK_UPGRADE_QA'] = '1'
        $launch.EnvironmentVariables['MINIODROPLINK_GLASS_PROBE'] = $GlassMode
    }
    if (!$HistoryOnly -and !$ConnectionOnly) {
        Add-Type -AssemblyName System.Net.Http
        $handler = [Net.Http.HttpClientHandler]::new()
        $handler.UseProxy = $false
        $handler.AllowAutoRedirect = $false
        $http = [Net.Http.HttpClient]::new($handler,$true)
        $http.Timeout = [TimeSpan]::FromMilliseconds(1000)
        $http.MaxResponseContentBufferSize = 1048576
    }
    $process = [Diagnostics.Process]::Start($launch)
    if ($ConnectionOnly) { Verify-NativeConnectionModal; return }
    if ($HistoryOnly) {
        if (!$hasBackdrop) { throw 'History-only native capture requires the disposable synthetic backdrop.' }
        Add-Type -AssemblyName UIAutomationClient,UIAutomationTypes
        $script:nativeQaWindow = Wait-NativeUI {
            $process.Refresh()
            $h=$process.MainWindowHandle
            if ($h -ne [IntPtr]::Zero -and [MdlQaBackdrop]::IsWindowVisible($h)) { $h }
        } 'native top-level HWND from the exact launched package' 90
        if (![MdlQaBackdrop]::FocusExact($script:nativeQaWindow,$process.Id)) {
            throw 'History-only native capture could not foreground the exact app HWND.'
        }
        try { Verify-HistoryNativePointer } catch {
            $failure=$_
            try { Capture-VerifiedDesktop '09-history-diagnostic-native' } catch {}
            throw $failure
        }
        return
    }
    $page = $null
    $selectedAddress = $null
    $clock = [Diagnostics.Stopwatch]::StartNew()
    $hadWindow = $false
    while ($clock.Elapsed.TotalSeconds -lt 40) {
        if ($process.HasExited) { throw "The portable app exited before its WebView2 entry point ($($process.ExitCode))." }
        $process.Refresh()
        $hadWindow = $hadWindow -or ($process.MainWindowHandle -ne [IntPtr]::Zero)
        $port = Read-ActiveDevToolsPort
        if ($port) {
            $releaseCheck.port = $port
            $listeners = @(Get-NetTCPConnection -State Listen -LocalPort $port -ErrorAction SilentlyContinue)
            $releaseCheck.ipv4 = @($listeners | Where-Object LocalAddress -eq '127.0.0.1').Count
            $releaseCheck.ipv6 = @($listeners | Where-Object LocalAddress -eq '::1').Count
            $releaseCheck.otherAddress = @($listeners | Where-Object LocalAddress -NotIn @('127.0.0.1','::1')).Count
            if ($releaseCheck.otherAddress) { throw 'Refusing to attach: the QA debug listener is not loopback-only.' }
            if ($listeners.Count) {
                $unknown = @($listeners | Where-Object { !(Is-QAListenerOwner $_.OwningProcess $process.Id) })
                $releaseCheck.ownerVerified = !$unknown.Count
                if (!$releaseCheck.ownerVerified) { throw 'Refusing to attach: could not verify the QA listener belongs to the disposable app.' }
                foreach ($address in @('127.0.0.1','::1')) {
                    if (!@($listeners | Where-Object LocalAddress -eq $address).Count) { continue }
                    $authority = if ($address -eq '::1') { "[$address]:$port" } else { "$($address):$port" }
                    $origin = "http://$authority"
                    if (!$releaseCheck.versionHttp) { $null = Get-DevToolsResponse $origin 'json/version' 'versionHttp' }
                    $entries = Get-DevToolsResponse $origin 'json/list' 'listHttp'
                    $releaseCheck.targets = @($entries | Where-Object { $null -ne $_ }).Count
                    foreach ($entry in $entries) {
                        if (Is-QAPage $entry) { $page = $entry; $selectedAddress = $authority; break }
                    }
                    if ($page) { break }
                }
            }
        }
        if ($page) { break }
        Start-Sleep -Milliseconds 250
    }
    $releaseCheck.hwnd = $hadWindow
    $releaseCheck.appTarget = ($null -ne $page)
    $who = [Security.Principal.WindowsPrincipal]::new([Security.Principal.WindowsIdentity]::GetCurrent())
    $releaseCheck['elevated'] = $who.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
    $releaseCheck['webview2'] = Runtime-Version
    Write-Output ('WebView2 loopback discovery: ' + ($releaseCheck | ConvertTo-Json -Compress))
    if (!$page -or $Desktop) {
        # Keep the native suite and motion captures authoritative even if a future runner permits CDP.
        Capture-VerifiedDesktop '00-native-window-before-uia'
        Add-Type -AssemblyName System.Security
        Verify-NativeQA
        if ($GlassProbe) { return }
        $aboutFailure = $null
        try { Verify-NativeAbout } catch {
            $aboutFailure = $_
            Capture-VerifiedDesktop '07-about-diagnostic'
            $closeLabel = Native-Label @(0x5173,0x95ed,0x5173,0x4e8e)
            $closeAbout = Find-NativeUI $closeLabel ([Windows.Automation.ControlType]::Button)
            if ($closeAbout) { Click-ExactNativeControl $closeAbout 'About close control' }
        }
        $pinFailure = $null
        try { Verify-NativePin } catch {
            $pinFailure = $_
            Capture-VerifiedDesktop '08-pin-diagnostic-native'
        }
        $historyFailure = $null
        try { Verify-NativeHistory } catch {
            $historyFailure = $_
            # Another acceptance check may fail next. Keep this first failure
            # in the log rather than letting it be masked by the later throw.
            Write-Warning "Native history failed: $($historyFailure.Exception.Message)"
            Capture-VerifiedDesktop '09-history-diagnostic-native'
        }
        # Same-tree Explorer regressions were covered by their separate packaged
        # Windows job. The transient candidate focuses on the changed views.
        if (!$FocusedPolish) { Verify-PackagedExplorerHandoff }
        if ($historyFailure) { throw $historyFailure }
        if ($pinFailure) { throw $pinFailure }
        if ($aboutFailure) { throw $aboutFailure }
        if ($Desktop) { Verify-NativeTemplateManager }
        return
    }
    $endpoint = $null
    if (![Uri]::TryCreate((Property $page 'webSocketDebuggerUrl'),[UriKind]::Absolute,[ref]$endpoint) -or
        $endpoint.Scheme -ne 'ws' -or $endpoint.DnsSafeHost -notin @('localhost','127.0.0.1','::1','[::1]') -or
        $endpoint.Port -ne $releaseCheck.port -or $endpoint.UserInfo -or $endpoint.Query -or $endpoint.Fragment -or
        $endpoint.AbsolutePath -notmatch '^/devtools/page/[A-Za-z0-9_-]{1,128}$') { throw 'Unexpected debug websocket endpoint.' }
    # Force the already verified numeric loopback endpoint even if DevTools advertises localhost.
    $dest = [Uri]("ws://$selectedAddress" + $endpoint.AbsolutePath)
    $socket = [Net.WebSockets.ClientWebSocket]::new()
    $socket.Options.Proxy = [Net.GlobalProxySelection]::GetEmptyWebProxy()
    $cts = [Threading.CancellationTokenSource]::new(8000)
    try { $null = $socket.ConnectAsync($dest,$cts.Token).GetAwaiter().GetResult() } finally { $cts.Dispose() }

    Await-UI "!!document.querySelector('.empty .primary') && !document.querySelector('.drop')" 'clean first-run state'
    Capture-Web '01-first-run-webview'
    Capture-VerifiedDesktop '01-first-run-windows'


    $null = Evaluate "document.querySelector('.empty .primary').click(); true"
    Await-UI "!!document.querySelector('.settings input[name=upload][placeholder]') && document.querySelector('.settings h1')?.textContent===String.fromCodePoint(0x65b0,0x589e,0x6a21,0x677f)" 'first-run action opens the template editor directly'
    if (!(Evaluate "(()=>{const f=document.querySelector('.settings form');return !!f&&!f.querySelector('[name=expiry], [name=expiresIn]')&&!f.textContent.includes(String.fromCodePoint(0x8fc7,0x671f,0x7b56,0x7565));})()")) {
        throw 'The settings renderer exposed an expiry control.'
    }
    'PASS: actual WebView2 renders a setup example without filling the upload endpoint.'
    $null = Cdp 'Emulation.setDeviceMetricsOverride' @{width=418;height=430;deviceScaleFactor=1.5;mobile=$false}
    try {
        Await-UI "(()=>{const s=document.querySelector('.settings-scroll'),b=s?.querySelector('.primary');return !!b&&s.scrollHeight>s.clientHeight+20&&b.getBoundingClientRect().bottom>s.getBoundingClientRect().bottom;})()" 'short template viewport genuinely needs scrolling'
        $null = Evaluate "document.querySelector('.settings .primary').scrollIntoView({block:'end'}); true"
        Await-UI "(()=>{const s=document.querySelector('.settings-scroll').getBoundingClientRect(),b=document.querySelector('.settings .primary').getBoundingClientRect();return b.bottom<=s.bottom+1&&b.top>=s.top;})()" 'short viewport still scrolls to Save'
        Capture-Web '05-short-viewport-simulated-150-webview'
    } finally { $null = Cdp 'Emulation.clearDeviceMetricsOverride' }
    $null = Evaluate "document.querySelector('.settings-fixed-heading button').click(); true"
    Await-UI "!!document.querySelector('.template-manager')" 'template editor back to manager'
    $null = Evaluate "document.querySelector('.settings-fixed-heading button').click(); true"
    Await-UI "document.querySelectorAll('.template-settings-nav button').length===2 && !!document.querySelector('.settings-actions button')" 'settings landing shows category buttons and About'
    $null = Evaluate "Array.from(document.querySelectorAll('.template-settings-nav button')).find(b=>b.textContent.includes(String.fromCodePoint(0x901a,0x7528))).click(); true"
    Await-UI "document.querySelector('.settings h1')?.textContent===String.fromCodePoint(0x901a,0x7528) && document.querySelectorAll('.settings .choice').length===3 && !document.querySelector('.settings form')" 'General groups only close, appearance and startup'
    Select-Theme 'light'
    Capture-Web '02-settings-light-webview'
    Capture-VerifiedDesktop '02-settings-light-windows'

    $appearance = "document.querySelector('.settings button[aria-label='+JSON.stringify(String.fromCodePoint(0x5916,0x89c2))+']')"
    $null = Evaluate "$appearance.focus(); true"
    Tap-Key 'ArrowDown' 'ArrowDown' 40
    Await-UI "(()=>{const p=document.querySelector('[role=listbox][data-state=open][data-positioned=true]');return !!p&&document.activeElement===p&&p.querySelectorAll('[role=option]').length===3;})()" 'keyboard focus on the open appearance listbox'
    if (!(Evaluate "(()=>{let a=$appearance.getBoundingClientRect(),p=document.querySelector('[role=listbox]').getBoundingClientRect();return Math.abs(a.left-p.left)<=2&&Math.abs(a.width-p.width)<=2&&p.top>=0&&p.bottom<=innerHeight+1;})()")) { throw 'The theme popup did not align to its field or stay in the viewport.' }
    Capture-Web '03-theme-picker-light-webview'
    Tap-Key 'Escape' 'Escape' 27
    Await-UI "!document.querySelector('[role=listbox]') && !!document.querySelector('.settings') && document.activeElement===$appearance" 'Escape returns focus to the picker without closing General'
    Select-Theme 'dark'
    Capture-Web '04-settings-dark-webview'
    Capture-VerifiedDesktop '04-settings-dark-windows'

    $null = Evaluate "document.querySelector('.settings-fixed-heading button').click(); true"
    Await-UI "document.querySelectorAll('.template-settings-nav button').length===2 && !!document.querySelector('.settings-actions button')" 'General returns to the category landing'
    "PASS: actual portable Tauri/WebView2 first-run editor, category navigation, light/dark General, keyboard/focus and popup alignment, simulated 1.5 device scale and short editor viewport."
    'LIMIT: the browser-only branch does not prove desktop template ordering, visible Explorer selection or native mixed-monitor DPI. Desktop screenshots, when included, are CI compositor captures over a synthetic background.'
} finally {
    if ($socket) { $socket.Dispose() }
    if ($http) { $http.Dispose() }
    if ($process) {
        if (!$process.HasExited) {
            Stop-Process -Id $process.Id -Force -ErrorAction SilentlyContinue
            $null = $process.WaitForExit(8000)
        }
        $process.Dispose()
    }
    if ($Desktop) {
        if ($null -ne $restoreClientMotion -and ![MdlQaBackdrop]::SetClientMotion($restoreClientMotion)) {
            Write-Warning 'Could not restore the disposable runner session motion preference.'
        }
        [MdlQaBackdrop]::StopBackdrop()
    }
    if (Test-Path -LiteralPath $run) {
        # A terminated WebView2 child can retain its own isolated profile briefly.
        Remove-Item -LiteralPath $run -Recurse -Force -ErrorAction SilentlyContinue
    }
}
 -or $env:MDL_CONN_DOWNLOAD -notmatch '^http://127\.0\.0\.1:[0-9]+ without opening a browser or contacting GitHub.
$repoRoot = Split-Path -Parent $PSScriptRoot
. (Join-Path $PSScriptRoot 'test-tauri-outline.ps1')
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
$restoreClientMotion = $null
$script:sequence = 0
$script:qaBrandOffsetDip = $null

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
    # Appearance is now a General setting, not part of the template form.
    $null = Evaluate "document.querySelector('.settings button[aria-label='+JSON.stringify(String.fromCodePoint(0x5916,0x89c2))+']').focus(); true"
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
    if ([MdlQaBackdrop]::WriteWindow($process.MainWindowHandle,$process.Id,$path)) {
        Write-Output "Captured desktop compositor output over the synthetic backdrop: $name."
    } else { Write-Output "LIMIT: compositor/foreground verification unavailable for $name (reason: $([MdlQaBackdrop]::CaptureFailure())); only WebView2 pixels are included." }
}

$http = $null
$releaseCheck = [ordered]@{ hwnd=$false; portFile=$false; port=0; ipv4=0; ipv6=0; otherAddress=0; ownerVerified=$false; versionHttp=0; listHttp=0; targets=0; appTarget=$false; lastError='none' }
$other = @([Diagnostics.Process]::GetProcessesByName('MinioDropLink'))
foreach ($p in $other) { $p.Dispose() }
if ($other.Count) { throw 'Another MinioDropLink instance is running; the QA script will not inspect it.' }

function Read-ActiveDevToolsPort {
    # Microsoft/vscode-js-debug uses this path for a disposable WebView2 profile.
    foreach ($file in @((Join-Path $view 'EBWebView\DevToolsActivePort'),(Join-Path $view 'DevToolsActivePort'))) {
        $meta = Get-Item -LiteralPath $file -ErrorAction SilentlyContinue
        if (!$meta -or $meta.PSIsContainer -or $meta.Length -gt 256 -or
            ($meta.Attributes -band [IO.FileAttributes]::ReparsePoint)) { continue }
        $releaseCheck.portFile = $true
        $n = 0
        $line = Get-Content -LiteralPath $file -TotalCount 1 -ErrorAction SilentlyContinue
        if ($line -match '^[0-9]{1,5}$' -and [int]::TryParse($line,[ref]$n) -and $n -ge 1024 -and $n -le 65535) {
            return $n
        }
    }
    return 0
}
function Is-QAListenerOwner([int]$owner,[int]$appId) {
    # Query only the candidate listener process and its parent chain in this disposable runner.
    # Not a single command line, user identity or profile path is written into the diagnostic.
    if ($owner -eq $appId) { return $true }
    $row = Get-CimInstance -ClassName Win32_Process -Filter "ProcessId = $owner" -Property @('ProcessId','ParentProcessId','Name','CommandLine') -ErrorAction SilentlyContinue
    if (!$row -or $row.Name -ine 'msedgewebview2.exe') { return $false }
    if ($row.CommandLine -and $row.CommandLine.IndexOf($view,[StringComparison]::OrdinalIgnoreCase) -ge 0) { return $true }
    $parent = [int]$row.ParentProcessId
    for ($j=0;$j -lt 6 -and $parent -gt 0;$j++) {
        if ($parent -eq $appId) { return $true }
        $ancestor = Get-CimInstance -ClassName Win32_Process -Filter "ProcessId = $parent" -Property @('ParentProcessId') -ErrorAction SilentlyContinue
        if (!$ancestor) { break }
        $parent = [int]$ancestor.ParentProcessId
    }
    return $false
}
function Get-DevToolsResponse([string]$origin,[string]$resource,[string]$statusKey) {
    $response = $null
    try {
        $response = $http.GetAsync("$origin/$resource").GetAwaiter().GetResult()
        $releaseCheck[$statusKey] = [int]$response.StatusCode
        if (!$response.IsSuccessStatusCode) { return $null }
        if ($response.Content.Headers.ContentLength -gt 1048576) { throw 'Debug discovery response larger than QA limit.' }
        $raw = $response.Content.ReadAsStringAsync().GetAwaiter().GetResult()
        if ($raw.Length -gt 1048576) { throw 'Debug discovery response larger than QA limit.' }
        return ConvertFrom-Json -InputObject $raw
    } catch {
        # Only a type, never HTTP bodies, page URLs, websocket IDs or exception text.
        $releaseCheck.lastError = $_.Exception.GetBaseException().GetType().Name
        return $null
    } finally { if ($response) { $response.Dispose() } }
}
function Is-QAPage($item) {
    $kind = Property $item 'type'
    if ($kind -notin @('page','webview')) { return $false }
    $u = $null
    if (![Uri]::TryCreate((Property $item 'url'),[UriKind]::Absolute,[ref]$u)) { return $false }
    return ($u.IsDefaultPort -and !$u.UserInfo -and !$u.Query -and !$u.Fragment -and $u.AbsolutePath -in @('/','/index.html') -and
        (($u.Scheme -in @('http','https') -and $u.Host -eq 'tauri.localhost') -or
         ($u.Scheme -eq 'tauri' -and $u.Host -eq 'localhost')))
}
function Runtime-Version {
    $edge = 'Microsoft\EdgeUpdate\Clients\{F3017226-FE2A-4295-8BDF-00C3A9A7E4C5}'
    foreach ($reg in @("HKCU:\SOFTWARE\$edge","HKLM:\SOFTWARE\WOW6432Node\$edge","HKLM:\SOFTWARE\$edge")) {
        $o = Get-ItemProperty -LiteralPath $reg -Name pv -ErrorAction SilentlyContinue
        $v = Property $o 'pv'
        if ($v -match '^[0-9]+(\.[0-9]+){3}$') { return $v }
    }
    return 'unknown'
}
function Native-Label([int[]]$points) { return (-join ([char[]]$points)) }
function Wait-NativeUI([scriptblock]$probe,[string]$description,[int]$Attempts=35) {
    $last = 'none'
    for ($attempt=0;$attempt -lt $Attempts;$attempt++) {
        if ($process.HasExited) { throw "The portable app exited while awaiting $description." }
        try { $observed = & $probe; if ($observed) { return $observed } }
        catch { $last = $_.Exception.GetBaseException().GetType().Name }
        Start-Sleep -Milliseconds 150
    }
    throw "Native UIA did not reach $description (last interop error: $last)."
}
function Find-NativeUI([string]$label,$type,[switch]$Focusable,$within=$null) {
    $root = $within
    if (!$root) { $root = [Windows.Automation.AutomationElement]::FromHandle($script:nativeQaWindow) }
    if (!$root) { return $null }
    $conditions = @([Windows.Automation.PropertyCondition]::new([Windows.Automation.AutomationElement]::NameProperty,$label))
    if ($type) { $conditions += [Windows.Automation.PropertyCondition]::new([Windows.Automation.AutomationElement]::ControlTypeProperty,$type) }
    if ($Focusable) {
        $conditions += [Windows.Automation.PropertyCondition]::new([Windows.Automation.AutomationElement]::IsKeyboardFocusableProperty,$true)
    }
    $condition = if ($conditions.Count -eq 1) { $conditions[0] } else {
        [Windows.Automation.AndCondition]::new([Windows.Automation.Condition[]]$conditions)
    }
    return $root.FindFirst([Windows.Automation.TreeScope]::Descendants,$condition)
}
function Is-NativeFocus($element) {
    $current = [Windows.Automation.AutomationElement]::FocusedElement
    return ($null -ne $element -and $null -ne $current -and [Windows.Automation.Automation]::Compare($element,$current))
}
function Optional-ScrollNative($element) {
    $pattern = $null
    if ($element.TryGetCurrentPattern([Windows.Automation.ScrollItemPattern]::Pattern,[ref]$pattern)) { $pattern.ScrollIntoView() }
}
function Send-NativeKey([string]$key,[switch]$QuietValue) {
    if ($process.HasExited -or ![MdlQaBackdrop]::HasExactForeground($script:nativeQaWindow,$process.Id)) {
        if ($QuietValue) { throw 'Refusing to send protected QA text outside the exact launched test HWND.' }
        throw "Refusing to send key $key because the exact launched test HWND is not foreground."
    }
    try {
        [Windows.Forms.SendKeys]::SendWait($key)
    } catch {
        if ($QuietValue) { throw 'Could not enter protected QA text in the owned test window.' }
        throw
    }
}
function Click-ExactNativeControl($control,[string]$description) {
    if (!(Is-NativeVisibleRect $control) -or ![MdlQaBackdrop]::FocusExact($script:nativeQaWindow,$process.Id)) {
        throw "The exact $description is not safe to click."
    }
    $bounds = $control.Current.BoundingRectangle
    if (![MdlQaBackdrop]::ClickExact($script:nativeQaWindow,$process.Id,[int]($bounds.Left+$bounds.Width/2),[int]($bounds.Top+$bounds.Height/2))) {
        throw "No click was sent outside the owned window for $description."
    }
}
function Native-Frame([string]$name) {
    if ($process.HasExited -or ![MdlQaBackdrop]::HasExactForeground($script:nativeQaWindow,$process.Id)) {
        throw 'Cannot capture a native QA frame without the exact test HWND in foreground.'
    }
    if (![MdlQaBackdrop]::WriteWindow($script:nativeQaWindow,$process.Id,(Join-Path $out "$name.png"))) {
        throw "Native capture $name did not verify the synthetic compositor backdrop (reason: $([MdlQaBackdrop]::CaptureFailure()))."
    }
    Write-Output "Captured verified Windows compositor frame: $name."
}
function Header-Lightness([string]$name) {
    $image = [Drawing.Bitmap]::new((Join-Path $out "$name.png"))
    try {
        $samples = @()
        for ($x=[int]($image.Width*0.48);$x -lt [int]($image.Width*0.65);$x+=3) {
            for ($y=19;$y -lt 35;$y+=3) {
                $c = $image.GetPixel($x,$y)
                $samples += (0.2126*$c.R + 0.7152*$c.G + 0.0722*$c.B)
            }
        }
        $median = ($samples | Sort-Object)[[int][Math]::Floor($samples.Count/2)]
        return [int][Math]::Round($median)
    } finally { $image.Dispose() }
}
function Is-NativeVisibleRect($element) {
    if (!$element -or $element.Current.IsOffscreen) { return $false }
    $r = $element.Current.BoundingRectangle
    $w = [MdlQaBackdrop]::AppBounds($script:nativeQaWindow)
    return (!$r.IsEmpty -and $r.Width -gt 2 -and $r.Height -gt 2 -and
        $r.Left -ge ($w.Left-2) -and $r.Right -le ($w.Right+2) -and $r.Top -ge ($w.Top-2) -and $r.Bottom -le ($w.Bottom+2))
}
function Current-ThemePicker { return Find-NativeUI $labelTheme ([Windows.Automation.ControlType]::List) }
function Current-ThemeTrigger { return Find-NativeUI $labelTheme ([Windows.Automation.ControlType]::Button) -Focusable }
function Current-UpdateButton { return Find-NativeUI $labelUpdate ([Windows.Automation.ControlType]::Button) }
function Current-AboutButton { return Find-NativeUI $labelAbout ([Windows.Automation.ControlType]::Button) }
function Open-NativeThemePicker([switch]$Record,[string]$Prefix="motion-open") {
    # After choosing General the heading takes focus. Open from the exact
    # visible button with native pointer input; exercise navigation inside the
    # real listbox separately via Home, arrows, Enter and Escape.
    try {
        if (!$Record) {
            $trigger = Wait-NativeUI {
                $control = Current-ThemeTrigger
                if (Is-NativeVisibleRect $control) { $control }
            } 'visible appearance button'
            Click-ExactNativeControl $trigger 'appearance button'
        } else {
            if ($process.HasExited -or ![MdlQaBackdrop]::FocusExact($script:nativeQaWindow,$process.Id)) {
                throw 'Could not foreground the owned test window for appearance motion.'
            }
            $trigger = Wait-NativeUI {
                $control = Current-ThemeTrigger
                if (Is-NativeVisibleRect $control) { $control }
            } 'visible appearance button for recording'
            $r = $trigger.Current.BoundingRectangle
            $x = [int][Math]::Floor($r.Left + $r.Width / 2)
            $y = [int][Math]::Floor($r.Top + $r.Height / 2)
            if (![MdlQaBackdrop]::RecordExact($script:nativeQaWindow,$process.Id,$x,$y,(Join-Path $out $Prefix),$false)) {
                throw 'Could not record appearance motion in the owned test window.'
            }
        }
        $menu = Wait-NativeUI { Current-ThemePicker } 'appearance listbox after verified pointer activation'
        $null = Wait-NativeUI {
            $observed = Current-ThemePicker
            if ($observed) {
                (Is-NativeFocus $observed) -or
                (Is-NativeFocus (Find-NativeUI $labelSystem $null -within $observed)) -or
                (Is-NativeFocus (Find-NativeUI $labelLight $null -within $observed)) -or
                (Is-NativeFocus (Find-NativeUI $labelDark $null -within $observed))
            }
        } 'native focus on the listbox or its active descendant'
        return (Current-ThemePicker)
    } catch {
        $failure = $_
        try { Capture-VerifiedDesktop "06-$Prefix-appearance-diagnostic" } catch {}
        throw $failure
    }
}
function Native-WidthMatches([int]$expectedDip) {
    $area = [MdlQaBackdrop]::AppBounds($script:nativeQaWindow)
    $dpi = [MdlQaBackdrop]::WindowDpi($script:nativeQaWindow)
    if ($area.IsEmpty -or $dpi -le 0) { return $false }
    $scale = $dpi / 96.0
    $work = [Windows.Forms.Screen]::FromHandle($script:nativeQaWindow).WorkingArea
    $targetPx = [Math]::Min([Math]::Round($expectedDip*$scale),$work.Width - 2*[Math]::Round(7*$scale))
    return ([Math]::Abs($area.Width-$targetPx) -le 2 -and $work.Contains($area))
}
function Native-SettingsBoundsMatch {
    if (!(Native-WidthMatches 430)) { return $false }
    $p=$script:nativeQaWindow
    $scale=[MdlQaBackdrop]::WindowDpi($p)/96.0
    if($scale -le 0){return $false}
    $work=[Windows.Forms.Screen]::FromHandle($p).WorkingArea
    $limit=[Math]::Max(1,$work.Height-2*[Math]::Round(7*$scale))
    $target=[Math]::Min([Math]::Ceiling(496*$scale),$limit)
    return ([Math]::Abs([MdlQaBackdrop]::AppBounds($p).Height-$target) -le 2)
}
function Wait-NativeFixedSettings([string]$Page) {
    $null=Wait-NativeUI { Native-SettingsBoundsMatch } "$Page matches the fixed 430 by 496 DIP Settings host (clamped to the work area)" 60
}
function Assert-NativeBrandEdge([string]$Frame) {
    # Brand is a decorative SVG, not an accessible element. Read the actual
    # lavender mark from the already verified app-owned compositor frame.
    $p=$script:nativeQaWindow
    $app=[MdlQaBackdrop]::AppBounds($p)
    $scale=[MdlQaBackdrop]::WindowDpi($p)/96.0
    if($app.IsEmpty -or $scale -le 0){throw "No native app bounds when measuring brand in $Frame."}
    $ink=[MdlQaBackdrop]::ReadInk((Join-Path $out "$Frame.png"),$app,
        $app.Left+2*$scale,$app.Top+3*$scale,$app.Left+54*$scale,$app.Top+56*$scale,$scale,$true)
    if(!$ink -or $ink.Pixels -lt 40 -or $ink.Width/$scale -lt 15 -or $ink.Width/$scale -gt 27){
        throw "Could not find the expected painted top-left brand in $Frame."
    }
    $left=($ink.CenterX-($ink.Width/2)-$app.Left)/$scale
    if($null -eq $script:qaBrandOffsetDip){$script:qaBrandOffsetDip=$left}
    if($left -lt 13 -or $left -gt 18 -or [Math]::Abs($left-$script:qaBrandOffsetDip) -gt 2){
        throw ('The painted top-left brand moved in {0}: edge={1:F2} DIP; original={2:F2} DIP.' -f $Frame,$left,$script:qaBrandOffsetDip)
    }
    Write-Host ('PASS: actual top-left brand in {0} starts {1:F2} DIP from the same native window edge (baseline {2:F2} DIP).' -f
        $Frame,$left,$script:qaBrandOffsetDip)
}
function Native-ClosedPicker {
    $closePreference = Native-Label @(0x5173,0x95ed,0x754c,0x9762,0x65f6)
    return (!(Current-ThemePicker) -and (Is-NativeFocus (Current-ThemeTrigger)) -and
        (Find-NativeUI $closePreference $null -Focusable) -and !(Current-AboutButton))
}
function Check-NativePickerGeometry($picker,[string]$themeName) {
    $trigger = Current-ThemeTrigger
    if (!(Is-NativeVisibleRect $trigger) -or !(Is-NativeVisibleRect $picker)) {
        throw "$themeName appearance trigger or listbox is outside the viewport."
    }
    $r = $trigger.Current.BoundingRectangle
    $p = $picker.Current.BoundingRectangle
    if ([Math]::Abs($r.Left-$p.Left) -gt 4 -or [Math]::Abs($r.Width-$p.Width) -gt 4) {
        throw "$themeName appearance menu did not match the trigger's horizontal bounds."
    }
    foreach ($label in @($labelSystem,$labelLight,$labelDark)) {
        if (!(Is-NativeVisibleRect (Find-NativeUI $label $null -within $picker))) {
            throw "One $themeName appearance option is outside the viewport."
        }
    }
    Write-Output "Verified aligned, fully in-viewport $themeName native listbox with three visible options."
}
function Verify-NativeQA {
    if (!$hasBackdrop) { throw 'Native UIA fallback requires the disposable QA compositor backdrop.' }
    $process.Refresh()
    $script:nativeQaWindow = $process.MainWindowHandle
    if (!$script:nativeQaWindow) { throw 'The real app has no top-level window for native QA.' }
    Add-Type -AssemblyName UIAutomationClient,UIAutomationTypes
    if (![MdlQaBackdrop]::FocusExact($script:nativeQaWindow,$process.Id)) {
        throw 'The exact test window could not be foregrounded; no keyboard input was sent.'
    }
    # Exact accessibility names, independent of Windows PowerShell 5.1 source codepage.
    $labelAdd = Native-Label @(0x6dfb,0x52a0,0x4e0a,0x4f20,0x6a21,0x677f)
    $labelDrop = Native-Label @(0x62d6,0x5165,0x6587,0x4ef6,0x6216,0x70b9,0x51fb,0x9009,0x62e9)
    $labelUpload = Native-Label @(0x4e0a,0x4f20,0x5730,0x5740)
    $labelUpdate = Native-Label @(0x67e5,0x770b,0x66f4,0x65b0)
    $labelAbout = Native-Label @(0x5173,0x4e8e)
    $labelProject = Native-Label @(0x9879,0x76ee,0x4e3b,0x9875)
    $labelTheme = Native-Label @(0x5916,0x89c2)
    $labelSystem = Native-Label @(0x8ddf,0x968f,0x7cfb,0x7edf)
    $labelLight = Native-Label @(0x6d45,0x8272)
    $labelDark = Native-Label @(0x6697,0x8272)
    $labelSave = Native-Label @(0x4fdd,0x5b58,0x6a21,0x677f)
    $add = Wait-NativeUI { Find-NativeUI $labelAdd ([Windows.Automation.ControlType]::Button) } 'first-run Add upload template button' 125
    if (!(Is-NativeVisibleRect $add) -or (Find-NativeUI $labelDrop ([Windows.Automation.ControlType]::Button))) {
        throw 'First run did not show the expected action or exposed a picker without a template.'
    }
    if ($GlassProbe) {
        if (![MdlQaBackdrop]::CaptureSplit($script:nativeQaWindow,$process.Id,(Join-Path $out "glass-$GlassMode-split"))) {
            throw "Glass $GlassMode diagnostic did not establish foreground, invariant bounds and bare reference."
        }
        Write-Output "Glass $GlassMode diagnostic: sampled actual Windows compositor against a moved synthetic split."
        return
    }
    $null = Wait-NativeUI { Native-WidthMatches 232 } 'first-run window settles at 232 DIP and fits its work area' 60
    Native-Frame '01-first-run-native'
    Assert-NativeBrandEdge '01-first-run-native'
    $homeProof = Test-TauriNativeOutline -Hwnd $script:nativeQaWindow -ProcessId $process.Id -OutputDirectory $out -Name 'first-run'
    if ([Math]::Abs($homeProof.Width / ($homeProof.Dpi/96.0) - 232) -gt 9) {
        throw 'Home did not use its expected compact native width.'
    }
    # Actual pointer on the fresh control in the exact process after outline
    # instrumentation moved the window. Do not rely on prior focus/send-key state.
    $add = Wait-NativeUI { Find-NativeUI $labelAdd ([Windows.Automation.ControlType]::Button) } 'fresh Add button after native compositor proof'
    if (!(Is-NativeVisibleRect $add) -or ![MdlQaBackdrop]::FocusExact($script:nativeQaWindow,$process.Id)) {
        throw 'The exact first-run template button was not safe to click.'
    }
    $bounds = $add.Current.BoundingRectangle
    if (![MdlQaBackdrop]::ClickExact($script:nativeQaWindow,$process.Id,[int]($bounds.Left+$bounds.Width/2),[int]($bounds.Top+$bounds.Height/2))) {
        throw 'No pointer click was sent outside the owned first-run window.'
    }
    try {
        $null = Wait-NativeUI { Find-NativeUI $labelUpload ([Windows.Automation.ControlType]::Edit) } 'first-run template editor' 60
    } catch {
        Capture-VerifiedDesktop '01-template-transition-diagnostic'
        throw
    }
    $labelBack = Native-Label @(0x8fd4,0x56de)
    $labelBackSettings = Native-Label @(0x8fd4,0x56de,0x8bbe,0x7f6e)
    $labelTemplates = Native-Label @(0x6a21,0x677f,0x7ba1,0x7406)
    $labelNew = Native-Label @(0x65b0,0x589e,0x6a21,0x677f)
    $labelGeneral = Native-Label @(0x901a,0x7528)
    $closePreference = Native-Label @(0x5173,0x95ed,0x754c,0x9762,0x65f6)
    $startupLabel = Native-Label @(0x767b,0x5f55,0x65f6,0x542f,0x52a8)
    if (!(Find-NativeUI $labelNew $null) -or
        (Current-ThemeTrigger) -or (Current-AboutButton)) {
        throw 'First-run add must directly open only the new template editor.'
    }
    Wait-NativeFixedSettings 'First-run template editor'
    $settingsProof = Test-TauriNativeOutline -Hwnd $script:nativeQaWindow -ProcessId $process.Id -OutputDirectory $out -Name 'settings'
    if ($settingsProof.Width -le $homeProof.Width + 100 -or [Math]::Abs($settingsProof.Width / ($settingsProof.Dpi/96.0) - 430) -gt 9) {
        throw 'Settings did not expand the native HWND to the expected working width.'
    }
    $shownPrefix=Native-Label @(0x663e,0x793a)
    $plainSuffix=Native-Label @(0x660e,0x6587)
    $editKind=[Windows.Automation.ControlType]::Edit
    $keyA=Wait-NativeUI { Find-NativeUI 'Access Key' $editKind -Focusable } 'masked Access Key input'
    $keyS=Wait-NativeUI { Find-NativeUI 'Secret Key' $editKind -Focusable } 'masked Secret Key input'
    if (!$keyA.Current.IsPassword -or !$keyS.Current.IsPassword) { throw 'Template keys were not both masked by default.' }
    $toggleLabel="$shownPrefix Access Key $plainSuffix"
    $keyToggle=Wait-NativeUI { Find-NativeUI $toggleLabel ([Windows.Automation.ControlType]::Button) -Focusable } 'Access Key reveal button'
    Click-ExactNativeControl $keyToggle 'reveal only Access Key in the empty synthetic editor'
    $null=Wait-NativeUI {
        $left=Find-NativeUI 'Access Key' $editKind -Focusable
        $right=Find-NativeUI 'Secret Key' $editKind -Focusable
        $left -and $right -and !$left.Current.IsPassword -and $right.Current.IsPassword
    } 'only Access Key is unmasked after clicking its reveal icon'
    Click-ExactNativeControl (Find-NativeUI $toggleLabel ([Windows.Automation.ControlType]::Button) -Focusable) 'return Access Key to masked state'
    $null=Wait-NativeUI {
        $left=Find-NativeUI 'Access Key' $editKind -Focusable
        $left -and $left.Current.IsPassword
    } 'Access Key is masked again'
    Write-Output 'PASS: actual packaged editor masks both keys and toggles one independently without entering or logging any credential.'
    $save = Wait-NativeUI { Find-NativeUI $labelSave ([Windows.Automation.ControlType]::Button) } 'Save template button'
    Optional-ScrollNative $save
    $save.SetFocus()
    $null = Wait-NativeUI {
        (Is-NativeFocus (Find-NativeUI $labelSave ([Windows.Automation.ControlType]::Button))) -and
        (Is-NativeVisibleRect (Find-NativeUI $labelSave ([Windows.Automation.ControlType]::Button)))
    } 'keyboard reaches visible Save without invoking it'
    $saveBounds = (Find-NativeUI $labelSave ([Windows.Automation.ControlType]::Button)).Current.BoundingRectangle
    $prefixLabel = Native-Label @(0x5bf9,0x8c61,0x524d,0x7f00)
    $prefixField = Wait-NativeUI { Find-NativeUI $prefixLabel ([Windows.Automation.ControlType]::Edit) } 'final template field for Save alignment'
    $fieldBounds = $prefixField.Current.BoundingRectangle
    $dpiScale = $settingsProof.Dpi / 96.0
    $templateWindow = [MdlQaBackdrop]::AppBounds($script:nativeQaWindow)
    $saveGap = ($templateWindow.Bottom - $saveBounds.Bottom) / $dpiScale
    if ($saveGap -lt 3 -or $saveGap -gt 74) {
        throw "The native form clipped Save or kept excessive blank space under it ($saveGap DIP)."
    }
    if (!(Is-NativeVisibleRect $prefixField) -or
        [Math]::Abs($saveBounds.Width / $dpiScale - 104) -gt 2 -or
        [Math]::Abs($saveBounds.Height / $dpiScale - 40) -gt 2 -or
        [Math]::Abs(($saveBounds.Right - $fieldBounds.Right) / $dpiScale) -gt 2 -or
        ($saveBounds.Top - $fieldBounds.Bottom) / $dpiScale -lt 12) {
        throw "Save target sizing, right alignment, or gap did not match: save=$saveBounds; final field=$fieldBounds; scale=$dpiScale."
    }
    Write-Output 'PASS: real Save target is 104x40 CSS pixels, aligned to the form field edge, with vertical separation and keyboard focus.'
    foreach ($hiddenExpiry in @(
        (Native-Label @(0x8fc7,0x671f,0x7b56,0x7565)),
        (Native-Label @(0x94fe,0x63a5,0x6709,0x6548,0x65f6,0x957f)),
        (Native-Label @(0x94fe,0x63a5,0x6709,0x6548,0x671f))
    )) {
        if (Find-NativeUI $hiddenExpiry $null) { throw 'Template settings exposed an expiry control.' }
    }
    Write-Output 'PASS: template settings do not expose the hidden expiry policy control.'
    Native-Frame '06-save-reachable-native'
    Assert-NativeBrandEdge '06-save-reachable-native'

    # Do not save before legacy history and no-default Explorer tests.
    $back = Wait-NativeUI { Find-NativeUI $labelBack ([Windows.Automation.ControlType]::Button) } 'template editor back'
    Click-ExactNativeControl $back 'template editor back'
    $return = Wait-NativeUI { Find-NativeUI $labelBackSettings ([Windows.Automation.ControlType]::Button) } 'template manager navigational parent'
    $null = Wait-NativeUI { Find-NativeUI $labelNew ([Windows.Automation.ControlType]::Button) } 'new template action inside manager'
    Wait-NativeFixedSettings 'Template manager'
    Native-Frame '06-template-manager-empty-native'
    Assert-NativeBrandEdge '06-template-manager-empty-native'
    Click-ExactNativeControl $return 'manager back to settings'
    $null = Wait-NativeUI { (Find-NativeUI $labelTemplates ([Windows.Automation.ControlType]::Button)) -and (Current-AboutButton) } 'settings category landing'
    Wait-NativeFixedSettings 'Settings landing'
    Native-Frame '06-settings-categories-native'
    Assert-NativeBrandEdge '06-settings-categories-native'
    $general = Wait-NativeUI { Find-NativeUI $labelGeneral ([Windows.Automation.ControlType]::Button) } 'General settings category'
    Click-ExactNativeControl $general 'General settings category'
    $null = Wait-NativeUI {
        (Find-NativeUI $closePreference $null -Focusable) -and (Current-ThemeTrigger) -and
        (Find-NativeUI $startupLabel ([Windows.Automation.ControlType]::Button))
    } 'General groups Close behavior, Appearance and startup'
    if ((Find-NativeUI $labelUpload ([Windows.Automation.ControlType]::Edit)) -or (Current-AboutButton)) {
        throw 'General unexpectedly exposes template fields or the About entry.'
    }

    Wait-NativeFixedSettings 'General'
    $picker = Open-NativeThemePicker
    Send-NativeKey '{HOME}'
    Send-NativeKey '{DOWN}'
    Send-NativeKey '{ENTER}'
    $null = Wait-NativeUI { Native-ClosedPicker } 'Enter applies light and returns focus'
    Native-Frame '02-settings-light-native'
    Assert-NativeBrandEdge '02-settings-light-native'
    $picker = Open-NativeThemePicker -Record
    Check-NativePickerGeometry $picker 'light'
    Native-Frame '03-theme-picker-light-native'
    if (![MdlQaBackdrop]::RecordExact($script:nativeQaWindow,$process.Id,0,0,(Join-Path $out 'motion-close'),$true)) {
        throw 'Could not capture the actual appearance close action on the foreground window.'
    }
    $null = Wait-NativeUI { Native-ClosedPicker } 'Escape dismisses only the listbox, keeps settings and restores focus'

    $picker = Open-NativeThemePicker
    Send-NativeKey '{END}'
    Send-NativeKey '{ENTER}'
    $null = Wait-NativeUI { Native-ClosedPicker } 'Enter applies dark and returns focus'
    Native-Frame '04-settings-dark-native'
    Assert-NativeBrandEdge '04-settings-dark-native'
    $picker = Open-NativeThemePicker -Record -Prefix 'motion-dark-open'
    Check-NativePickerGeometry $picker 'dark'
    Native-Frame '05-theme-picker-dark-native'
    if (![MdlQaBackdrop]::RecordExact($script:nativeQaWindow,$process.Id,0,0,(Join-Path $out 'motion-dark-close'),$true)) {
        throw 'Could not record the dark drawer closing in the actual app.'
    }
    $null = Wait-NativeUI { Native-ClosedPicker } 'Escape in dark theme keeps settings and restores focus'

    $light = Header-Lightness '02-settings-light-native'
    $dark = Header-Lightness '04-settings-dark-native'
    if ($light -lt 150 -or $dark -gt 112 -or ($light-$dark) -lt 80) {
        throw "Actual header pixels did not switch light/dark palettes (light=$light; dark=$dark)."
    }
    $back = Wait-NativeUI { Find-NativeUI $labelBack ([Windows.Automation.ControlType]::Button) } 'General back'
    Click-ExactNativeControl $back 'back from General to settings landing'
    $null = Wait-NativeUI {
        (Current-AboutButton) -and (Find-NativeUI $labelGeneral ([Windows.Automation.ControlType]::Button)) -and
        (Find-NativeUI $labelTemplates ([Windows.Automation.ControlType]::Button))
    } 'landing again shows all three settings categories'
    Write-Output "PASS: actual Windows WebView2 via UIA + native keyboard and pointer; first run, settings, light/dark (header luma $light/$dark), aligned visible options, Escape and restored focus, reachable Save and verified desktop frames."
    Write-Output 'LIMIT: runner exposed no isolated CDP endpoint; DOM-only simulated 150% short viewport test was not run. Native screenshots are synthetic Windows CI compositor evidence, not physical mixed-monitor scaling, actual wallpaper/acrylic appearance, or real login.'
}

function Verify-NativeAbout {
    $labelAbout = Native-Label @(0x5173,0x4e8e)
    $labelUpdate = Native-Label @(0x67e5,0x770b,0x66f4,0x65b0)
    $labelProject = Native-Label @(0x9879,0x76ee,0x4e3b,0x9875)
    $labelContact = Native-Label @(0x8054,0x7cfb,0x4f5c,0x8005)
    $about = Wait-NativeUI { Current-AboutButton } 'settings-only About entry'
    Optional-ScrollNative $about
    Click-ExactNativeControl $about 'About button'
    $null = Wait-NativeUI { (Current-UpdateButton) -and (Find-NativeUI $labelProject ([Windows.Automation.ControlType]::Button)) } 'About project and updates actions without navigating'
    $vi = $process.MainModule.FileVersionInfo
    $versionText = '{0}.{1}.{2}' -f $vi.FileMajorPart,$vi.FileMinorPart,$vi.FileBuildPart
    $versionName = (Native-Label @(0x7248,0x672c)) + ' ' + $versionText
    $contact = [regex]::Match($nativeSource,'const\s+CONTACT_EMAIL\s*:\s*&str\s*=\s*"([^"]+)"').Groups[1].Value
    if ($contact -notmatch '^[\w.+-]+@[\w.-]+\.[A-Za-z]{2,}$' -or
        $nativeSource -notmatch 'fn\s+open_contact_email\s*\(\s*\)[\s\S]*?open\s*\(\s*&format!\("mailto:\{CONTACT_EMAIL\}"\)\)') {
        throw 'About does not use the approved fixed mail composer route.'
    }
    $contactAction = Wait-NativeUI { Find-NativeUI $labelContact ([Windows.Automation.ControlType]::Button) -Focusable } 'About offers a contact action without spelling the address'
    $copyContactLabel = Native-Label @(0x590d,0x5236,0x90ae,0x7bb1)
    if ((Find-NativeUI $contact $null) -or (Find-NativeUI $copyContactLabel $null) -or !(Is-NativeVisibleRect $contactAction)) {
        throw 'About revealed the address or clipped the direct contact action.'
    }
    $contactAction.SetFocus()
    $null = Wait-NativeUI { Is-NativeFocus (Find-NativeUI $labelContact ([Windows.Automation.ControlType]::Button)) } 'contact link supports keyboard focus'

    $null = Wait-NativeUI { Find-NativeUI $versionName $null } 'About version matching this running Windows executable'
    Wait-NativeFixedSettings 'About inside Settings'
    Native-Frame '07-about-dark-native'
    # The dimmed logo behind its deliberately opaque scrim no longer serves
    # as a color-threshold alignment probe. Verify the dialog's visible glyph.
    $closeName=Native-Label @(0x5173,0x95ed,0x5173,0x4e8e)
    $closeControl=Wait-NativeUI { Find-NativeUI $closeName ([Windows.Automation.ControlType]::Button) -Focusable } 'About dialog close action'
    $closeBox=$closeControl.Current.BoundingRectangle
    $appBox=[MdlQaBackdrop]::AppBounds($script:nativeQaWindow)
    $dpi=[MdlQaBackdrop]::WindowDpi($script:nativeQaWindow)/96.0
    $glyph=[MdlQaBackdrop]::ReadInk((Join-Path $out '07-about-dark-native.png'),$appBox,$closeBox.Left,$closeBox.Top,$closeBox.Right,$closeBox.Bottom,$dpi,$false)
    if (!$glyph -or $glyph.Pixels -lt 10) { throw 'No painted About close glyph could be measured.' }
    $dx=[Math]::Abs(($glyph.CenterX-$closeBox.Left-$closeBox.Width/2)/$dpi)
    $dy=[Math]::Abs(($glyph.CenterY-$closeBox.Top-$closeBox.Height/2)/$dpi)
    if ($dx -gt 1.2 -or $dy -gt 1.2) { throw "The About close glyph was off-center: dx=$dx; dy=$dy." }
    Write-Output 'PASS: native About close glyph is visually centered, within 1.2 DIP of its click target.'
    Send-NativeKey '{ESC}'
    $null = Wait-NativeUI { !(Current-UpdateButton) -and (Is-NativeFocus (Current-AboutButton)) } 'Escape restores About trigger focus'
    Write-Output ('PASS: exact About version {0}, visible and focusable direct contact without exposing the email as text; the fixed mail route was inspected, no mail app was launched, and Escape restored About focus.' -f $versionText)

}

function Read-SyntheticPinPreference {
    # Read only the app profile created by this script, never the runner's own profile.
    $file = Join-Path $local 'MinioDropLink/templates.dat'
    if (!(Test-Path -LiteralPath $file -PathType Leaf)) { return $false }
    $cipher = [IO.File]::ReadAllBytes($file)
    $plain = [Security.Cryptography.ProtectedData]::Unprotect($cipher,$null,[Security.Cryptography.DataProtectionScope]::CurrentUser)
    try {
        $book = [Text.Encoding]::UTF8.GetString($plain) | ConvertFrom-Json
        $stored = Property $book 'AlwaysOnTop'
        if ($stored -isnot [bool]) { throw 'The scratch profile does not contain a boolean pin setting.' }
        return $stored
    } finally { [Array]::Clear($plain,0,$plain.Length) }
}
function Set-NativePin([bool]$enabled) {
    $pinLabel = Native-Label @(0x7a97,0x53e3,0x7f6e,0x9876)
    $pin = Wait-NativeUI { Find-NativeUI $pinLabel ([Windows.Automation.ControlType]::Button) } 'titlebar pin'
    $current = [MdlQaBackdrop]::AlwaysOnTop($script:nativeQaWindow)
    if ($current -ne $enabled) {
        if (!(Is-NativeVisibleRect $pin) -or ![MdlQaBackdrop]::FocusExact($script:nativeQaWindow,$process.Id)) {
            throw 'The exact titlebar pin is not safe to click.'
        }
        $b = $pin.Current.BoundingRectangle
        if (![MdlQaBackdrop]::ClickExact($script:nativeQaWindow,$process.Id,[int]($b.Left+$b.Width/2),[int]($b.Top+$b.Height/2))) {
            throw 'No pin click was sent outside the owned window.'
        }
    }
    $null = Wait-NativeUI {
        ([MdlQaBackdrop]::AlwaysOnTop($script:nativeQaWindow) -eq $enabled) -and
        ((Read-SyntheticPinPreference) -eq $enabled)
    } "Windows style and saved preference both reflect topmost=$enabled" 65
    # The native command saves the preference before responding to the renderer.
    # Where WebView2 exposes the accessible toggle, also require its reply.
    for ($i=0;$i -lt 25;$i++) {
        $currentPin = Find-NativeUI $pinLabel ([Windows.Automation.ControlType]::Button)
        if (!$currentPin) { throw 'The titlebar pin disappeared while its change settled.' }
        $toggle = $null
        if (!$currentPin.TryGetCurrentPattern([Windows.Automation.TogglePattern]::Pattern,[ref]$toggle)) {
            Start-Sleep -Milliseconds 200
            return
        }
        if (($toggle.Current.ToggleState -eq [Windows.Automation.ToggleState]::On) -eq $enabled) { return }
        Start-Sleep -Milliseconds 70
    }
    throw 'The renderer did not acknowledge the persisted pin state.'
}
function Verify-NativePin {
    if ([MdlQaBackdrop]::AlwaysOnTop($script:nativeQaWindow) -or (Read-SyntheticPinPreference)) {
        throw 'A fresh template profile unexpectedly starts topmost.'
    }
    Set-NativePin $true
    Native-Frame '08-window-pinned-native'
    Set-NativePin $false
    Write-Output 'PASS: actual titlebar clicks toggle real Win32 topmost both ways, with saved preferences checked between clicks.'
}

function Release-QATestCom($object) {
    if ($null -ne $object -and [Runtime.InteropServices.Marshal]::IsComObject($object)) {
        $null = [Runtime.InteropServices.Marshal]::ReleaseComObject($object)
    }
}
function Observe-QANativeExplorerSelection([string]$Directory,[string]$ExpectedFile) {
    # Optional proof. Do not enumerate any other folder's items, close an
    # Explorer window, alter shell policy, or substitute a successful HRESULT.
    $shell=$null
    try {
        $shell=New-Object -ComObject Shell.Application
        $timer=[Diagnostics.Stopwatch]::StartNew()
        do {
            $windows=$null
            try {
                $windows=$shell.Windows()
                for ($i=0;$windows -and $i -lt [Math]::Min($windows.Count,32);$i++) {
                    $entry=$null; $document=$null; $selected=$null; $item=$null
                    try {
                        $entry=$windows.Item($i)
                        if (!$entry -or [IO.Path]::GetFileName([string]$entry.FullName) -ine 'explorer.exe') { continue }
                        $location=$null
                        if (![Uri]::TryCreate([string]$entry.LocationURL,[UriKind]::Absolute,[ref]$location) -or
                            !$location.IsFile -or $location.IsUnc -or
                            !$location.LocalPath.TrimEnd('\').Equals($Directory.TrimEnd('\'),[StringComparison]::OrdinalIgnoreCase)) { continue }
                        $document=$entry.Document
                        $selected=$document.SelectedItems()
                        if ($selected.Count -ne 1) { continue }
                        $item=$selected.Item(0)
                        if ($item -and [string]$item.Path -ieq $ExpectedFile) { return $true }
                    } catch {
                        # A removed/unsupported COM view isn't positive evidence.
                    } finally {
                        Release-QATestCom $item
                        Release-QATestCom $selected
                        Release-QATestCom $document
                        Release-QATestCom $entry
                    }
                }
            } finally { Release-QATestCom $windows }
            Start-Sleep -Milliseconds 180
        } while ($timer.Elapsed.TotalSeconds -lt 7)
    } catch {
        return $false
    } finally { Release-QATestCom $shell }
    return $false
}
function Verify-NativeHistoryDate {
    $triggerLabel=Native-Label @(0x7b5b,0x9009,0x5386,0x53f2,0x65e5,0x671f)
    $previous=Native-Label @(0x4e0a,0x4e2a,0x6708)
    $next=Native-Label @(0x4e0b,0x4e2a,0x6708)
    $today=Native-Label @(0x4eca,0x5929)
    $clear=Native-Label @(0x6e05,0x9664)
    $defaultLabel=$triggerLabel + ([char]0xff1a) + (Get-Date).ToString('yyyy-MM-dd',[Globalization.CultureInfo]::InvariantCulture)
    $trigger=Wait-NativeUI { Find-NativeUI $defaultLabel ([Windows.Automation.ControlType]::Button) -Focusable } 'History calendar trigger'
    Click-ExactNativeControl $trigger 'open packaged History calendar'
    $null=Wait-NativeUI { Is-NativeVisibleRect (Find-NativeUI $today ([Windows.Automation.ControlType]::Button)) } 'visible custom calendar footer'
    $prevButton=Wait-NativeUI { Find-NativeUI $previous ([Windows.Automation.ControlType]::Button) -Focusable } 'previous month calendar control'
    Click-ExactNativeControl $prevButton 'previous month in packaged calendar'
    $nextButton=Wait-NativeUI { Find-NativeUI $next ([Windows.Automation.ControlType]::Button) -Focusable } 'next month calendar control'
    Click-ExactNativeControl $nextButton 'next month in packaged calendar'
    Native-Frame '09-history-calendar-native'
    Send-NativeKey '{ESC}'
    $null=Wait-NativeUI { !(Find-NativeUI $today ([Windows.Automation.ControlType]::Button)) -and (Is-NativeFocus (Find-NativeUI $defaultLabel ([Windows.Automation.ControlType]::Button))) } 'Escape dismisses calendar and restores History date trigger'
    Click-ExactNativeControl $trigger 'reopen History calendar to clear the default local date'
    $clearButton=Wait-NativeUI { Find-NativeUI $clear ([Windows.Automation.ControlType]::Button) -Focusable } 'clear the selected local date'
    Click-ExactNativeControl $clearButton 'show encrypted records from all dates'
    $null=Wait-NativeUI { !(Find-NativeUI $today ([Windows.Automation.ControlType]::Button)) -and (Is-NativeFocus (Find-NativeUI $triggerLabel ([Windows.Automation.ControlType]::Button))) } 'clear selects all dates and restores focus'
    Write-Output 'PASS: native History defaults to the local date, renders the themed calendar and clears to all dates without resetting.'
}

function Verify-NativeHistorySource {
    $sourceLabel=Native-Label @(0x6e90,0x6587,0x4ef6,0x4f4d,0x7f6e)
    $fixture=Join-Path $temporaryRoot 'mdl-history-appdata-v1'
    $directory=Join-Path $fixture (Native-Label @(0x793a,0x4f8b,0x20,0x6e90,0x6587,0x4ef6))
    $validPath=Join-Path $directory 'QA-link-9.txt'
    $missingPath=Join-Path $directory 'QA-link-8.txt'
    foreach ($p in @($fixture,$directory,$validPath)) {
        if ((Get-Item -LiteralPath $p).Attributes -band [IO.FileAttributes]::ReparsePoint) {
            throw 'A synthetic source fixture must not cross a reparse point.'
        }
    }
    if (!(Test-Path -LiteralPath $validPath -PathType Leaf) -or (Test-Path -LiteralPath $missingPath)) {
        throw 'The source fixture did not seed the expected existing and removed files.'
    }
    if (Find-NativeUI $sourceLabel $null) {
        throw 'The former inline source location disclosure was still present.'
    }
    $oldRow=Wait-NativeUI { Find-NativeHistoryNameBounds 'QA-link-7.txt' } 'visible legacy filename'
    Verify-NativeHistoryContext $oldRow $false '09-history-context-legacy-native'
    $missingRow=Wait-NativeUI { Find-NativeHistoryNameBounds 'QA-link-8.txt' } 'visible filename for the known removed source'
    Verify-NativeHistoryContext $missingRow $true '09-history-context-missing-reveal-native' $missingPath -SelectMissingFixture
    $current=Wait-NativeUI { Find-NativeHistoryNameBounds 'QA-link-9.txt' } 'visible filename for the existing source'
    Verify-NativeHistoryContext $current $true '09-history-context-present-native' $validPath -SelectPresentFixture
    Write-Output 'PASS: Full History has no inline source disclosure. Context fallback, missing-file status and the exact source path remain available.'
}

function Test-NativeHistoryRect($Rect,$App) {
    return ($Rect -and !$Rect.IsEmpty -and $Rect.Width -gt 2 -and $Rect.Height -gt 2 -and
        $Rect.Left -ge ($App.Left-2) -and $Rect.Right -le ($App.Right+2) -and
        $Rect.Top -ge ($App.Top-2) -and $Rect.Bottom -le ($App.Bottom+2))
}
function Find-NativeHistoryNameBounds([string]$FileName) {
    if ($process.HasExited -or ![MdlQaBackdrop]::HasExactForeground($script:nativeQaWindow,$process.Id)) { return $null }
    $root = [Windows.Automation.AutomationElement]::FromHandle($script:nativeQaWindow)
    $app = [MdlQaBackdrop]::AppBounds($script:nativeQaWindow)
    if (!$root -or $app.IsEmpty) { return $null }
    $byName = [Windows.Automation.PropertyCondition]::new([Windows.Automation.AutomationElement]::NameProperty,$FileName)
    $nodes = $root.FindAll([Windows.Automation.TreeScope]::Descendants,$byName)
    $best = $null
    for ($i=0;$i -lt [Math]::Min($nodes.Count,12);$i++) {
        $node=$nodes[$i]
        if ($node.Current.ControlType -eq [Windows.Automation.ControlType]::Button -or !(Is-NativeVisibleRect $node)) { continue }
        $rect=$node.Current.BoundingRectangle
        if ($node.Current.ControlType -eq [Windows.Automation.ControlType]::Text -and $rect.Width -le $app.Width*.64) { return $rect }
        if (!$best -or $rect.Width*$rect.Height -lt $best.Width*$best.Height) { $best=$rect }
    }
    # WebView2 may flatten styled static text into a document rather than
    # expose a leaf name (or return the enclosing row's bounding rectangle).
    $documentType=[Windows.Automation.PropertyCondition]::new([Windows.Automation.AutomationElement]::ControlTypeProperty,[Windows.Automation.ControlType]::Document)
    $docs=$root.FindAll([Windows.Automation.TreeScope]::Descendants,$documentType)
    for ($i=0;$i -lt [Math]::Min($docs.Count,4);$i++) {
        $pattern=$null
        try {
            if (!$docs[$i].TryGetCurrentPattern([Windows.Automation.TextPattern]::Pattern,[ref]$pattern)) { continue }
            $text=$pattern.DocumentRange.FindText($FileName,$false,$false)
            if ($text -and $text.GetText(128) -ceq $FileName) {
                foreach ($rect in $text.GetBoundingRectangles()) {
                    if (Test-NativeHistoryRect $rect $app) { return $rect }
                }
            }
        } catch [Windows.Automation.ElementNotAvailableException] { }
    }
    return $best
}
function Find-NativeHistoryCopy([string]$FileName,[string]$Label,[switch]$Compact) {
    $script:historyCopyProbe='no-owned-window'
    if ($process.HasExited -or ![MdlQaBackdrop]::HasExactForeground($script:nativeQaWindow,$process.Id)) { return $null }
    $root = [Windows.Automation.AutomationElement]::FromHandle($script:nativeQaWindow)
    $app = [MdlQaBackdrop]::AppBounds($script:nativeQaWindow)
    if (!$root -or $app.IsEmpty) { return $null }
    $nameBounds=Find-NativeHistoryNameBounds $FileName
    $conditions=@(
        [Windows.Automation.PropertyCondition]::new([Windows.Automation.AutomationElement]::NameProperty,$Label),
        [Windows.Automation.PropertyCondition]::new([Windows.Automation.AutomationElement]::ControlTypeProperty,[Windows.Automation.ControlType]::Button)
    )
    $condition=[Windows.Automation.AndCondition]::new([Windows.Automation.Condition[]]$conditions)
    $found=$root.FindAll([Windows.Automation.TreeScope]::Descendants,$condition)
    $visible=0
    $matches=@()
    $scale=[Math]::Max(1,[MdlQaBackdrop]::WindowDpi($script:nativeQaWindow)/96.0)
    $limit=if ($Compact) { 8 } else { 26 }
    for ($i=0;$i -lt [Math]::Min($found.Count,12);$i++) {
        $copy=$found[$i]
        if (!$copy.Current.IsEnabled -or !(Is-NativeVisibleRect $copy)) { continue }
        $visible++
        if (!$nameBounds) { continue }
        $bounds=$copy.Current.BoundingRectangle
        if ($bounds.Left -lt ($app.Left+$app.Width*.60) -or $bounds.Left -lt ($nameBounds.Left+18*$scale)) { continue }
        $delta=[Math]::Abs(($nameBounds.Top+$nameBounds.Height/2)-($bounds.Top+$bounds.Height/2))/$scale
        if ($delta -le $limit) { $matches += [pscustomobject]@{NameBounds=$nameBounds;Copy=$copy;Delta=$delta} }
    }
    $script:historyCopyProbe="visible-name=$([bool]$nameBounds); labeled-buttons=$($found.Count); visible-buttons=$visible; right-row-candidates=$($matches.Count)"
    $ordered=@($matches | Sort-Object Delta)
    if ($ordered.Count -eq 0) { return $null }
    if ($ordered.Count -gt 1 -and $ordered[1].Delta-$ordered[0].Delta -lt 4) { return $null }
    return $ordered[0]
}
function Click-NativeHistoryName($Bounds) {
    $app = [MdlQaBackdrop]::AppBounds($script:nativeQaWindow)
    if (!(Test-NativeHistoryRect $Bounds $app) -or ![MdlQaBackdrop]::FocusExact($script:nativeQaWindow,$process.Id)) {
        throw 'The exact filename hit area is not safe to click.'
    }
    $x=[int]($Bounds.Left+[Math]::Min(16,$Bounds.Width/2))
    $y=[int]($Bounds.Top+$Bounds.Height/2)
    if (![MdlQaBackdrop]::ClickExact($script:nativeQaWindow,$process.Id,$x,$y)) {
        throw 'No filename click was sent outside the owned window.'
    }
}
function Test-NativeSourceTooltip([string]$SyntheticPath) {
    # In the chosen test states no source disclosure is open; exact visible
    # path text can only belong to its app-owned tooltip. Some WebView2
    # versions flatten role=tooltip into a Text node.
    return ($SyntheticPath -and (Is-NativeVisibleRect (Find-NativeUI $SyntheticPath $null)))
}
function Verify-NativeHistoryContext($Bounds,[bool]$CanReveal,[string]$Frame,[string]$TooltipPath='', [switch]$SelectMissingFixture,[switch]$SelectPresentFixture) {
    $app=[MdlQaBackdrop]::AppBounds($script:nativeQaWindow)
    if (!(Test-NativeHistoryRect $Bounds $app) -or ![MdlQaBackdrop]::FocusExact($script:nativeQaWindow,$process.Id)) {
        throw 'The synthetic history row is not in the exact owned foreground.'
    }
    $x=[int]($Bounds.Left+[Math]::Min(16,$Bounds.Width/2))
    $y=[int]($Bounds.Top+$Bounds.Height/2)
    $hintObserved=$false
    if($TooltipPath){
        if(![MdlQaBackdrop]::MoveExact($script:nativeQaWindow,$process.Id,$x,$y)){
            throw 'Could not hover the intended synthetic history row within its owned window.'
        }
        try {
            $null=Wait-NativeUI { Test-NativeSourceTooltip $TooltipPath } 'the exact synthetic source tooltip after a native pointer move' 14
            $hintObserved=$true
        } catch {
            Write-Host 'LIMIT: WebView2 UIA did not expose this exact synthetic tooltip before opening the menu. The pre-open frame is visual evidence for review only.'
        }
        # Deliberately do not park the pointer: a normal native capture parks
        # it outside and would dismiss exactly the tooltip being measured.
        if(![MdlQaBackdrop]::WriteWindow($script:nativeQaWindow,$process.Id,(Join-Path $out "$Frame-tooltip-before.png"),$false)){
            Write-Host ('LIMIT: the hover frame could not be captured with native foreground ownership: ' + [MdlQaBackdrop]::CaptureFailure())
        }
    }
    if (![MdlQaBackdrop]::RightClickExact($script:nativeQaWindow,$process.Id,$x,$y)) {
        throw 'Could not right-click the exact synthetic history row.'
    }
    $text=Native-Label @(0x5728,0x76ee,0x5f55,0x4e2d,0x663e,0x793a)
    $item=Wait-NativeUI {
        $c=Find-NativeUI $text $null
        if((Is-NativeVisibleRect $c)-and [bool]$c.Current.IsEnabled -eq $CanReveal){$c}
    } 'history context source action appears with expected availability'
    if (!(Test-NativeHistoryRect $item.Current.BoundingRectangle $app)){
        throw 'The source context action crossed the native window bounds.'
    }
    if($TooltipPath -and (Test-NativeSourceTooltip $TooltipPath)){throw 'A history source tooltip remained visible under its open context menu.'}
    if($TooltipPath){
        if(![MdlQaBackdrop]::WriteWindow($script:nativeQaWindow,$process.Id,(Join-Path $out "$Frame.png"),$false)){
            Write-Host ('LIMIT: the menu frame could not be captured without moving the pointer: ' + [MdlQaBackdrop]::CaptureFailure())
        }
    } else {
        Native-Frame $Frame
    }
    if($SelectMissingFixture){
        Click-ExactNativeControl $item 'reveal only the known missing synthetic source'
        $message=Native-Label @(0x65e0,0x6cd5,0x6253,0x5f00,0x6e90,0x6587,0x4ef6,0x4f4d,0x7f6e,0xff0c,0x539f,0x6587,0x4ef6,0x53ef,0x80fd,0x5df2,0x79fb,0x52a8,0x6216,0x5220,0x9664,0x3002)
        $null=Wait-NativeUI { !(Find-NativeUI $text $null) -and (Is-NativeVisibleRect (Find-NativeUI $message $null)) } 'context Reveal closed the menu and reached the missing-source status in the app'
    } elseif($SelectPresentFixture){
        Click-ExactNativeControl $item 'reveal only the known existing synthetic source'
        $directory=[IO.Path]::GetDirectoryName($TooltipPath)
        if (Observe-QANativeExplorerSelection $directory $TooltipPath) {
            Write-Output 'PASS: actual local Explorer selected the single exact synthetic file with a Unicode-and-space parent.'
        } else {
            Write-Output 'LIMIT: the runner did not make the exact synthetic Explorer selection observable.'
        }
        if (![MdlQaBackdrop]::FocusExact($script:nativeQaWindow,$process.Id)) {
            throw 'Could not restore foreground to the exact QA app after Explorer.'
        }
        $null=Wait-NativeUI { !(Find-NativeUI $text $null) } 'existing source action closes the context menu'
    } else {
        Send-NativeKey '{ESC}'
        $null=Wait-NativeUI { !(Find-NativeUI $text $null) } 'Escape closes only the history row context menu'
    }
    if($TooltipPath){
        Start-Sleep -Milliseconds 350  # Longer than the normal hover delay; pointer has not moved.
        if(Test-NativeSourceTooltip $TooltipPath){throw 'Restoring history focus after the context menu reopened the source tooltip without new hover.'}
        Native-Frame "$Frame-after-dismissal"
        if($hintObserved){Write-Output 'PASS: an observed native source tooltip disappeared under the context menu and stayed closed after dismissal without new hover.'}
    }
}
function Get-NativeHomeRailOffsets {
    $outcome=@{}
    $p=$script:nativeQaWindow
    $area=[MdlQaBackdrop]::AppBounds($p)
    $scale=[MdlQaBackdrop]::WindowDpi($p)/96.0
    if ($area.IsEmpty -or $scale -le 0) { return $outcome }
    $names=[ordered]@{
        pin=(Native-Label @(0x7a97,0x53e3,0x7f6e,0x9876))
        settings=(Native-Label @(0x8bbe,0x7f6e))
        minimize=(Native-Label @(0x6700,0x5c0f,0x5316))
        close=(Native-Label @(0x5173,0x95ed))
        activity=(Native-Label @(0x67e5,0x770b,0x4e0a,0x4f20,0x8fdb,0x5ea6))
        drop=(Native-Label @(0x62d6,0x5165,0x6587,0x4ef6,0x6216,0x70b9,0x51fb,0x9009,0x62e9))
    }
    foreach ($key in $names.Keys) {
        try {
            $item=Find-NativeUI $names[$key] ([Windows.Automation.ControlType]::Button)
            if (!(Is-NativeVisibleRect $item)) { continue }
            $bounds=$item.Current.BoundingRectangle
            if ($key -ne 'drop' -and ($bounds.Top-$area.Top)/$scale -gt 52) { continue }
            # The outer window still expands toward the right when it fits,
            # but its chrome now follows the right content edge.
            $horizontal=if ($key -eq 'drop') { ($bounds.Left-$area.Left)/$scale } else { ($area.Right-$bounds.Right)/$scale }
            $outcome[$key]=@($horizontal,(($bounds.Top-$area.Top)/$scale))
        } catch {
            # The packaged WebView2 may not expose accessible controls on this
            # runner. Native HWND motion and pixel captures remain mandatory.
        }
    }
    return $outcome
}
function Assert-NativeHomeRail([hashtable]$Folded,[hashtable]$Expanded) {
    $count=0
    foreach ($key in $Folded.Keys) {
        if (!$Expanded.ContainsKey($key)) { continue }
        $count++
        if ([Math]::Abs($Folded[$key][0]-$Expanded[$key][0]) -gt 2.5 -or
            [Math]::Abs($Folded[$key][1]-$Expanded[$key][1]) -gt 2.5) {
            throw "Native Home $key shifted from its assigned edge (upload left; chrome right)."
        }
    }
    if ($count) { Write-Output "Verified stable native edge anchoring for $count available controls (upload left, chrome right)." }
    else { Write-Output 'LIMIT: no paired UI Automation controls available for separate rail offset checks; native HWND motion evidence remains required.' }
}
function Find-NativeMotionCrossing($Trace,[string]$Axis,[double]$Threshold) {
    $prev=$null
    foreach($point in $Trace){
        $v=[double]$point.$Axis
        if($null -ne $prev -and [double]$prev.$Axis -lt $Threshold -and $v -ge $Threshold){
            $part=($Threshold-[double]$prev.$Axis)/($v-[double]$prev.$Axis)
            return $prev.time + $part*($point.time-$prev.time)
        }
        $prev=$point
    }
    return $null
}
function Assert-NativeSynchronizedMotion([string]$Name,$Samples,$From,$To) {
    $dw=$To.Width-$From.Width
    $dh=$To.Height-$From.Height
    if([Math]::Abs($dw) -lt 25 -or [Math]::Abs($dh) -lt 25){throw "Both HWND dimensions must change during $Name."}
    $trace=@(foreach($s in $Samples){
        [pscustomobject]@{time=[double]$s.milliseconds;w=([int]$s.width-$From.Width)/$dw;h=([int]$s.height-$From.Height)/$dh}
    })
    $worst=($trace|ForEach-Object{[Math]::Abs($_.w-$_.h)}|Measure-Object -Maximum).Maximum
    if($worst -gt .19){throw ('Window width and height separated into distinct phases in {0} (normalized delta {1:F3}).' -f $Name,$worst)}
    $paired=0
    foreach($target in @(.14,.84)){
        $w=Find-NativeMotionCrossing $trace 'w' $target
        $h=Find-NativeMotionCrossing $trace 'h' $target
        if($null -ne $w -and $null -ne $h){
            if([Math]::Abs($w-$h) -gt 33){throw "The two HWND axes crossed a common progress marker too far apart in $Name."}
            $paired++
        }
    }
    $t20=Find-NativeMotionCrossing $trace 'w' .20
    $t50=Find-NativeMotionCrossing $trace 'w' .50
    $t80=Find-NativeMotionCrossing $trace 'w' .80
    $distinct=@($trace|Where-Object {$_.w -gt .05 -and $_.w -lt .95}|Select-Object -ExpandProperty w -Unique).Count
    if($paired -lt 2 -or $distinct -lt 4 -or $null -eq $t20 -or $null -eq $t50 -or $null -eq $t80){
        Write-Output ("LIMIT: short native sample for $Name (crossings=$paired; intermediate sizes=$distinct); no ease-out timing claim.")
        return
    }
    $early=$t50-$t20
    $late=$t80-$t50
    if($late -lt ($early-8)){throw ('Window motion sped up rather than gently slowing in {0}: early={1:F1}ms late={2:F1}ms.' -f $Name,$early,$late)}
    if($late -lt $early+5){
        Write-Output ('PASS: both HWND axes changed together in {0}. LIMIT: easing was not clearly distinguishable at this sample cadence (early={1:F1}ms; late={2:F1}ms).' -f $Name,$early,$late)
    } else {
        Write-Output ('PASS: both HWND axes changed together and motion decelerated in {0} (max axis delta={1:F3}, 20-50%={2:F1}ms, 50-80%={3:F1}ms).' -f $Name,$worst,$early,$late)
    }
}
function Assert-NativeHomeMotionAnchor([string]$Name,$Folded,$Expanded,[double]$Scale) {
    $work=[Windows.Forms.Screen]::FromHandle($script:nativeQaWindow).WorkingArea
    $inset=[Math]::Round(7*$Scale)
    $samples=@(Import-Csv -LiteralPath (Join-Path $out $Name))
    if ($samples.Count -lt 3) { throw 'The native motion trace was unexpectedly empty.' }
    if ($Name -match 'close[.]csv$') {
        Assert-NativeSynchronizedMotion $Name $samples $Expanded $Folded
    } else {
        Assert-NativeSynchronizedMotion $Name $samples $Folded $Expanded
    }
    $maxW=[Math]::Max($Expanded.Width,($samples | ForEach-Object { [int]$_.width } | Measure-Object -Maximum).Maximum)
    $maxH=[Math]::Max($Expanded.Height,($samples | ForEach-Object { [int]$_.height } | Measure-Object -Maximum).Maximum)
    if ($Folded.Left -lt ($work.Left+$inset) -or $Folded.Top -lt ($work.Top+$inset) -or
        $Folded.Left+$maxW -gt ($work.Right-$inset) -or $Folded.Top+$maxH -gt ($work.Bottom-$inset)) {
        Write-Output "Native motion edge constrained in $Name; left/top immobility is not expected on this monitor."
        return
    }
    foreach ($sample in $samples) {
        if ([Math]::Abs([int]$sample.x-$Folded.Left) -gt 1 -or [Math]::Abs([int]$sample.y-$Folded.Top) -gt 1) {
            throw "Native Home moved its left/top during $Name despite ample work area."
        }
    }
    Write-Output "Verified fixed left/top throughout $Name ($($samples.Count) actual HWND samples)."
}

function Measure-NativeCompactFooterGap($App,$Footer,[double]$Scale,[string]$Frame) {
    $gap=($App.Bottom-$Footer.Bottom)/$Scale
    $hitHeight=$Footer.Height/$Scale
    # 9 DIP Home padding + 2 DIP sizing allowance + shell border, plus
    # fractional centering in the 29-DIP footer row. The previous mix
    # left about 19 DIP of whitespace. Never pass by shrinking the hit box.
    if($gap -lt 9 -or $gap -gt 16 -or $hitHeight -lt 27 -or $hitHeight -gt 32){
        throw ('{0}: compact footer-to-window gap is {1:F2} DIP (expected 9 to 16), with {2:F2} DIP hit height (expected 27 to 32).' -f $Frame,$gap,$hitHeight)
    }
    Write-Host ('PASS: {0} matched a {1:F2} DIP footer-to-window gap and {2:F2} DIP native hit target.' -f $Frame,$gap,$hitHeight)
    return [Math]::Round($gap,2)
}

function Verify-HistoryNativePointer {
    $script:foldedNativeProbe = ''
    try {
        $null = Wait-NativeUI {
            $process.Refresh()
            $h=$process.MainWindowHandle
            if ($h -eq [IntPtr]::Zero -or ![MdlQaBackdrop]::IsWindowVisible($h)) { return $false }
            $r=[MdlQaBackdrop]::AppBounds($h)
            $dpi=[MdlQaBackdrop]::WindowDpi($h)
            $foreground=[MdlQaBackdrop]::HasExactForeground($h,$process.Id)
            $script:foldedNativeProbe="width=$($r.Width); height=$($r.Height); dpi=$dpi; exactForeground=$foreground"
            if ($dpi -le 0 -or ![MdlQaBackdrop]::FocusExact($h,$process.Id)) { return $false }
            $script:nativeQaWindow=$h
            (Native-WidthMatches 232) -and $r.Height/($dpi/96.0) -ge 184 -and $r.Height/($dpi/96.0) -le 270
        } 'rendered 232-DIP packaged Home fixture' 110
    } catch {
        Write-Warning ("Folded fixture geometry diagnostics: " + $script:foldedNativeProbe)
        throw
    }
    $app = [MdlQaBackdrop]::AppBounds($script:nativeQaWindow)
    $scale=[MdlQaBackdrop]::WindowDpi($script:nativeQaWindow)/96.0
    $p = $script:nativeQaWindow
    $pidTest = $process.Id
    Native-Frame '08-recent-five-collapsed-native'
    Assert-NativeBrandEdge '08-recent-five-collapsed-native'
    $foldedRail=Get-NativeHomeRailOffsets
    # Map the pointer-only fixture position to live DPI. Home lost 7 DIP of
    # bottom whitespace (13 -> 9 padding plus 5 -> 2 fit allowance), not
    # button height. Prefer accessible bounds in the full acceptance route.
    $copyX = [int]($app.Right-28*$scale)
    $filenameX = [int]($app.Left+36*$scale)
    $fileY = [int]($app.Bottom-62*$scale)
    $beforeCopy=[MdlQaBackdrop]::ClipboardSequence()
    $expect='https://download.example.invalid:9443/test-bucket/jobs/synthetic-9/QA-link-9.txt?X-Amz-Signature=fixture-only'
    if (![MdlQaBackdrop]::ClickExact($p,$pidTest,$copyX,$fileY)) { throw 'Copy pointer was not sent into the owned app.' }
    $null = Wait-NativeUI {
        [MdlQaBackdrop]::ClipboardSequence() -ne $beforeCopy -and (Get-Clipboard -Raw) -ceq $expect
    } 'native Copy returns the exact seeded link'
    Start-Sleep -Milliseconds 180
    if ([MdlQaBackdrop]::AppBounds($p) -ne $app) { throw 'Copy unexpectedly changed the native Home dimensions.' }
    if (![MdlQaBackdrop]::ClickExact($p,$pidTest,$filenameX,$fileY)) { throw 'Filename pointer was not sent into the owned app.' }
    Start-Sleep -Milliseconds 240
    if ([MdlQaBackdrop]::AppBounds($p) -ne $app) { throw 'Clicking the filename unexpectedly expanded Home.' }

    # Test an actual hit well left of the glyph; the obsolete 38-DIP zone fails this.
    $expandX=[int]($app.Left+[Math]::Max(14*$scale,[Math]::Min($app.Width/2,116*$scale)-50*$scale))
    $expandY=[int]($app.Bottom-26*$scale)
    $open=[MdlQaBackdrop]::EnterAndSampleSize($p,$pidTest,(Join-Path $out 'motion-home-native-resize.csv'),(Join-Path $out '12-home-drawer-open'),$expandX,$expandY)
    if ($open -lt 3) { throw 'Native pointer expansion did not sample three distinct HWND widths.' }
    $null=Wait-NativeUI { Native-WidthMatches 430 } '430-DIP expanded native Home'
    $expanded=[MdlQaBackdrop]::AppBounds($p)
    if ($expanded.Height -lt $app.Height+100*$scale -or ![Windows.Forms.Screen]::FromHandle($p).WorkingArea.Contains($expanded)) {
        throw 'Expanded native Home did not fit five records in the current monitor work area.'
    }
    Assert-NativeHomeMotionAnchor 'motion-home-native-resize.csv' $app $expanded $scale
    Assert-NativeHomeRail $foldedRail (Get-NativeHomeRailOffsets)
    Native-Frame '08-recent-five-native'
    Assert-NativeBrandEdge '08-recent-five-native'

    # Native pointer hits well inside the broad collapse cell, not the 46-DIP history cell.
    $collapseX=[int]($expanded.Left+[Math]::Min($expanded.Width*.43,116*$scale))
    $collapseY=[int]($expanded.Bottom-26*$scale)
    $close=[MdlQaBackdrop]::EnterAndSampleSize($p,$pidTest,(Join-Path $out 'motion-home-native-close.csv'),(Join-Path $out '12-home-drawer-close'),$collapseX,$collapseY)
    if ($close -lt 3) { throw 'Native pointer collapse did not sample three distinct HWND widths.' }
    $null=Wait-NativeUI {
        $r=[MdlQaBackdrop]::AppBounds($p)
        [Math]::Abs($r.Width-$app.Width) -le 3 -and [Math]::Abs($r.Height-$app.Height) -le 3
    } 'same app and original native dimensions after left-side collapse'
    Assert-NativeHomeMotionAnchor 'motion-home-native-close.csv' $app $expanded $scale
    $restored=[MdlQaBackdrop]::AppBounds($p)
    if ([Math]::Abs($restored.Left-$app.Left) -gt 1 -or [Math]::Abs($restored.Top-$app.Top) -gt 1) {
        throw 'Native Home did not restore its original left/top after collapse.'
    }
    Native-Frame '08-recent-collapsed-after-pointer-native'
    Assert-NativeBrandEdge '08-recent-collapsed-after-pointer-native'

    $reopen=[MdlQaBackdrop]::AppBounds($p)
    $otherSide=[int]($reopen.Left+[Math]::Min($reopen.Width-14*$scale,[Math]::Min($reopen.Width/2,116*$scale)+50*$scale))
    if (![MdlQaBackdrop]::ClickExact($p,$pidTest,$otherSide,[int]($reopen.Bottom-26*$scale))) { throw 'Native pointer could not reopen from the right side of the compact footer.' }
    $null=Wait-NativeUI { Native-WidthMatches 430 } 'reopened native Home'
    Start-Sleep -Milliseconds 220
    $expanded=[MdlQaBackdrop]::AppBounds($p)
    $historyX=[int]($expanded.Right-34*$scale)
    $historyY=[int]($expanded.Bottom-26*$scale)
    if (![MdlQaBackdrop]::ClickExact($p,$pidTest,$historyX,$historyY)) { throw 'Right-end history pointer was not sent into the owned app.' }
    $null=Wait-NativeUI {
        $r=[MdlQaBackdrop]::AppBounds($p)
        (Native-WidthMatches 430) -and ($r.Height -gt $expanded.Height+80*$scale)
    } 'far-right button navigates from expanded Home to the taller full-history page'
    Native-Frame '09-history-after-restart-native'
    Assert-NativeBrandEdge '09-history-after-restart-native'
    Write-Output ("PASS: exact-package HWND pointer copied the seeded link without expanding, filename click did not expand, " +
        "opened and closed by the left zone ($open and $close real width samples), returned to original dimensions, " +
        "and the separate far-right action opened the full-history page. Portably bundled binary was not built by this test.")
}

function Verify-NativeHistory {
    if (!$Desktop -or !$HistoryFixture) { return }
    # On this runner a second WebView process did not create a usable document
    # after the first QA process was forcibly stopped. Start the exact packaged
    # entry directly with files written earlier by the separate Rust seeder.
    # The fixture has no templates, so this still tests a fresh first launch.
    if (!$HistoryOnly) {
        $backText = Native-Label @(0x8fd4,0x56de)
        $back = Wait-NativeUI { Find-NativeUI $backText ([Windows.Automation.ControlType]::Button) } 'Settings Back control'
        Click-ExactNativeControl $back 'Settings Back control'
    }
    $label = Native-Label @(0x67e5,0x770b,0x5168,0x90e8,0x5386,0x53f2,0x8bb0,0x5f55)
    $oldHeader = Native-Label @(0x5386,0x53f2,0x8bb0,0x5f55)
    $oldToggle = Native-Label @(0x66f4,0x591a,0x6700,0x8fd1,0x8bb0,0x5f55)
    $expandRecent = Native-Label @(0x5c55,0x5f00,0x6700,0x8fd1,0x8bb0,0x5f55)
    $collapseRecent = Native-Label @(0x6536,0x8d77,0x6700,0x8fd1,0x8bb0,0x5f55)
    $copyLabel = Native-Label @(0x590d,0x5236,0x8fd9,0x6761,0x94fe,0x63a5)
    $unknown = Native-Label @(0x5230,0x671f,0x65f6,0x95f4,0x672a,0x77e5)
    $labelAdd = Native-Label @(0x6dfb,0x52a0,0x4e0a,0x4f20,0x6a21,0x677f)
    try {
        # The second instance owns its own fresh WebView2 profile. The mere
        # existence of an HWND does not mean the React document has booted.
        $add = Wait-NativeUI { Find-NativeUI $labelAdd ([Windows.Automation.ControlType]::Button) } 'restarted WebView document and first-run action' 125
        if ((Find-NativeUI $oldHeader ([Windows.Automation.ControlType]::Button)) -or
            (Find-NativeUI $oldToggle ([Windows.Automation.ControlType]::Button))) {
            throw 'The compact Home must not show duplicate history actions.'
        }
    } catch {
        Capture-VerifiedDesktop '08-history-fixture-diagnostic'
        throw
    }
    $toggle = Wait-NativeUI { $control=Find-NativeUI $expandRecent ([Windows.Automation.ControlType]::Button) -Focusable; if (Is-NativeVisibleRect $control) { $control } } 'separate recent-history footer button'
    $script:historyCopyProbe='not-attempted'
    try {
        $pair = Wait-NativeUI { Find-NativeHistoryCopy 'QA-link-9.txt' $copyLabel -Compact } 'newest plain filename and its right-hand Copy button'
    } catch {
        Write-Warning "Native compact history locator: $script:historyCopyProbe"
        throw
    }
    $addBounds = $add.Current.BoundingRectangle
    $nameBounds = $pair.NameBounds
    $copyBounds = $pair.Copy.Current.BoundingRectangle
    $toggleBounds = $toggle.Current.BoundingRectangle
    if (Is-NativeVisibleRect (Find-NativeUI $label ([Windows.Automation.ControlType]::Button))) { throw 'Compact Home displayed full history before expanding.' }
    $scale = [Math]::Max(1,[MdlQaBackdrop]::WindowDpi($script:nativeQaWindow)/96.0)
    $centerDelta = [Math]::Abs(($nameBounds.Top+$nameBounds.Height/2)-($copyBounds.Top+$copyBounds.Height/2))/$scale
    $compactApp=[MdlQaBackdrop]::AppBounds($script:nativeQaWindow)
    $leftGutter=($toggleBounds.Left-$compactApp.Left)/$scale
    $rightGutter=($compactApp.Right-$toggleBounds.Right)/$scale
    if (!(Is-NativeVisibleRect $add) -or $nameBounds.Top -lt ($addBounds.Bottom-2) -or $centerDelta -gt 5 -or
        [Math]::Abs($leftGutter-$rightGutter) -gt 2 -or $leftGutter -lt 7 -or $leftGutter -gt 18 -or
        $toggleBounds.Width/$scale -lt ($compactApp.Width/$scale)-36 -or
        $toggleBounds.Top -lt ([Math]::Max($nameBounds.Bottom,$copyBounds.Bottom)-2)) {
        throw 'Compact history needs filename/Copy on one row and the separate full inner-width disclosure below.'
    }
    if ((Find-NativeUI 'QA-link-9.txt' ([Windows.Automation.ControlType]::Button)) -or
        (Is-NativeVisibleRect (Find-NativeUI $unknown $null))) {
        throw 'Compact history must not turn the filename into a button or show expanded metadata.'
    }
    for ($i=1;$i -le 8;$i++) {
        if (Find-NativeHistoryNameBounds "QA-link-$i.txt") { throw 'Old recent rows must default to collapsed.' }
    }
    $null = Wait-NativeUI { Native-WidthMatches 232 } 'collapsed recent home returns to the 232-DIP Windows layout' 60
    $folded = [MdlQaBackdrop]::AppBounds($script:nativeQaWindow)
    Native-Frame '08-recent-five-collapsed-native'
    Assert-NativeBrandEdge '08-recent-five-collapsed-native'
    $compactFooter=Wait-NativeUI { $edge=Find-NativeUI $expandRecent ([Windows.Automation.ControlType]::Button); if(Is-NativeVisibleRect $edge){$edge} } 'visible compact footer after a native frame'
    $null=Measure-NativeCompactFooterGap ([MdlQaBackdrop]::AppBounds($script:nativeQaWindow)) $compactFooter.Current.BoundingRectangle $scale '08-recent-five-collapsed-native'
    $historyFixture=Join-Path $temporaryRoot 'mdl-history-appdata-v1'
    $historySourceDir=Join-Path $historyFixture (Native-Label @(0x793a,0x4f8b,0x20,0x6e90,0x6587,0x4ef6))
    Verify-NativeHistoryContext $nameBounds $true '08-history-context-compact-native' (Join-Path $historySourceDir 'QA-link-9.txt')
    $foldedRail=Get-NativeHomeRailOffsets

    Click-NativeHistoryName $pair.NameBounds
    Start-Sleep -Milliseconds 270
    if (!(Native-WidthMatches 232) -or ([MdlQaBackdrop]::AppBounds($script:nativeQaWindow)) -ne $folded -or
        (Find-NativeHistoryNameBounds 'QA-link-8.txt')) {
        throw 'The newest filename itself must not expand the recent-history drawer.'
    }
    $pair = Wait-NativeUI { Find-NativeHistoryCopy 'QA-link-9.txt' $copyLabel -Compact } 'compact Copy button remains available'
    $pair.Copy.SetFocus()
    $null = Wait-NativeUI { Is-NativeFocus $pair.Copy } 'right-hand compact Copy keyboard focus'
    $beforeCopy = [MdlQaBackdrop]::ClipboardSequence()
    $expectedCopy = 'https://download.example.invalid:9443/test-bucket/jobs/synthetic-9/QA-link-9.txt?X-Amz-Signature=fixture-only'
    Send-NativeKey '{ENTER}'
    $null = Wait-NativeUI {
        [MdlQaBackdrop]::ClipboardSequence() -ne $beforeCopy -and (Get-Clipboard -Raw) -ceq $expectedCopy
    } 'compact Copy wrote the exact seeded synthetic newest link without logging it'
    $toggle = Find-NativeUI $expandRecent ([Windows.Automation.ControlType]::Button) -Focusable
    $toggle.SetFocus()
    $null = Wait-NativeUI { Is-NativeFocus (Find-NativeUI $expandRecent ([Windows.Automation.ControlType]::Button)) } 'focus on expand recent history footer'
    $motion = [MdlQaBackdrop]::EnterAndSampleSize($script:nativeQaWindow,$process.Id,
        (Join-Path $out 'motion-home-native-resize.csv'),(Join-Path $out '12-home-drawer-open'))
    if ($motion -lt 3) { throw 'Native home expansion did not exhibit enough distinct widths on the animation-enabled runner.' }
    $null = Wait-NativeUI {
        (Find-NativeHistoryNameBounds 'QA-link-5.txt') -and
        ([MdlQaBackdrop]::AppBounds($script:nativeQaWindow)).Height -gt $folded.Height + 25 -and
        (Native-WidthMatches 430)
    } 'four earlier recent rows appear and real native window grows wider and taller' 60
    $expanded = [MdlQaBackdrop]::AppBounds($script:nativeQaWindow)
    if (![Windows.Forms.Screen]::FromHandle($script:nativeQaWindow).WorkingArea.Contains($expanded)) {
        throw 'Expanded home window crossed the monitor work area.'
    }
    Assert-NativeHomeMotionAnchor 'motion-home-native-resize.csv' $folded $expanded $scale
    Assert-NativeHomeRail $foldedRail (Get-NativeHomeRailOffsets)
    $seenCopies=@()
    for ($i=5;$i -le 9;$i++) {
        $rowFile = "QA-link-$i.txt"
        $rowPair = Wait-NativeUI { Find-NativeHistoryCopy $rowFile $copyLabel } "expanded recent row $i, including its own right-hand Copy"
        if ($rowPair.Delta -gt 4) {
            throw 'The right-hand Copy action must align to the filename line, not the center of the expanded record.'
        }
        foreach ($seen in $seenCopies) {
            if ([Windows.Automation.Automation]::Compare($rowPair.Copy,$seen)) {
                throw 'Expanded history reused one Copy control for different visible records.'
            }
        }
        $seenCopies += $rowPair.Copy
        if($i -eq 7){Verify-NativeHistoryContext $rowPair.NameBounds $false '08-history-context-legacy-native'}
    }
    for ($i=1;$i -le 4;$i++) {
        if (Find-NativeHistoryNameBounds "QA-link-$i.txt") { throw 'The recent drawer exceeded its five-row limit.' }
    }
    $expandedToggle = Wait-NativeUI {
        $t=Find-NativeUI $collapseRecent ([Windows.Automation.ControlType]::Button) -Focusable
        if (Is-NativeVisibleRect $t) { $t }
    } 'expanded footer changes its accessible name to collapse'
    $first = $expandedToggle.Current.BoundingRectangle
    $full = Wait-NativeUI { $a=Find-NativeUI $label ([Windows.Automation.ControlType]::Button) -Focusable; if (Is-NativeVisibleRect $a) { $a } } 'complete history next to collapse in the footer'
    $fullBounds = $full.Current.BoundingRectangle
    $sideGap = ($fullBounds.Left-$first.Right)/$scale
    $verticalGap = [Math]::Abs(($fullBounds.Top+$fullBounds.Height/2)-($first.Top+$first.Height/2))/$scale
    $rightInset = ($expanded.Right-$fullBounds.Right)/$scale
    $historyWidth = $fullBounds.Width/$scale
    if ($sideGap -lt 5 -or $sideGap -gt 12 -or $verticalGap -gt 4 -or
        [Math]::Abs($historyWidth-46) -gt 3 -or [Math]::Abs($rightInset-11) -gt 4 -or
        $first.Width -lt ($expanded.Width*0.72)) {
        throw 'The broad left collapse zone and the small independently clickable far-right history zone must share one footer.'
    }
    $last = Find-NativeHistoryNameBounds 'QA-link-5.txt'
    if ($first.Top -lt ($last.Bottom-2)) { throw 'The expanded disclosure must stay on a separate footer after the last visible record.' }
    if (![MdlQaBackdrop]::WheelExact($script:nativeQaWindow,$process.Id,[int]($last.Left+$last.Width/2),[int]($last.Top+$last.Height/2))) {
        throw 'Refusing a scroll wheel event outside the exact packaged test window.'
    }
    Start-Sleep -Milliseconds 240
    $afterWheel = (Find-NativeUI $collapseRecent ([Windows.Automation.ControlType]::Button)).Current.BoundingRectangle
    if ([Math]::Abs($first.Top-$afterWheel.Top) -gt 1 -or !(Is-NativeVisibleRect (Find-NativeUI $labelAdd ([Windows.Automation.ControlType]::Button)))) {
        throw 'The fully fitting home surface scrolled when all five rows already fit.'
    }
    Native-Frame '08-recent-five-native'
    Assert-NativeBrandEdge '08-recent-five-native'
    $toggle = Find-NativeUI $collapseRecent ([Windows.Automation.ControlType]::Button) -Focusable
    $toggle.SetFocus()
    $null = Wait-NativeUI { Is-NativeFocus (Find-NativeUI $collapseRecent ([Windows.Automation.ControlType]::Button)) } 'expanded footer regains focus'
    $null = [MdlQaBackdrop]::EnterAndSampleSize($script:nativeQaWindow,$process.Id,
        (Join-Path $out 'motion-home-native-close.csv'),(Join-Path $out '12-home-drawer-close'))
    $null = Wait-NativeUI {
        $foldedToggle=Find-NativeUI $expandRecent ([Windows.Automation.ControlType]::Button) -Focusable
        !(Find-NativeHistoryNameBounds 'QA-link-8.txt') -and
        (Is-NativeVisibleRect $foldedToggle) -and (Is-NativeFocus $foldedToggle) -and
        [Windows.Automation.Automation]::Compare($toggle,$foldedToggle) -and
        [Math]::Abs(([MdlQaBackdrop]::AppBounds($script:nativeQaWindow)).Height-$folded.Height) -le 3 -and
        [Math]::Abs(([MdlQaBackdrop]::AppBounds($script:nativeQaWindow)).Width-$folded.Width) -le 3
    } 'same footer retains focus, changes to expand and returns to one visible record at original HWND height' 60
    Assert-NativeHomeMotionAnchor 'motion-home-native-close.csv' $folded $expanded $scale
    $restored=[MdlQaBackdrop]::AppBounds($script:nativeQaWindow)
    if ([Math]::Abs($restored.Left-$folded.Left) -gt 1 -or [Math]::Abs($restored.Top-$folded.Top) -gt 1) {
        throw 'Native Home did not restore its original left/top after collapse.'
    }

    $toggle = Wait-NativeUI { Find-NativeUI $expandRecent ([Windows.Automation.ControlType]::Button) -Focusable } 'separate footer button after re-collapse'
    Click-ExactNativeControl $toggle 'expand recent history from its footer again'
    $button = Wait-NativeUI { Find-NativeUI $label ([Windows.Automation.ControlType]::Button) -Focusable } 'full history action on expanded Home'
    Optional-ScrollNative $button
    Click-ExactNativeControl $button 'full history action on expanded Home'
    Verify-NativeHistoryDate
    $null = Wait-NativeUI { Find-NativeUI 'QA-link-1.txt' $null } 'older entry from the encrypted history after a new app process'
    Native-Frame '09-history-after-restart-native'
    Assert-NativeBrandEdge '09-history-after-restart-native'
    Write-Host "PASS: native compact Home puts the newest plain filename and working keyboard Copy on one row, with a separate disclosure below. The filename does not expand it. The disclosure shows four older records, each with Copy (HWND $($folded.Width)x$($folded.Height) -> $($expanded.Width)x$($expanded.Height); $motion sampled widths), no unnecessary outer scrolling, and restores the original height. Full history still opens older encrypted records."
    if (!$HistoryOnly) { Verify-NativeHistorySource }
}

function Verify-PackagedExplorerHandoff {
    # Keep this check additive: same packaged app, same scoped profile; no external targets.
    if (!$Desktop) { return }
    $owner = $process.Id
    $unicode = Native-Label @(0x822a,0x62cd)
    $inputs = @((Join-Path $run ('QA '+$unicode+' 1.txt')),(Join-Path $run 'QA file 2.txt'))
    $closeLabel = Native-Label @(0x5173,0x95ed)
    $background = Native-Label @(0x8f6c,0x5165,0x540e,0x53f0)
    $notUploaded = Native-Label @(0x6587,0x4ef6,0x5c1a,0x672a,0x4e0a,0x4f20,0xff0c,0x8bf7,0x5148,0x8bbe,0x7f6e,0x9ed8,0x8ba4,0x6a21,0x677f,0x3002)
    Set-NativePin $true
    $closeBtn = Wait-NativeUI { Find-NativeUI $closeLabel ([Windows.Automation.ControlType]::Button) } 'titlebar Close button'
    $closeBtn.SetFocus()
    $null = Wait-NativeUI { Is-NativeFocus (Find-NativeUI $closeLabel ([Windows.Automation.ControlType]::Button)) } 'Close button focus'
    Send-NativeKey '{ENTER}'
    $trayChoice = Wait-NativeUI { Find-NativeUI $background ([Windows.Automation.ControlType]::Button) } 'first-close background choice'
    Click-ExactNativeControl $trayChoice 'visible first-close background action'
    try {
        $null = Wait-NativeUI { ![MdlQaBackdrop]::IsWindowVisible($script:nativeQaWindow) } 'same app entered tray'
    } catch {
        $failure = $_
        $stillOpen = $false
        try { $stillOpen = [bool](Find-NativeUI $background ([Windows.Automation.ControlType]::Button)) } catch {}
        $exactForeground = [MdlQaBackdrop]::HasExactForeground($script:nativeQaWindow,$owner)
        Write-Warning "Native background action did not hide original HWND: choice-visible=$stillOpen; foreground-owned=$exactForeground."
        try { Capture-VerifiedDesktop '10-explorer-tray-transition-diagnostic-native' } catch {}
        throw $failure
    }
    foreach ($file in $inputs) { [IO.File]::WriteAllText($file,'synthetic no-upload fixture') }
    $children = @()
    try {
        foreach ($file in $inputs) {
            $info = [Diagnostics.ProcessStartInfo]::new($exe)
            $info.UseShellExecute = $false
            $info.WorkingDirectory = $portable
            $info.Arguments = '--explorer-upload -- "'+$file+'"'
            $info.EnvironmentVariables['LOCALAPPDATA'] = $local
            $children += [Diagnostics.Process]::Start($info)
        }
        foreach ($child in $children) {
            if (!$child.WaitForExit(7000) -or $child.ExitCode -ne 0) { throw 'The packaged Explorer launcher did not exit after handoff.' }
        }
        $null = Wait-NativeUI { [MdlQaBackdrop]::IsWindowVisible($script:nativeQaWindow) } 'original window restored from the tray by Explorer handoff'
        $null = Wait-NativeUI { Find-NativeUI $notUploaded $null } 'explicit no-default, no-upload state in original PID'
        if (![MdlQaBackdrop]::AlwaysOnTop($script:nativeQaWindow)) { throw 'Topmost window style was lost on tray restore.' }

        if ($process.HasExited -or $owner -ne $process.Id) { throw 'Original packaged app instance did not survive Explorer handoff.' }
        Native-Frame '10-explorer-no-default-native'
        Write-Output 'PASS: packaged app accepted two Unicode or spaced Explorer command-line launches into one tray instance, restored that same native window, and asked for a default template without uploading.'
    } finally {
        foreach ($child in $children) {
            if (!$child.HasExited) { try { $child.Kill() } catch {} }
            $child.Dispose()
        }
    }
}

function Set-QANativeTemplateField([string]$Label,[string]$Value,[switch]$QuietValue) {
    $edit = Wait-NativeUI { Find-NativeUI $Label ([Windows.Automation.ControlType]::Edit) } 'synthetic template editor field'
    Optional-ScrollNative $edit
    $edit.SetFocus()
    $null = Wait-NativeUI { Is-NativeFocus $edit } 'focus on synthetic template editor'
    Send-NativeKey '^a'
    Send-NativeKey $Value -QuietValue:$QuietValue
}
function Add-QANativeTemplate([string]$Name,[string]$Suffix) {
    $addLabel = Native-Label @(0x65b0,0x589e,0x6a21,0x677f)
    $saveLabel = Native-Label @(0x4fdd,0x5b58,0x6a21,0x677f)
    $managerBackLabel = Native-Label @(0x8fd4,0x56de,0x8bbe,0x7f6e)
    $add = Wait-NativeUI { Find-NativeUI $addLabel ([Windows.Automation.ControlType]::Button) } 'manager new template button'
    Click-ExactNativeControl $add 'manager new template button'
    Set-QANativeTemplateField (Native-Label @(0x6a21,0x677f,0x540d,0x79f0)) $Name
    Set-QANativeTemplateField (Native-Label @(0x4e0a,0x4f20,0x5730,0x5740)) "https://upload-$Suffix.example.invalid"
    Set-QANativeTemplateField (Native-Label @(0x4e0b,0x8f7d,0x94fe,0x63a5,0x5730,0x5740)) "https://download-$Suffix.example.invalid"
    Set-QANativeTemplateField 'Access Key' "qa-synthetic-$Suffix" -QuietValue
    Set-QANativeTemplateField 'Secret Key' "qa-secret-$Suffix" -QuietValue
    Set-QANativeTemplateField 'Bucket' "qa-bucket-$Suffix"
    $save = Wait-NativeUI { Find-NativeUI $saveLabel ([Windows.Automation.ControlType]::Button) } 'save synthetic template'
    Optional-ScrollNative $save
    $save.SetFocus()
    $null = Wait-NativeUI { Is-NativeFocus $save } 'focus on synthetic Save'
    Send-NativeKey '{ENTER}'
    $null = Wait-NativeUI {
        (Find-NativeUI $managerBackLabel ([Windows.Automation.ControlType]::Button)) -and
        (Find-NativeUI $Name ([Windows.Automation.ControlType]::Button)) -and
        !(Find-NativeUI $saveLabel ([Windows.Automation.ControlType]::Button))
    } 'saving returned to template manager with the new row' 55
}
function Read-QANativeTemplateOrder {
    $cipher = [IO.File]::ReadAllBytes((Join-Path $local 'MinioDropLink/templates.dat'))
    $plain = [Security.Cryptography.ProtectedData]::Unprotect($cipher,$null,[Security.Cryptography.DataProtectionScope]::CurrentUser)
    try {
        $book = [Text.Encoding]::UTF8.GetString($plain) | ConvertFrom-Json
        $names = @($book.Templates | ForEach-Object { $_.Name })
        $defaultId = Property $book 'ExplorerDefaultTemplateId'
        $defaultRow = @($book.Templates | Where-Object { $_.TemplateId -ceq $defaultId })
        # Return only non-sensitive identity and order, not endpoints or fixture credentials.
        $defaultName = if ($defaultRow.Count -eq 1) { $defaultRow[0].Name } else { $null }
        return [pscustomobject]@{Names=$names; DefaultName=$defaultName}
    } finally { [Array]::Clear($plain,0,$plain.Length) }
}
function Test-QANativeCredentialField([string]$Label,[string]$Expected) {
    $edit = Find-NativeUI $Label ([Windows.Automation.ControlType]::Edit)
    if (!$edit -or !$edit.Current.IsEnabled -or
        $edit.GetCurrentPropertyValue([Windows.Automation.AutomationElement]::IsPasswordProperty) -ne $false) {
        return $false
    }
    $pattern = $null
    if (!$edit.TryGetCurrentPattern([Windows.Automation.ValuePattern]::Pattern,[ref]$pattern)) { return $false }
    return [String]::Equals($pattern.Current.Value,$Expected,[StringComparison]::Ordinal)
}
function Assert-QANativeNoCredentialsOutsideEditor {
    foreach ($label in @('Access Key','Secret Key')) {
        if (Find-NativeUI $label ([Windows.Automation.ControlType]::Edit)) {
            throw 'An edit control for template credentials remained reachable outside its editor.'
        }
    }
    foreach ($label in @('qa-synthetic-a','qa-secret-a','qa-synthetic-b','qa-secret-b')) {
        if (Find-NativeUI $label $null) { throw 'A synthetic credential leaked into non-editor accessible text.' }
    }
}
function Open-QANativeSavedTemplate([string]$Name,[string]$Suffix) {
    $editor = Native-Label @(0x7f16,0x8f91,0x6a21,0x677f)
    $row = Wait-NativeUI { Find-NativeUI $Name ([Windows.Automation.ControlType]::Button) } 'saved synthetic template manager row'
    Click-ExactNativeControl $row 'saved synthetic template editor'
    $null = Wait-NativeUI {
        (Find-NativeUI $editor $null) -and
        (Test-QANativeCredentialField 'Access Key' "qa-synthetic-$Suffix") -and
        (Test-QANativeCredentialField 'Secret Key' "qa-secret-$Suffix")
    } 'saved editor exposes only this synthetic template in enabled plaintext fields' 65
    foreach ($label in @('Access Key','Secret Key')) {
        $field = Find-NativeUI $label ([Windows.Automation.ControlType]::Edit)
        Optional-ScrollNative $field
        $field.SetFocus()
        $null = Wait-NativeUI { (Is-NativeFocus $field) -and (Is-NativeVisibleRect $field) } 'saved credential field is visible and keyboard focusable'
    }
}
function Return-QANativeSavedTemplate {
    $labelBack = Native-Label @(0x8fd4,0x56de)
    $managerBackLabel = Native-Label @(0x8fd4,0x56de,0x8bbe,0x7f6e)
    $back = Wait-NativeUI { Find-NativeUI $labelBack ([Windows.Automation.ControlType]::Button) } 'back from synthetic credential editor'
    Click-ExactNativeControl $back 'back from synthetic credential editor'
    $null = Wait-NativeUI { Find-NativeUI $managerBackLabel ([Windows.Automation.ControlType]::Button) } 'manager after closing the saved editor'
    Assert-QANativeNoCredentialsOutsideEditor
}
function Verify-NativeTemplateCredentials {
    # The native capture process owns a private runtime profile, not the
    # runner's regular profile. Only the two synthetic records above are read.
    if ($env:RUNNER_ENVIRONMENT -ne 'github-hosted') {
        throw 'Credential UIA checks are permitted only in a disposable GitHub-hosted Windows runner.'
    }
    Assert-QANativeNoCredentialsOutsideEditor
    Open-QANativeSavedTemplate 'CI Alpha' 'a'
    Return-QANativeSavedTemplate
    Open-QANativeSavedTemplate 'CI Bravo' 'b'
    Return-QANativeSavedTemplate
    $managerBackLabel = Native-Label @(0x8fd4,0x56de,0x8bbe,0x7f6e)
    $managerEntry = Native-Label @(0x6a21,0x677f,0x7ba1,0x7406)
    $out = Wait-NativeUI { Find-NativeUI $managerBackLabel ([Windows.Automation.ControlType]::Button) } 'back from template manager'
    Click-ExactNativeControl $out 'back from template manager'
    $in = Wait-NativeUI { Find-NativeUI $managerEntry ([Windows.Automation.ControlType]::Button) } 'return to the template manager'
    Assert-QANativeNoCredentialsOutsideEditor
    Click-ExactNativeControl $in 'return to the template manager'
    Open-QANativeSavedTemplate 'CI Alpha' 'a'
    Return-QANativeSavedTemplate
    # Intentionally no screenshot while the credentials are visible.
    Write-Output 'PASS: native UIA switched saved template A to B and reopened A; only the active saved editor displayed its enabled plaintext fields. The manager and settings did not expose these fixture values.'
}
function Get-QAHomeButton([string]$Label) {
    return Wait-NativeUI {
        $n=Find-NativeUI $Label ([Windows.Automation.ControlType]::Button)
        if (Is-NativeVisibleRect $n) { $n }
    } 'visible known control in the synthetic Home layout'
}
function Assert-NativeInk([string]$Frame,[string]$Kind,$Rect,$App,[double]$Scale,[switch]$Accent,[switch]$Dots) {
    $ink=[MdlQaBackdrop]::ReadInk((Join-Path $out "$Frame.png"),$App,$Rect.Left,$Rect.Top,$Rect.Right,$Rect.Bottom,$Scale,[bool]$Accent)
    if (!$ink -or $ink.Pixels -lt 4 -or $ink.Width/$Scale -lt 4 -or $ink.Width/$Scale -gt 27 -or
        [Math]::Abs($ink.CenterX-($Rect.Left+$Rect.Width/2))/$Scale -gt 4 -or
        [Math]::Abs($ink.CenterY-($Rect.Top+$Rect.Height/2))/$Scale -gt 6 -or ($Dots -and $ink.Groups -ne 3)) {
        $counts=if ($ink) {"pixels=$($ink.Pixels); groups=$($ink.Groups); width=$([Math]::Round($ink.Width/$Scale,1)); dx=$([Math]::Round(($ink.CenterX-($Rect.Left+$Rect.Width/2))/$Scale,1))"} else {'no controlled pixel crop'}
        throw "Native $Kind visible glyph was not centered/recognizable in $Frame ($counts)."
    }
    return [pscustomobject]@{kind=$Kind; pixels=$ink.Pixels; groups=$ink.Groups; widthDip=[Math]::Round($ink.Width/$Scale,2);
        centerDeltaDip=[Math]::Round(($ink.CenterX-($Rect.Left+$Rect.Width/2))/$Scale,2)}
}
function Get-QARecentRowBounds {
    $label=Native-Label @(0x6700,0x8fd1,0x5b8c,0x6210)
    $root=[Windows.Automation.AutomationElement]::FromHandle($script:nativeQaWindow)
    $cond=[Windows.Automation.PropertyCondition]::new([Windows.Automation.AutomationElement]::NameProperty,$label)
    $nodes=$root.FindAll([Windows.Automation.TreeScope]::Descendants,$cond)
    for($i=0;$i -lt [Math]::Min(6,$nodes.Count);$i++){
        $node=$nodes[$i]
        if (!(Is-NativeVisibleRect $node) -or !(Find-NativeUI 'QA-link-9.txt' $null -within $node)) { continue }
        $list=$node.Current.BoundingRectangle
        if($list.Width -ge 100){return $list}
    }
    return $null
}
function Test-QAConfiguredHomeSnapshot([string]$Theme,[string]$Phase,[string]$RouteLabel) {
    $expanded=$Phase -eq 'expanded'
    $expectedWidth=if ($expanded) { 430 } else { 232 }
    $null=Wait-NativeUI { Native-WidthMatches $expectedWidth } 'settled configured native Home dimensions' 65
    $frame="13-home-$Theme-$Phase-native"
    Native-Frame $frame | Out-Host
    Assert-NativeBrandEdge $frame
    $app=[MdlQaBackdrop]::AppBounds($script:nativeQaWindow)
    $scale=[MdlQaBackdrop]::WindowDpi($script:nativeQaWindow)/96.0
    $dropLabel=Native-Label @(0x62d6,0x5165,0x6587,0x4ef6,0x6216,0x70b9,0x51fb,0x9009,0x62e9)
    $drop=(Get-QAHomeButton $dropLabel).Current.BoundingRectangle
    $expandLabel=Native-Label @(0x5c55,0x5f00,0x6700,0x8fd1,0x8bb0,0x5f55)
    $collapseLabel=Native-Label @(0x6536,0x8d77,0x6700,0x8fd1,0x8bb0,0x5f55)
    $fullLabel=Native-Label @(0x67e5,0x770b,0x5168,0x90e8,0x5386,0x53f2,0x8bb0,0x5f55)
    $foldLabel=if($expanded){$collapseLabel}else{$expandLabel}
    $toggle=(Get-QAHomeButton $foldLabel).Current.BoundingRectangle
    $footerGapDip=if(!$expanded){Measure-NativeCompactFooterGap $app $toggle $scale $frame}else{$null}
    $footerRight=$toggle.Right
    if($expanded){
        $history=(Get-QAHomeButton $fullLabel).Current.BoundingRectangle
        if([Math]::Abs($history.Width/$scale-46) -gt 2.5 -or ($history.Left-$toggle.Right)/$scale -lt 4 -or
            [Math]::Abs(($history.Top+$history.Height/2)-($toggle.Top+$toggle.Height/2))/$scale -gt 3){
            throw 'The independent 46-DIP history action and disclosure must share one footer row.'
        }
        $footerRight=$history.Right
    } elseif(Is-NativeVisibleRect (Find-NativeUI $fullLabel ([Windows.Automation.ControlType]::Button))){
        throw 'The independent history action was visible while the drawer was closed.'
    }
    if([Math]::Abs(($toggle.Left-$drop.Left)/$scale) -gt 2.5 -or [Math]::Abs(($footerRight-$drop.Right)/$scale) -gt 2.5){
        throw "Native $Phase footer and drop zone do not share their inner edges."
    }
    $row=Get-QARecentRowBounds
    if($row){
        if([Math]::Abs(($row.Left-$drop.Left)/$scale) -gt 2.5 -or [Math]::Abs(($row.Right-$drop.Right)/$scale) -gt 2.5){
            throw "Native $Phase history and drop zone do not share their inner edges."
        }
    } else {
        Write-Host "LIMIT: $frame UIA did not expose the history list container. Its rendered rows are in the native screenshot; their exact edges were not automatically asserted."
    }
    $glyph=@((Assert-NativeInk $frame 'upload mark' $drop $app $scale -Accent),
            (Assert-NativeInk $frame 'footer mark' $toggle $app $scale -Dots:(!$expanded)))
    $actions=[ordered]@{
        template=$RouteLabel
        activity=(Native-Label @(0x67e5,0x770b,0x4e0a,0x4f20,0x8fdb,0x5ea6))
        pin=(Native-Label @(0x7a97,0x53e3,0x7f6e,0x9876))
        settings=(Native-Label @(0x8bbe,0x7f6e))
        minimize=(Native-Label @(0x6700,0x5c0f,0x5316))
        close=(Native-Label @(0x5173,0x95ed))
    }
    $byName=[ordered]@{}
    $previous=$null
    foreach($key in $actions.Keys){
        $current=(Get-QAHomeButton $actions[$key]).Current.BoundingRectangle
        if(($current.Top-$app.Top)/$scale -gt 43 -or $current.Bottom -gt $drop.Top -or
            ($previous -and ($current.Left -lt $previous.Right-1 -or
                [Math]::Abs(($current.Top+$current.Height/2)-($previous.Top+$previous.Height/2))/$scale -gt 2.5))){
            throw "Native $Phase title action $key wraps, overlaps, or sits off the shared row."
        }
        $byName[$key]=[Math]::Round(($app.Right-$current.Right)/$scale,2)
        $glyph+=Assert-NativeInk $frame "titlebar $key" $current $app $scale
        $previous=$current
    }
    if($byName.close -lt 5 -or $byName.close -gt 16){
        throw "Native $Phase close control is not in the right chrome gutter."
    }
    $luma=Header-Lightness $frame
    if(($Theme -eq 'light' -and $luma -lt 140) -or ($Theme -eq 'dark' -and $luma -gt 125)){
        throw "Native captured $Phase frame did not show the requested $Theme palette ($luma)."
    }
    $report=[pscustomobject]@{theme=$Theme;phase=$Phase;widthPx=$app.Width;heightPx=$app.Height;scale=$scale;
        historyEdgesVerified=[bool]$row;footerGapDip=$footerGapDip;rightActionOffsetsDip=$byName;glyphs=$glyph}
    $report | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath (Join-Path $out "$frame.json") -Encoding UTF8
    Write-Host "PASS: packaged native $Theme $Phase Home at $expectedWidth DIP, checked footer/drop alignment, actual centered marks, and six painted titlebar actions."
    return $report
}
function Verify-QAConfiguredHomeLayouts([string]$Theme,[string]$RouteLabel) {
    if(!$HistoryFixture){Write-Host 'LIMIT: no recent-record fixture supplied; configured Home drawer layouts not measured.';return}
    Assert-QANativeNoCredentialsOutsideEditor
    $fold=Test-QAConfiguredHomeSnapshot $Theme 'compact' $RouteLabel
    $expandLabel=Native-Label @(0x5c55,0x5f00,0x6700,0x8fd1,0x8bb0,0x5f55)
    $collapseLabel=Native-Label @(0x6536,0x8d77,0x6700,0x8fd1,0x8bb0,0x5f55)
    Click-ExactNativeControl (Get-QAHomeButton $expandLabel) 'configured footer opens recent history'
    $wide=Test-QAConfiguredHomeSnapshot $Theme 'expanded' $RouteLabel
    Click-ExactNativeControl (Get-QAHomeButton $collapseLabel) 'configured footer closes recent history'
    $closed=Test-QAConfiguredHomeSnapshot $Theme 'reclosed' $RouteLabel
    foreach($key in $fold.rightActionOffsetsDip.Keys){
        if([Math]::Abs($fold.rightActionOffsetsDip[$key]-$wide.rightActionOffsetsDip[$key]) -gt 2.5 -or
            [Math]::Abs($fold.rightActionOffsetsDip[$key]-$closed.rightActionOffsetsDip[$key]) -gt 2.5){
            throw "Native $Theme titlebar $key does not keep its right-edge anchor through expansion and closing."
        }
    }
    if([Math]::Abs($fold.heightPx-$closed.heightPx) -gt 3){throw 'Configured Home did not recover its prior height.'}
}
function Set-QAHomeLightTheme {
    $settingsLabel=Native-Label @(0x8bbe,0x7f6e)
    $generalLabel=Native-Label @(0x901a,0x7528)
    $labelBack=Native-Label @(0x8fd4,0x56de)
    $labelTheme=Native-Label @(0x5916,0x89c2)
    $labelSystem=Native-Label @(0x8ddf,0x968f,0x7cfb,0x7edf)
    $labelLight=Native-Label @(0x6d45,0x8272)
    $labelDark=Native-Label @(0x6697,0x8272)
    $labelAbout=Native-Label @(0x5173,0x4e8e)
    Click-ExactNativeControl (Get-QAHomeButton $settingsLabel) 'settings to switch the synthetic Home palette'
    Click-ExactNativeControl (Get-QAHomeButton $generalLabel) 'General to switch the synthetic Home palette'
    $null=Open-NativeThemePicker
    Send-NativeKey '{HOME}'
    Send-NativeKey '{DOWN}'
    Send-NativeKey '{ENTER}'
    $null=Wait-NativeUI { Native-ClosedPicker } 'light theme selection returns focus in General'
    Click-ExactNativeControl (Get-QAHomeButton $labelBack) 'General back after light theme'
    $null=Wait-NativeUI { Current-AboutButton } 'settings landing after applying light theme'
    Click-ExactNativeControl (Get-QAHomeButton $labelBack) 'Home after light theme'
}
function Assert-QATransferFrames([string]$Prefix,[int]$Count,$App,$IdleRect) {
    # Compare only the real idle panel content, excluding the trigger/hover
    # pixels. Native capture inputs were guarded by the same exact HWND/PID.
    $x=[int][Math]::Floor($IdleRect.Left-$App.Left)
    $y=[int][Math]::Floor($IdleRect.Top-$App.Top)
    $w=[int][Math]::Ceiling($IdleRect.Width)
    $h=[int][Math]::Ceiling($IdleRect.Height)
    $metric=[MdlQaBackdrop]::TransitionMix($Prefix,$Count,$x,$y,$w,$h)
    if(!$metric -or $metric.SignalPixels -lt 8){
        Write-Host 'LIMIT: the idle panel did not supply enough changed pixels at its known screen bounds for transition measurement.'
    } elseif($metric.DistinctSteps -lt 2) {
        Write-Host ("LIMIT: sampled compositor endpoints differ but intermediate states could not be separated (samples={0}; peakGapMs={1}; signal pixels={2}); not proof of smooth motion." -f
            $metric.DistinctSteps,$metric.PeakGap,$metric.SignalPixels)
    } else {
        Write-Host ("PASS: actual idle-panel compositor trace found {0} distinct intermediate paint levels (10 to 90 percent between stable endpoints; signal pixels={1}; peakGapMs={2})." -f
            $metric.DistinctSteps,$metric.SignalPixels,$metric.PeakGap)
    }
}
function Verify-QAIdleTransfer([string]$Theme) {
    $openLabel=Native-Label @(0x67e5,0x770b,0x4e0a,0x4f20,0x8fdb,0x5ea6)
    $closeLabel=Native-Label @(0x6536,0x8d77,0x4e0a,0x4f20,0x8fdb,0x5ea6)
    $idleLabel=Native-Label @(0x6682,0x65e0,0x4e0a,0x4f20)
    $null=Wait-NativeUI { Native-WidthMatches 232 } 'settled configured Home before opening idle progress'
    Native-Frame "13-home-$Theme-idle-transfer-before-native"
    $p=$script:nativeQaWindow
    $before=[MdlQaBackdrop]::AppBounds($p)
    $count=26
    $openPrefix=Join-Path $out "14-transfer-$Theme-open"
    $closePrefix=Join-Path $out "14-transfer-$Theme-close"
    $trigger=Get-QAHomeButton $openLabel
    $r=$trigger.Current.BoundingRectangle
    if(![MdlQaBackdrop]::RecordExact($p,$process.Id,[int]($r.Left+$r.Width/2),[int]($r.Top+$r.Height/2),$openPrefix,$false,$count)){
        throw 'Opening progress was not captured in the same foreground HWND at fixed position and size.'
    }
    $idle=Wait-NativeUI { $n=Find-NativeUI $idleLabel $null; if(Is-NativeVisibleRect $n){$n} } 'configured idle transfer shows no uploads'
    $idleRect=$idle.Current.BoundingRectangle
    Native-Frame "13-home-$Theme-idle-transfer-native"
    if([MdlQaBackdrop]::AppBounds($p) -ne $before){throw 'Opening progress resized or moved the Home HWND.'}
    $null=Get-QAHomeButton $closeLabel
    if(![MdlQaBackdrop]::RecordExact($p,$process.Id,0,0,$closePrefix,$true,$count)){
        throw 'Dismissing progress with Escape was not captured in the same foreground HWND at fixed position and size.'
    }
    $null=Wait-NativeUI {
        $trigger=Find-NativeUI $openLabel ([Windows.Automation.ControlType]::Button)
        (Is-NativeVisibleRect $trigger) -and !(Is-NativeVisibleRect (Find-NativeUI $idleLabel $null))
    } 'Escape closes the overlay without leaving Home'
    Native-Frame "13-home-$Theme-idle-transfer-closed-native"
    if([MdlQaBackdrop]::AppBounds($p) -ne $before){throw 'Closing progress resized or moved the Home HWND.'}
    Assert-QATransferFrames $openPrefix $count $before $idleRect
    Assert-QATransferFrames $closePrefix $count $before $idleRect
}
function Verify-NativeTemplateManager {
    # Run after the no-default Explorer QA, which must see an untouched empty
    # profile. No template below can reach a network: endpoints are .invalid
    # and this phase invokes only settings controls, never a transfer action.
    $managerBackLabel = Native-Label @(0x8fd4,0x56de,0x8bbe,0x7f6e)
    $null = Wait-NativeUI { Find-NativeUI $managerBackLabel ([Windows.Automation.ControlType]::Button) } 'Explorer no-default setup opens template manager directly'
    Add-QANativeTemplate 'CI Alpha' 'a'
    Add-QANativeTemplate 'CI Bravo' 'b'
    $first = Read-QANativeTemplateOrder
    if ($first.Names.Count -ne 2 -or $first.DefaultName) {
        throw 'Saving two named templates did not preserve the explicit unset default.'
    }
    $firstName = $first.Names[0]
    $secondName = $first.Names[1]
    $defaultLabel = Native-Label @(0x8bbe,0x4e3a,0x9ed8,0x8ba4)
    $defaultButton = Wait-NativeUI { Find-NativeUI $defaultLabel ([Windows.Automation.ControlType]::Button) } 'first template explicit default button'
    Click-ExactNativeControl $defaultButton 'set first template as default'
    $null = Wait-NativeUI { (Read-QANativeTemplateOrder).DefaultName -ceq $firstName } 'explicit first default saved into DPAPI'
    $pin = (Native-Label @(0x5c06,0x20)) + $secondName + (Native-Label @(0x20,0x7f6e,0x9876,0x5e76,0x8bbe,0x4e3a,0x9ed8,0x8ba4))
    $secondButton = Wait-NativeUI { Find-NativeUI $pin ([Windows.Automation.ControlType]::Button) } 'promote second template action'
    Click-ExactNativeControl $secondButton 'promote second template and set default'
    $null = Wait-NativeUI {
        $meta = Read-QANativeTemplateOrder
        $top = Find-NativeUI $secondName ([Windows.Automation.ControlType]::Button)
        $next = Find-NativeUI $firstName ([Windows.Automation.ControlType]::Button)
        ($meta.Names -join ',') -ceq "$secondName,$firstName" -and $meta.DefaultName -ceq $secondName -and
        $top -and $next -and $top.Current.BoundingRectangle.Top -lt $next.Current.BoundingRectangle.Top
    } 'promoted row visibly first and protected default follows exact order'
    Wait-NativeFixedSettings 'Populated template manager'
    Native-Frame '10-template-order-default-native'
    Assert-NativeBrandEdge '10-template-order-default-native'
    $move = (Native-Label @(0x4e0b,0x79fb,0x20)) + $secondName
    $down = Wait-NativeUI { Find-NativeUI $move ([Windows.Automation.ControlType]::Button) } 'move-down action on promoted template'
    Click-ExactNativeControl $down 'move the promoted template back down'
    $null = Wait-NativeUI {
        $meta = Read-QANativeTemplateOrder
        ($meta.Names -join ',') -ceq "$firstName,$secondName" -and $meta.DefaultName -ceq $firstName
    } 'moving the first row down persists the new first template as default'
    Write-Output 'PASS: native editor saved two disposable templates back to their manager; no implicit default on save, explicit default, promotion and move-down preserve rendered order and the DPAPI default identity.'
    Verify-NativeTemplateCredentials

    # The actual configured compact screen exposes the template in the
    # titlebar, never in the drop target. No synthetic upload is invoked.
    $managerBack = Wait-NativeUI { Find-NativeUI $managerBackLabel ([Windows.Automation.ControlType]::Button) } 'manager back before configured Home'
    Click-ExactNativeControl $managerBack 'return to settings after fixture setup'
    $goHomeLabel = Native-Label @(0x8fd4,0x56de)
    $goHome = Wait-NativeUI { Find-NativeUI $goHomeLabel ([Windows.Automation.ControlType]::Button) } 'settings back before configured Home'
    Click-ExactNativeControl $goHome 'return to configured compact Home'
    $uploadRouteLabel=(Native-Label @(0x4e0a,0x4f20,0x6a21,0x677f,0xff1a)) + 'CI Alpha ' + [char]0x00b7 + ' qa-bucket-a'
    $dropLabel=Native-Label @(0x62d6,0x5165,0x6587,0x4ef6,0x6216,0x70b9,0x51fb,0x9009,0x62e9)
    $route = Wait-NativeUI { $el=Find-NativeUI $uploadRouteLabel ([Windows.Automation.ControlType]::Button) -Focusable; if (Is-NativeVisibleRect $el) { $el } } 'template icon in configured compact titlebar'
    $drop = Wait-NativeUI { $el=Find-NativeUI $dropLabel ([Windows.Automation.ControlType]::Button); if (Is-NativeVisibleRect $el) { $el } } 'configured upload target'
    if ($route.Current.BoundingRectangle.Bottom -gt $drop.Current.BoundingRectangle.Top) {
        throw 'The template selector overlaps the compact upload box.'
    }
    Native-Frame '11-configured-compact-home-native'
    Assert-NativeBrandEdge '11-configured-compact-home-native'
    Click-ExactNativeControl $route 'titlebar template selector'
    $null = Wait-NativeUI {
        $picker=Find-NativeUI $uploadRouteLabel ([Windows.Automation.ControlType]::List)
        if (Is-NativeVisibleRect $picker) { $picker }
    } 'valid template popup in configured compact native surface'
    Native-Frame '11-configured-compact-template-menu-native'
    Send-NativeKey '{ESC}'
    $null=Wait-NativeUI { !(Find-NativeUI $uploadRouteLabel ([Windows.Automation.ControlType]::List)) } 'configured Home dismissed its template listbox'
    Write-Output 'PASS: configured compact Home keeps the template icon completely above the upload box; the genuine Windows WebView2 opens its listbox inside the native outer bounds.'
    Verify-QAConfiguredHomeLayouts 'dark' $uploadRouteLabel
    Verify-QAIdleTransfer 'dark'
    Set-QAHomeLightTheme
    Verify-QAConfiguredHomeLayouts 'light' $uploadRouteLabel
    Verify-QAIdleTransfer 'light'
    Write-Output 'LIMIT: these native screenshots exercise configured idle and drawer states; this fixture never starts an active upload, and this is not mixed-monitor or actual desktop Acrylic validation.'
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
    private int split = int.MinValue;
    [DllImport("dwmapi.dll")] private static extern int DwmFlush();
    [DllImport("winmm.dll")] private static extern uint timeBeginPeriod(uint milliseconds);
    [DllImport("winmm.dll")] private static extern uint timeEndPeriod(uint milliseconds);
    public static bool CaptureSplit(IntPtr handle,int pid,string prefix) {
        if(instance==null || !FocusExact(handle,pid))return false;
        var app=AppBounds(handle);
        var area=Rectangle.Inflate(app,6,6);
        if(app.Width<160 || app.Height<80 || !Screen.PrimaryScreen.WorkingArea.Contains(area))return false;
        var csv=new System.Collections.Generic.List<string>();
        csv.Add("phase,x_screen,y_screen,r,g,b,split_screen_x,x_app,y_app");
        try {
            for(int phase=0;phase<2;phase++){
                int edge=app.Left+(phase==0?app.Width*3/8:app.Width*5/8);
                instance.Invoke((Action)(() => { instance.split=edge; instance.Refresh(); }));
                DwmFlush(); Thread.Sleep(350);
                if(!HasExactForeground(handle,pid)||AppBounds(handle)!=app)return false;
                using(var frame=new Bitmap(area.Width,area.Height)){
                    using(var g=Graphics.FromImage(frame)){g.CopyFromScreen(area.Location,Point.Empty,area.Size);}
                    // Verify that a sharp synthetic reference is really visible above the app.
                    if(frame.GetPixel(2,0).R>30 || frame.GetPixel(frame.Width-3,0).R<225)return false;
                    frame.Save(prefix+"-"+phase+".png",ImageFormat.Png);
                    foreach(int y in new[]{-6,0,1,3,7,12,18,24,30,36,48,60}){
                        for(int x=-6;x<app.Width+6;x++){
                            var c=frame.GetPixel(x+6,y+6);
                            csv.Add(phase+","+(app.Left+x)+","+(app.Top+y)+","+c.R+","+c.G+","+c.B+","+edge+","+x+","+y);
                        }
                    }
                }
            }
            System.IO.File.WriteAllLines(prefix+".csv",csv.ToArray());
            return true;
        } finally { instance.Invoke((Action)(() => { instance.split=int.MinValue; instance.Refresh(); })); }
    }
    private static volatile bool available;
    [StructLayout(LayoutKind.Sequential)] private struct RECT { public int left, top, right, bottom; }
    [StructLayout(LayoutKind.Sequential)] private struct POINT { public int x, y; }
    [DllImport("user32.dll")] private static extern IntPtr WindowFromPoint(POINT point);
    [DllImport("user32.dll")] private static extern bool SetCursorPos(int x,int y);
    [DllImport("user32.dll")] private static extern bool GetCursorPos(out POINT point);
    [DllImport("user32.dll",CharSet=CharSet.Unicode)] private static extern int GetClassName(IntPtr window,System.Text.StringBuilder name,int capacity);
    [DllImport("user32.dll")] private static extern void mouse_event(uint flags,uint dx,uint dy,uint data,UIntPtr extraInfo);
    [DllImport("user32.dll")] private static extern void keybd_event(byte vk,byte scan,uint flags,UIntPtr extraInfo);
    [DllImport("user32.dll")] private static extern bool GetWindowRect(IntPtr window, out RECT r);
    [DllImport("user32.dll")] private static extern bool SetForegroundWindow(IntPtr window);
    [DllImport("user32.dll")] private static extern bool SetWindowPos(IntPtr h, IntPtr after, int x, int y, int cx, int cy, uint flags);
    [DllImport("user32.dll")] private static extern IntPtr GetForegroundWindow();
    [DllImport("user32.dll")] private static extern uint GetDpiForWindow(IntPtr handle);
    [DllImport("user32.dll",EntryPoint="GetClipboardSequenceNumber")] public static extern uint ClipboardSequence();
    [DllImport("user32.dll",EntryPoint="SystemParametersInfoW")] private static extern bool GetMotion(uint action,uint param,out int value,uint flags);
    [DllImport("user32.dll",EntryPoint="SystemParametersInfoW")] private static extern bool SetMotion(uint action,uint param,IntPtr value,uint flags);
    public static int ClientMotion() {
        int isOn; return GetMotion(0x1042,0,out isOn,0)?(isOn!=0?1:0):-1;
    }
    public static bool SetClientMotion(bool isOn) {
        // Broadcast in this disposable desktop only, without SPIF_UPDATEINIFILE.
        return SetMotion(0x1043,0,isOn?new IntPtr(1):IntPtr.Zero,2)&&ClientMotion()==(isOn?1:0);
    }
    [DllImport("user32.dll")] private static extern IntPtr GetAncestor(IntPtr window,uint flags);
    [DllImport("user32.dll")] private static extern uint GetWindowThreadProcessId(IntPtr window,out uint processId);
    [DllImport("user32.dll", EntryPoint="GetWindowLongPtrW")] private static extern IntPtr GetWindowLongPtr(IntPtr handle,int index);
    private sealed class DrawerFrame {
        public Bitmap Image;
        public long Milliseconds;
        public Rectangle Bounds;
    }
    [DllImport("user32.dll")] private static extern IntPtr GetTopWindow(IntPtr window);
    [DllImport("user32.dll")] private static extern IntPtr GetWindow(IntPtr window,uint command);
    private static bool NoOtherVisibleWindow(Rectangle area,IntPtr app,IntPtr backdrop) {
        // Conservative z-order exclusion also rejects foreign windows too
        // small to be detected by the regular synthetic hit-test grid.
        var win=GetTopWindow(IntPtr.Zero);
        for(int hops=0;win!=IntPtr.Zero && hops<512;hops++) {
            if(win==backdrop)return true;
            if(win!=app && IsWindowVisible(win) && AppBounds(win).IntersectsWith(area))return false;
            win=GetWindow(win,2); // GW_HWNDNEXT, lower in z order
        }
        return false;
    }
    private static void TryDrawerFrame(System.Collections.Generic.List<DrawerFrame> frames,IntPtr handle,int pid,IntPtr backdrop,Rectangle bounds,long time) {
        Bitmap image=null;
        try {
            var area=Rectangle.Inflate(bounds,6,6);
            if(backdrop==IntPtr.Zero || area.Width<100 || area.Height<60 || area.Width>1200 || area.Height>1000 ||
                !Screen.PrimaryScreen.WorkingArea.Contains(area) || !HasExactForeground(handle,pid) ||
                AppBounds(handle)!=bounds || !NoOtherVisibleWindow(area,handle,backdrop) || !OwnedCrop(area,handle,backdrop)) return;
            image=new Bitmap(area.Width,area.Height);
            using(var dc=Graphics.FromImage(image))dc.CopyFromScreen(area.Location,Point.Empty,area.Size);
            if(!HasExactForeground(handle,pid) || AppBounds(handle)!=bounds || !NoOtherVisibleWindow(area,handle,backdrop) || !OwnedCrop(area,handle,backdrop)) return;
            int w=image.Width,h=image.Height;
            if(!Known(image.GetPixel(0,0))||!Known(image.GetPixel(w-1,0))||!Known(image.GetPixel(0,h-1))||
                !Known(image.GetPixel(w-1,h-1))||Known(image.GetPixel(w/2,h/2))) return;
            frames.Add(new DrawerFrame{Image=image,Milliseconds=time,Bounds=bounds});
            image=null;
        } catch(Exception) {
            // Drawing is optional, unlike actual native size and UIA checks.
        } finally {if(image!=null)image.Dispose();}
    }
    public static int EnterAndSampleSize(IntPtr handle,int expectedProcess,string csvFile,string framePrefix) {
        return EnterAndSampleSize(handle,expectedProcess,csvFile,framePrefix,-1,-1);
    }
    public static int EnterAndSampleSize(IntPtr handle,int expectedProcess,string csvFile,string framePrefix,int clickX,int clickY) {
        if(!HasExactForeground(handle,expectedProcess))return 0;
        var bounds=AppBounds(handle);
        if(bounds.IsEmpty)return 0;
        var work=Screen.FromHandle(handle).WorkingArea;
        var sizes=new System.Collections.Generic.HashSet<int>();
        var rows=new System.Collections.Generic.List<string>();
        rows.Add("milliseconds,x,y,width,height");
        var frames=new System.Collections.Generic.List<DrawerFrame>();
        IntPtr backdrop=IntPtr.Zero;
        if(framePrefix!=null && framePrefix.Length!=0 && instance!=null && Ready.WaitOne(0) &&
            System.Environment.GetEnvironmentVariable("GITHUB_ACTIONS")=="true" &&
            System.Environment.GetEnvironmentVariable("RUNNER_ENVIRONMENT")=="github-hosted") {
            try {backdrop=(IntPtr)instance.Invoke((Func<IntPtr>)(()=>instance.Handle));} catch(Exception){}
        }
        if(backdrop!=IntPtr.Zero) {
            if(ParkOwnedPointer(handle,expectedProcess,backdrop,true))Thread.Sleep(90);
            TryDrawerFrame(frames,handle,expectedProcess,backdrop,bounds,-1);
        }
        bool precise=timeBeginPeriod(1)==0;
        try {
            if(!HasExactForeground(handle,expectedProcess))return 0;
            long nextFrame=20;
            var watch=System.Diagnostics.Stopwatch.StartNew();
            if(clickX>=0 && clickY>=0) {
                if(!ClickExact(handle,expectedProcess,clickX,clickY))return 0;
                if(backdrop!=IntPtr.Zero)ParkOwnedPointer(handle,expectedProcess,backdrop,true);
            } else {
                keybd_event(0x0d,0,0,UIntPtr.Zero);keybd_event(0x0d,0,2,UIntPtr.Zero);
            }
            do {
                if(!HasExactForeground(handle,expectedProcess))return 0;
                var r=AppBounds(handle);
                if(r.IsEmpty||!work.Contains(r))return 0;
                sizes.Add(r.Width);
                long elapsed=watch.ElapsedMilliseconds;
                rows.Add(elapsed+","+r.X+","+r.Y+","+r.Width+","+r.Height);
                if(backdrop!=IntPtr.Zero && elapsed>=nextFrame && elapsed<=350 && frames.Count<9) {
                    nextFrame=elapsed+40;
                    TryDrawerFrame(frames,handle,expectedProcess,backdrop,r,elapsed);
                }
                Thread.Sleep(8);
            } while(watch.ElapsedMilliseconds<460);
            System.IO.File.WriteAllLines(csvFile,rows.ToArray());
            if(backdrop!=IntPtr.Zero) {
                TryDrawerFrame(frames,handle,expectedProcess,backdrop,AppBounds(handle),watch.ElapsedMilliseconds);
                for(int k=0;k<frames.Count;k++) {
                    var f=frames[k]; var r=f.Bounds;
                    var time=f.Milliseconds<0?"before":f.Milliseconds.ToString("D3")+"ms";
                    var file=framePrefix+"-"+k.ToString("D2")+"-"+time+"-"+r.X+"_"+r.Y+"-"+r.Width+"x"+r.Height+".png";
                    try { f.Image.Save(file,ImageFormat.Png); }
                    catch(Exception) { try {System.IO.File.Delete(file);}catch(Exception){} }
                }
            }
            return sizes.Count;
        } finally {
            if(precise)timeEndPeriod(1);
            foreach(var frame in frames)frame.Image.Dispose();
        }
    }
    public static bool AlwaysOnTop(IntPtr handle) { return (GetWindowLongPtr(handle,-20).ToInt64()&8L)!=0; }
    public static uint WindowDpi(IntPtr handle) { return GetDpiForWindow(handle); }
    [DllImport("user32.dll")] public static extern bool IsWindowVisible(IntPtr handle);
    public static Rectangle AppBounds(IntPtr handle) {
        RECT r;
        return GetWindowRect(handle,out r)?Rectangle.FromLTRB(r.left,r.top,r.right,r.bottom):Rectangle.Empty;
    }
    public static bool HasExactForeground(IntPtr handle,int expectedProcess) {
        if(handle==IntPtr.Zero)return false;
        IntPtr foreground=GetForegroundWindow();
        if(foreground==IntPtr.Zero || GetAncestor(foreground,2)!=handle)return false;
        uint owner;
        GetWindowThreadProcessId(handle,out owner);
        return owner==(uint)expectedProcess;
    }
    public static bool ClickExact(IntPtr handle,int expectedProcess,int x,int y) {
        var p=new POINT { x=x, y=y };
        if(!HasExactForeground(handle,expectedProcess) || !AppBounds(handle).Contains(x,y) || !SetCursorPos(x,y))return false;
        var child=WindowFromPoint(p);
        if(child==IntPtr.Zero || GetAncestor(child,2)!=handle || !HasExactForeground(handle,expectedProcess))return false;
        mouse_event(0x0002,0,0,0,UIntPtr.Zero);
        mouse_event(0x0004,0,0,0,UIntPtr.Zero);
        return true;
    }
    public static bool MoveExact(IntPtr handle,int expectedProcess,int x,int y) {
        var p=new POINT { x=x, y=y };
        if(!HasExactForeground(handle,expectedProcess) || !AppBounds(handle).Contains(x,y))return false;
        var child=WindowFromPoint(p);
        if(child==IntPtr.Zero || GetAncestor(child,2)!=handle || !SetCursorPos(x,y))return false;
        return HasExactForeground(handle,expectedProcess) && TopWindowAt(x,y)==handle;
    }
    public static bool RightClickExact(IntPtr handle,int expectedProcess,int x,int y) {
        if(!MoveExact(handle,expectedProcess,x,y))return false;
        mouse_event(0x0008,0,0,0,UIntPtr.Zero);
        mouse_event(0x0010,0,0,0,UIntPtr.Zero);
        return true;
    }
    public static bool WheelExact(IntPtr handle,int expectedProcess,int x,int y) {
        if(!HasExactForeground(handle,expectedProcess) || !AppBounds(handle).Contains(x,y) || !SetCursorPos(x,y))return false;
        var child=WindowFromPoint(new POINT { x=x, y=y });
        if(child==IntPtr.Zero || GetAncestor(child,2)!=handle || !HasExactForeground(handle,expectedProcess))return false;
        mouse_event(0x0800,0,0,unchecked((uint)(-360)),UIntPtr.Zero);
        return true;
    }
    public static bool RecordExact(IntPtr handle,int expectedProcess,int x,int y,string prefix,bool escape) {
        return RecordExact(handle,expectedProcess,x,y,prefix,escape,46);
    }
    public static bool RecordExact(IntPtr handle,int expectedProcess,int x,int y,string prefix,bool escape,int sampleCount) {
        if(sampleCount<16||sampleCount>46||!HasExactForeground(handle,expectedProcess))return false;
        var area=AppBounds(handle);
        if(area.Width<100 || area.Height<80 || !Screen.PrimaryScreen.WorkingArea.Contains(area))return false;
        var frames=new System.Collections.Generic.List<Bitmap>();
        var times=new System.Collections.Generic.List<long>();
        var clock=new System.Diagnostics.Stopwatch();
        // Windows may otherwise round every short wait up to a 15.6 ms tick,
        // which together with GDI can skip most of the closing animation.
        // Balance the timer request even if the isolated capture is interrupted.
        bool preciseTimer=timeBeginPeriod(1)==0;
        try {
            for(int i=0;i<sampleCount;i++){
                if(!HasExactForeground(handle,expectedProcess)||AppBounds(handle)!=area)return false;
                if(i==1){
                    clock.Start();
                    if(escape){keybd_event(0x1b,0,0,UIntPtr.Zero);keybd_event(0x1b,0,2,UIntPtr.Zero);}
                    else if(!ClickExact(handle,expectedProcess,x,y)) return false;
                }
                var b=new Bitmap(area.Width,area.Height);
                frames.Add(b);times.Add(i==0?-1:clock.ElapsedMilliseconds);
                using(var g=Graphics.FromImage(b)){g.CopyFromScreen(area.Location,Point.Empty,area.Size);}
                int rest=(int)(i*11-clock.ElapsedMilliseconds);
                if(i>0 && rest>0)Thread.Sleep(rest);
            }
            for(int i=0;i<frames.Count;i++)frames[i].Save(prefix+"-"+i.ToString("D2")+".png",ImageFormat.Png);
            System.IO.File.WriteAllLines(prefix+".csv",times.ConvertAll(v=>v.ToString()).ToArray());
            return true;
        } finally {
            if(preciseTimer)timeEndPeriod(1);
            foreach(var b in frames)b.Dispose();
        }
    }
    public sealed class TransferMetric {
        public int SignalPixels, DistinctSteps;
        public long PeakGap;
    }
    public static TransferMetric TransitionMix(string prefix,int count,int x,int y,int w,int h) {
        string[] ts=System.IO.File.ReadAllLines(prefix+".csv");
        if(ts.Length!=count||count<3||x<0||y<0||w<2||h<2)return null;
        using(var start=new Bitmap(prefix+"-00.png"))
        using(var end=new Bitmap(prefix+"-"+(count-1).ToString("D2")+".png")){
            if(start.Size!=end.Size||x+w>start.Width||y+h>start.Height)return null;
            var points=new System.Collections.Generic.List<Point>();
            var from=new System.Collections.Generic.List<Color>();
            var to=new System.Collections.Generic.List<Color>();
            for(int j=y;j<y+h;j++)for(int i=x;i<x+w;i++){
                Color a=start.GetPixel(i,j),b=end.GetPixel(i,j);
                if(Math.Max(Math.Max(Math.Abs(b.R-a.R),Math.Abs(b.G-a.G)),Math.Abs(b.B-a.B))<36)continue;
                points.Add(new Point(i,j));from.Add(a);to.Add(b);
            }
            var result=new TransferMetric { SignalPixels=points.Count };
            if(points.Count<8)return result;
            var levels=new System.Collections.Generic.HashSet<int>();
            long prior=-1;
            for(int k=1;k<count-1;k++){
                long time;if(!long.TryParse(ts[k],out time))return null;
                if(prior>=0&&time<220)result.PeakGap=Math.Max(result.PeakGap,time-prior);
                prior=time;
                if(time>260)continue;
                using(var mid=new Bitmap(prefix+"-"+k.ToString("D2")+".png")){
                    if(mid.Size!=start.Size)return null;
                    double projection=0,power=0;
                    for(int i=0;i<points.Count;i++){
                        Color a=from[i],b=to[i],v=mid.GetPixel(points[i].X,points[i].Y);
                        int dr=b.R-a.R,dg=b.G-a.G,db=b.B-a.B;
                        projection+=dr*(v.R-a.R)+dg*(v.G-a.G)+db*(v.B-a.B);
                        power+=dr*dr+dg*dg+db*db;
                    }
                    double level=projection/power;
                    if(level>.10&&level<.90)levels.Add((int)Math.Floor(level*10));
                }
            }
            result.DistinctSteps=levels.Count;
            return result;
        }
    }
    public static bool FocusExact(IntPtr handle,int expectedProcess) {
        uint owner;
        if(handle==IntPtr.Zero || GetWindowThreadProcessId(handle,out owner)==0 || owner!=(uint)expectedProcess)return false;
        SetWindowPos(handle,IntPtr.Zero,0,0,0,0,0x13);
        SetForegroundWindow(handle);
        for(int i=0;i<10;i++){
            if(HasExactForeground(handle,expectedProcess))return true;
            Thread.Sleep(90);
        }
        return false;
    }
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
        if(split!=int.MinValue){
            e.Graphics.Clear(Color.FromArgb(16,16,16));
            int x=split-Left;
            using(var light=new SolidBrush(Color.FromArgb(240,240,240))) e.Graphics.FillRectangle(light,x,0,ClientSize.Width-x,ClientSize.Height);
            return;
        }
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
    private static string captureFailure = "not-attempted";
    public static string CaptureFailure() { return captureFailure; }
    private static IntPtr TopWindowAt(int x,int y) {
        var hit=WindowFromPoint(new POINT{x=x,y=y});
        return hit==IntPtr.Zero?IntPtr.Zero:GetAncestor(hit,2);
    }
    private static bool ParkOwnedPointer(IntPtr app,int expectedProcess,IntPtr backdrop,bool allowResize) {
        if(backdrop==IntPtr.Zero || !HasExactForeground(app,expectedProcess))return false;
        var window=AppBounds(app);
        if(window.IsEmpty)return false;
        var work=Screen.PrimaryScreen.WorkingArea;
        var near=Rectangle.Inflate(window,12,12);
        double scale=Math.Max(1.0,GetDpiForWindow(app)/96.0);
        int expansion=(int)Math.Ceiling(220*scale);
        // In motion mode stay outside even the possible horizontal growth
        // of the 232 -> 430 DIP window, independent of its animated height.
        foreach(int offset in new[]{18,34,68}) {
            int[] columns={work.Left+offset,work.Right-1-offset};
            if(Math.Abs(columns[0]-(window.Left+window.Width/2))<Math.Abs(columns[1]-(window.Left+window.Width/2)))
                Array.Reverse(columns);
            foreach(int x in columns) foreach(int y in new[]{work.Top+offset,work.Bottom-1-offset,work.Top+work.Height/2}) {
                if(!work.Contains(x,y) || near.Contains(x,y) ||
                   (allowResize && x>=window.Left-expansion && x<=window.Right+expansion) ||
                   TopWindowAt(x,y)!=backdrop || !HasExactForeground(app,expectedProcess)) continue;
                POINT actual;
                if(SetCursorPos(x,y)&&GetCursorPos(out actual)&&actual.x==x&&actual.y==y&&TopWindowAt(x,y)==backdrop)
                    return true;
            }
        }
        return false;
    }
    private static string OwnerCategory(IntPtr owner,IntPtr app,IntPtr backdrop) {
        if(owner==IntPtr.Zero)return "none";
        if(owner==app)return "app";
        if(owner==backdrop)return "fixture";
        // Never log arbitrary window classes, titles, owner IDs, or paths.
        var name=new System.Text.StringBuilder(96);
        if(GetClassName(owner,name,name.Capacity)==0)return "other";
        var kind=name.ToString();
        if(kind.Equals("tooltips_class32",StringComparison.OrdinalIgnoreCase))return "tooltip";
        if(kind.StartsWith("Chrome_WidgetWin_",StringComparison.Ordinal))return "chrome-like";
        if(kind=="#32768")return "menu";
        if(kind=="Shell_TrayWnd"||kind=="Shell_SecondaryTrayWnd")return "taskbar";
        return "other";
    }
    private static string CropOwnershipFailure(Rectangle area,IntPtr app,IntPtr backdrop) {
        // The exterior samples must be the actual synthetic window, not
        // an obscuring window that happens to use a similar pixel color.
        foreach(int x in new[]{area.Left,area.Right-1}) foreach(int y in new[]{area.Top,area.Bottom-1}) {
            var corner=TopWindowAt(x,y);
            if(corner!=backdrop)return "corner-"+OwnerCategory(corner,app,backdrop);
        }
        var center=TopWindowAt(area.Left+area.Width/2,area.Top+area.Height/2);
        if(center!=app)return "center-"+OwnerCategory(center,app,backdrop);
        for(int y=area.Top;y<area.Bottom;y+=16) for(int x=area.Left;x<area.Right;x+=16) {
            var owner=TopWindowAt(x,y);
            if(owner!=app && owner!=backdrop)return "grid-"+OwnerCategory(owner,app,backdrop);
        }
        return null;
    }
    private static bool OwnedCrop(Rectangle area,IntPtr app,IntPtr backdrop) {
        return CropOwnershipFailure(area,app,backdrop)==null;
    }
    public sealed class Ink {
        public double CenterX, CenterY;
        public int Pixels, Width, Groups;
    }
    private static int Luma(Color c) { return (54*c.R+183*c.G+19*c.B)/256; }
    public static Ink ReadInk(string png, Rectangle app,double l,double t,double r,double b,double scale,bool accent) {
        // The screenshots use an exact six physical pixel margin. Do not
        // silently inspect unrelated pixels or a frame from another window size.
        using(var image=new Bitmap(png)) {
            if(image.Width!=app.Width+12||image.Height!=app.Height+12||scale<=0)return null;
            int x0=(int)Math.Ceiling(l-app.Left+6+Math.Min(accent?12:5,(r-l)/scale*.23)*scale);
            int x1=(int)Math.Floor(r-app.Left+6-Math.Min(accent?12:5,(r-l)/scale*.23)*scale);
            int y0=(int)Math.Ceiling(t-app.Top+6+Math.Min(accent?10:5,(b-t)/scale*.23)*scale);
            int y1=(int)Math.Floor(b-app.Top+6-Math.Min(accent?10:5,(b-t)/scale*.23)*scale);
            if(x0<6||y0<6||x1>image.Width-6||y1>image.Height-6||x1<=x0||y1<=y0)return null;
            var levels=new int[256];
            for(int y=y0;y<y1;y++) for(int x=x0;x<x1;x++) levels[Luma(image.GetPixel(x,y))]++;
            int sky=0,n=0,half=(x1-x0)*(y1-y0)/2;
            for(;sky<255;sky++){n+=levels[sky];if(n>half)break;}
            int loX=x1,hiX=x0,loY=y1,hiY=y0,pixels=0;
            bool[] columns=new bool[x1-x0];
            for(int y=y0;y<y1;y++) for(int x=x0;x<x1;x++) {
                var c=image.GetPixel(x,y);
                bool include=accent?(c.B-c.G>=29&&c.B-c.R>=17&&Math.Abs(Luma(c)-sky)>=22):Math.Abs(Luma(c)-sky)>=35;
                if(!include)continue;
                pixels++;columns[x-x0]=true;
                loX=Math.Min(loX,x);hiX=Math.Max(hiX,x);loY=Math.Min(loY,y);hiY=Math.Max(hiY,y);
            }
            if(pixels==0)return new Ink();
            int groups=0;bool prev=false;
            foreach(bool column in columns){if(column&&!prev)groups++;prev=column;}
            return new Ink { CenterX=(loX+hiX+1)/2.0+app.Left-6, CenterY=(loY+hiY+1)/2.0+app.Top-6,
                Pixels=pixels,Width=hiX-loX+1,Groups=groups };
        }
    }
    public static bool WriteWindow(IntPtr handle,int expectedProcess,string file) {
        return WriteWindow(handle,expectedProcess,file,true);
    }
    public static bool WriteWindow(IntPtr handle,int expectedProcess,string file,bool parkPointer) {
        captureFailure="synthetic-backdrop-unavailable";
        if(instance==null || !Ready.WaitOne(0) || instance.IsDisposed) return false;
        IntPtr backdrop;
        try { backdrop=(IntPtr)instance.Invoke((Func<IntPtr>)(()=>instance.Handle)); }
        catch(InvalidOperationException) { return false; }
        captureFailure="expected-pid-not-foreground";
        if(!FocusExact(handle,expectedProcess)) return false;
        bool parked=parkPointer&&ParkOwnedPointer(handle,expectedProcess,backdrop,false);
        // Tray restore can trigger an asynchronous 232->430 DIP animation.
        // Do not cache its old origin/extent before the compositor settles.
        Thread.Sleep(230);
        Rectangle previous=Rectangle.Empty;
        int unchanged=0;
        for(int attempt=0;attempt<22;attempt++) {
            if(attempt!=0) Thread.Sleep(65);
            if(!HasExactForeground(handle,expectedProcess)) {
                captureFailure="expected-pid-not-foreground"; return false;
            }
            if(!IsWindowVisible(handle)) { captureFailure="app-not-visible"; continue; }
            var bounds=AppBounds(handle);
            unchanged=bounds==previous?unchanged+1:0;
            previous=bounds;
            if(unchanged<2) { captureFailure="app-bounds-not-settled"; continue; }
            var area=Rectangle.Inflate(bounds,6,6);
            if(bounds.IsEmpty || area.Width<100 || area.Height<60 || !Screen.PrimaryScreen.WorkingArea.Contains(area)) {
                captureFailure="crop-outside-synthetic-work-area"; continue;
            }
            DwmFlush();
            if(AppBounds(handle)!=bounds) { unchanged=0;captureFailure="app-bounds-changed-before-capture";continue; }
            var ownership=CropOwnershipFailure(area,handle,backdrop);
            if(ownership!=null) {
                captureFailure="crop-not-owned:"+ownership+(parked?":pointer-parked":":pointer-unmoved");continue;
            }
            using(var bitmap=new Bitmap(area.Width,area.Height))
            using(var g=Graphics.FromImage(bitmap)){
                try{g.CopyFromScreen(area.Location,Point.Empty,area.Size);}
                catch(System.ComponentModel.Win32Exception){captureFailure="screen-copy-failed";continue;}
                if(!HasExactForeground(handle,expectedProcess) || AppBounds(handle)!=bounds || !OwnedCrop(area,handle,backdrop)) {
                    unchanged=0;captureFailure="crop-changed-during-capture";continue;
                }
                // Retain the original exact color-palette assertions.
                int w=bitmap.Width,h=bitmap.Height;
                if(!Known(bitmap.GetPixel(0,0))||!Known(bitmap.GetPixel(w-1,0))
                    ||!Known(bitmap.GetPixel(0,h-1))||!Known(bitmap.GetPixel(w-1,h-1))
                    ||Known(bitmap.GetPixel(w/2,h/2))) {
                    captureFailure="corner-palette-or-app-center-did-not-match";continue;
                }
                bitmap.Save(file,ImageFormat.Png);
                captureFailure="none";
                return true;
            }
        }
        return false;
    }
}
'@
}

try {
    foreach($p in @($portable,$local,$view)) { $null = New-Item -ItemType Directory -Force -Path $p }
    Expand-Archive -LiteralPath $zip -DestinationPath $portable -Force
    if ($Desktop) {
        $hasBackdrop = [MdlQaBackdrop]::Start()
        $originalMotion = [MdlQaBackdrop]::ClientMotion()
        if ($originalMotion -eq 0) {
            $restoreClientMotion = $false
            if (![MdlQaBackdrop]::SetClientMotion($true)) {
                Write-Warning 'Runner could not temporarily enable client-area animations; any stationary frames are not motion evidence.'
            }
        }
        Write-Host "Synthetic desktop animation setting: original=$originalMotion; sampled=$([MdlQaBackdrop]::ClientMotion())."
    }
    $exe = Join-Path $portable 'MinioDropLink.exe'
    # Use Chromium's OS-selected port; never take an address from a target description.
    $launch = [Diagnostics.ProcessStartInfo]::new($exe)
    $launch.UseShellExecute = $false
    $launch.WorkingDirectory = $portable
    if ($HistoryFixture) {
        # Keep the same disposable, Windows-tested WebView ancestry as the
        # ordinary first-run test. Only copy the nine encrypted history files
        # written by the separate fixture process, never any settings or secret.
        $from = Join-Path $temporaryRoot 'mdl-history-appdata-v1\MinioDropLink\history-v1'
        $sealed = @(Get-ChildItem -LiteralPath $from -File -ErrorAction Stop | Where-Object {
            $_.Name -match '^[0-9a-f]{32}\.dat$' -and !($_.Attributes -band [IO.FileAttributes]::ReparsePoint)
        })
        if ($sealed.Count -ne 9) { throw 'Expected exactly nine disposable encrypted history records.' }
        $to = New-Item -ItemType Directory -Path (Join-Path $local 'MinioDropLink\history-v1') -Force
        foreach ($item in $sealed) { Copy-Item -LiteralPath $item.FullName -Destination $to.FullName }
    }
    $launch.EnvironmentVariables.Remove('MINIODROPLINK_GLASS_PROBE')
    $launch.EnvironmentVariables['LOCALAPPDATA'] = $local
    $launch.EnvironmentVariables['WEBVIEW2_USER_DATA_FOLDER'] = $view
    if ($HistoryOnly) {
        $launch.EnvironmentVariables.Remove('WEBVIEW2_ADDITIONAL_BROWSER_ARGUMENTS')
    } else {
        $launch.EnvironmentVariables['WEBVIEW2_ADDITIONAL_BROWSER_ARGUMENTS'] = '--remote-debugging-port=0 --remote-debugging-address=127.0.0.1'
    }
    foreach ($key in @('WEBVIEW2_PIPE_FOR_SCRIPT_DEBUGGER','WEBVIEW2_WAIT_FOR_SCRIPT_DEBUGGER','MINIODROPLINK_UPGRADE_QA')) {
        $launch.EnvironmentVariables.Remove($key)
    }
    if ($GlassProbe -and $GlassMode -eq 'preview') {
        $launch.Arguments = '--test-window-glass'
    } elseif ($GlassProbe) {
        $launch.EnvironmentVariables['MINIODROPLINK_UPGRADE_QA'] = '1'
        $launch.EnvironmentVariables['MINIODROPLINK_GLASS_PROBE'] = $GlassMode
    }
    if (!$HistoryOnly) {
        Add-Type -AssemblyName System.Net.Http
        $handler = [Net.Http.HttpClientHandler]::new()
        $handler.UseProxy = $false
        $handler.AllowAutoRedirect = $false
        $http = [Net.Http.HttpClient]::new($handler,$true)
        $http.Timeout = [TimeSpan]::FromMilliseconds(1000)
        $http.MaxResponseContentBufferSize = 1048576
    }
    $process = [Diagnostics.Process]::Start($launch)
    if ($HistoryOnly) {
        if (!$hasBackdrop) { throw 'History-only native capture requires the disposable synthetic backdrop.' }
        Add-Type -AssemblyName UIAutomationClient,UIAutomationTypes
        $script:nativeQaWindow = Wait-NativeUI {
            $process.Refresh()
            $h=$process.MainWindowHandle
            if ($h -ne [IntPtr]::Zero -and [MdlQaBackdrop]::IsWindowVisible($h)) { $h }
        } 'native top-level HWND from the exact launched package' 90
        if (![MdlQaBackdrop]::FocusExact($script:nativeQaWindow,$process.Id)) {
            throw 'History-only native capture could not foreground the exact app HWND.'
        }
        try { Verify-HistoryNativePointer } catch {
            $failure=$_
            try { Capture-VerifiedDesktop '09-history-diagnostic-native' } catch {}
            throw $failure
        }
        return
    }
    $page = $null
    $selectedAddress = $null
    $clock = [Diagnostics.Stopwatch]::StartNew()
    $hadWindow = $false
    while ($clock.Elapsed.TotalSeconds -lt 40) {
        if ($process.HasExited) { throw "The portable app exited before its WebView2 entry point ($($process.ExitCode))." }
        $process.Refresh()
        $hadWindow = $hadWindow -or ($process.MainWindowHandle -ne [IntPtr]::Zero)
        $port = Read-ActiveDevToolsPort
        if ($port) {
            $releaseCheck.port = $port
            $listeners = @(Get-NetTCPConnection -State Listen -LocalPort $port -ErrorAction SilentlyContinue)
            $releaseCheck.ipv4 = @($listeners | Where-Object LocalAddress -eq '127.0.0.1').Count
            $releaseCheck.ipv6 = @($listeners | Where-Object LocalAddress -eq '::1').Count
            $releaseCheck.otherAddress = @($listeners | Where-Object LocalAddress -NotIn @('127.0.0.1','::1')).Count
            if ($releaseCheck.otherAddress) { throw 'Refusing to attach: the QA debug listener is not loopback-only.' }
            if ($listeners.Count) {
                $unknown = @($listeners | Where-Object { !(Is-QAListenerOwner $_.OwningProcess $process.Id) })
                $releaseCheck.ownerVerified = !$unknown.Count
                if (!$releaseCheck.ownerVerified) { throw 'Refusing to attach: could not verify the QA listener belongs to the disposable app.' }
                foreach ($address in @('127.0.0.1','::1')) {
                    if (!@($listeners | Where-Object LocalAddress -eq $address).Count) { continue }
                    $authority = if ($address -eq '::1') { "[$address]:$port" } else { "$($address):$port" }
                    $origin = "http://$authority"
                    if (!$releaseCheck.versionHttp) { $null = Get-DevToolsResponse $origin 'json/version' 'versionHttp' }
                    $entries = Get-DevToolsResponse $origin 'json/list' 'listHttp'
                    $releaseCheck.targets = @($entries | Where-Object { $null -ne $_ }).Count
                    foreach ($entry in $entries) {
                        if (Is-QAPage $entry) { $page = $entry; $selectedAddress = $authority; break }
                    }
                    if ($page) { break }
                }
            }
        }
        if ($page) { break }
        Start-Sleep -Milliseconds 250
    }
    $releaseCheck.hwnd = $hadWindow
    $releaseCheck.appTarget = ($null -ne $page)
    $who = [Security.Principal.WindowsPrincipal]::new([Security.Principal.WindowsIdentity]::GetCurrent())
    $releaseCheck['elevated'] = $who.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
    $releaseCheck['webview2'] = Runtime-Version
    Write-Output ('WebView2 loopback discovery: ' + ($releaseCheck | ConvertTo-Json -Compress))
    if (!$page -or $Desktop) {
        # Keep the native suite and motion captures authoritative even if a future runner permits CDP.
        Capture-VerifiedDesktop '00-native-window-before-uia'
        Add-Type -AssemblyName System.Security
        Verify-NativeQA
        if ($GlassProbe) { return }
        $aboutFailure = $null
        try { Verify-NativeAbout } catch {
            $aboutFailure = $_
            Capture-VerifiedDesktop '07-about-diagnostic'
            $closeLabel = Native-Label @(0x5173,0x95ed,0x5173,0x4e8e)
            $closeAbout = Find-NativeUI $closeLabel ([Windows.Automation.ControlType]::Button)
            if ($closeAbout) { Click-ExactNativeControl $closeAbout 'About close control' }
        }
        $pinFailure = $null
        try { Verify-NativePin } catch {
            $pinFailure = $_
            Capture-VerifiedDesktop '08-pin-diagnostic-native'
        }
        $historyFailure = $null
        try { Verify-NativeHistory } catch {
            $historyFailure = $_
            # Another acceptance check may fail next. Keep this first failure
            # in the log rather than letting it be masked by the later throw.
            Write-Warning "Native history failed: $($historyFailure.Exception.Message)"
            Capture-VerifiedDesktop '09-history-diagnostic-native'
        }
        # Same-tree Explorer regressions were covered by their separate packaged
        # Windows job. The transient candidate focuses on the changed views.
        if (!$FocusedPolish) { Verify-PackagedExplorerHandoff }
        if ($historyFailure) { throw $historyFailure }
        if ($pinFailure) { throw $pinFailure }
        if ($aboutFailure) { throw $aboutFailure }
        if ($Desktop) { Verify-NativeTemplateManager }
        return
    }
    $endpoint = $null
    if (![Uri]::TryCreate((Property $page 'webSocketDebuggerUrl'),[UriKind]::Absolute,[ref]$endpoint) -or
        $endpoint.Scheme -ne 'ws' -or $endpoint.DnsSafeHost -notin @('localhost','127.0.0.1','::1','[::1]') -or
        $endpoint.Port -ne $releaseCheck.port -or $endpoint.UserInfo -or $endpoint.Query -or $endpoint.Fragment -or
        $endpoint.AbsolutePath -notmatch '^/devtools/page/[A-Za-z0-9_-]{1,128}$') { throw 'Unexpected debug websocket endpoint.' }
    # Force the already verified numeric loopback endpoint even if DevTools advertises localhost.
    $dest = [Uri]("ws://$selectedAddress" + $endpoint.AbsolutePath)
    $socket = [Net.WebSockets.ClientWebSocket]::new()
    $socket.Options.Proxy = [Net.GlobalProxySelection]::GetEmptyWebProxy()
    $cts = [Threading.CancellationTokenSource]::new(8000)
    try { $null = $socket.ConnectAsync($dest,$cts.Token).GetAwaiter().GetResult() } finally { $cts.Dispose() }

    Await-UI "!!document.querySelector('.empty .primary') && !document.querySelector('.drop')" 'clean first-run state'
    Capture-Web '01-first-run-webview'
    Capture-VerifiedDesktop '01-first-run-windows'


    $null = Evaluate "document.querySelector('.empty .primary').click(); true"
    Await-UI "!!document.querySelector('.settings input[name=upload][placeholder]') && document.querySelector('.settings h1')?.textContent===String.fromCodePoint(0x65b0,0x589e,0x6a21,0x677f)" 'first-run action opens the template editor directly'
    if (!(Evaluate "(()=>{const f=document.querySelector('.settings form');return !!f&&!f.querySelector('[name=expiry], [name=expiresIn]')&&!f.textContent.includes(String.fromCodePoint(0x8fc7,0x671f,0x7b56,0x7565));})()")) {
        throw 'The settings renderer exposed an expiry control.'
    }
    'PASS: actual WebView2 renders a setup example without filling the upload endpoint.'
    $null = Cdp 'Emulation.setDeviceMetricsOverride' @{width=418;height=430;deviceScaleFactor=1.5;mobile=$false}
    try {
        Await-UI "(()=>{const s=document.querySelector('.settings-scroll'),b=s?.querySelector('.primary');return !!b&&s.scrollHeight>s.clientHeight+20&&b.getBoundingClientRect().bottom>s.getBoundingClientRect().bottom;})()" 'short template viewport genuinely needs scrolling'
        $null = Evaluate "document.querySelector('.settings .primary').scrollIntoView({block:'end'}); true"
        Await-UI "(()=>{const s=document.querySelector('.settings-scroll').getBoundingClientRect(),b=document.querySelector('.settings .primary').getBoundingClientRect();return b.bottom<=s.bottom+1&&b.top>=s.top;})()" 'short viewport still scrolls to Save'
        Capture-Web '05-short-viewport-simulated-150-webview'
    } finally { $null = Cdp 'Emulation.clearDeviceMetricsOverride' }
    $null = Evaluate "document.querySelector('.settings-fixed-heading button').click(); true"
    Await-UI "!!document.querySelector('.template-manager')" 'template editor back to manager'
    $null = Evaluate "document.querySelector('.settings-fixed-heading button').click(); true"
    Await-UI "document.querySelectorAll('.template-settings-nav button').length===2 && !!document.querySelector('.settings-actions button')" 'settings landing shows category buttons and About'
    $null = Evaluate "Array.from(document.querySelectorAll('.template-settings-nav button')).find(b=>b.textContent.includes(String.fromCodePoint(0x901a,0x7528))).click(); true"
    Await-UI "document.querySelector('.settings h1')?.textContent===String.fromCodePoint(0x901a,0x7528) && document.querySelectorAll('.settings .choice').length===3 && !document.querySelector('.settings form')" 'General groups only close, appearance and startup'
    Select-Theme 'light'
    Capture-Web '02-settings-light-webview'
    Capture-VerifiedDesktop '02-settings-light-windows'

    $appearance = "document.querySelector('.settings button[aria-label='+JSON.stringify(String.fromCodePoint(0x5916,0x89c2))+']')"
    $null = Evaluate "$appearance.focus(); true"
    Tap-Key 'ArrowDown' 'ArrowDown' 40
    Await-UI "(()=>{const p=document.querySelector('[role=listbox][data-state=open][data-positioned=true]');return !!p&&document.activeElement===p&&p.querySelectorAll('[role=option]').length===3;})()" 'keyboard focus on the open appearance listbox'
    if (!(Evaluate "(()=>{let a=$appearance.getBoundingClientRect(),p=document.querySelector('[role=listbox]').getBoundingClientRect();return Math.abs(a.left-p.left)<=2&&Math.abs(a.width-p.width)<=2&&p.top>=0&&p.bottom<=innerHeight+1;})()")) { throw 'The theme popup did not align to its field or stay in the viewport.' }
    Capture-Web '03-theme-picker-light-webview'
    Tap-Key 'Escape' 'Escape' 27
    Await-UI "!document.querySelector('[role=listbox]') && !!document.querySelector('.settings') && document.activeElement===$appearance" 'Escape returns focus to the picker without closing General'
    Select-Theme 'dark'
    Capture-Web '04-settings-dark-webview'
    Capture-VerifiedDesktop '04-settings-dark-windows'

    $null = Evaluate "document.querySelector('.settings-fixed-heading button').click(); true"
    Await-UI "document.querySelectorAll('.template-settings-nav button').length===2 && !!document.querySelector('.settings-actions button')" 'General returns to the category landing'
    "PASS: actual portable Tauri/WebView2 first-run editor, category navigation, light/dark General, keyboard/focus and popup alignment, simulated 1.5 device scale and short editor viewport."
    'LIMIT: the browser-only branch does not prove desktop template ordering, visible Explorer selection or native mixed-monitor DPI. Desktop screenshots, when included, are CI compositor captures over a synthetic background.'
} finally {
    if ($socket) { $socket.Dispose() }
    if ($http) { $http.Dispose() }
    if ($process) {
        if (!$process.HasExited) {
            Stop-Process -Id $process.Id -Force -ErrorAction SilentlyContinue
            $null = $process.WaitForExit(8000)
        }
        $process.Dispose()
    }
    if ($Desktop) {
        if ($null -ne $restoreClientMotion -and ![MdlQaBackdrop]::SetClientMotion($restoreClientMotion)) {
            Write-Warning 'Could not restore the disposable runner session motion preference.'
        }
        [MdlQaBackdrop]::StopBackdrop()
    }
    if (Test-Path -LiteralPath $run) {
        # A terminated WebView2 child can retain its own isolated profile briefly.
        Remove-Item -LiteralPath $run -Recurse -Force -ErrorAction SilentlyContinue
    }
}
 -or $env:MDL_CONN_UPLOAD -eq $env:MDL_CONN_DOWNLOAD)) {
    throw 'Connection-only requires GitHub-hosted Windows, desktop mode and isolated loopback fixtures.'
}
# Verify the fixed native route without opening a browser or contacting GitHub.
$repoRoot = Split-Path -Parent $PSScriptRoot
. (Join-Path $PSScriptRoot 'test-tauri-outline.ps1')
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
$restoreClientMotion = $null
$script:sequence = 0
$script:qaBrandOffsetDip = $null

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
    # Appearance is now a General setting, not part of the template form.
    $null = Evaluate "document.querySelector('.settings button[aria-label='+JSON.stringify(String.fromCodePoint(0x5916,0x89c2))+']').focus(); true"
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
    if ([MdlQaBackdrop]::WriteWindow($process.MainWindowHandle,$process.Id,$path)) {
        Write-Output "Captured desktop compositor output over the synthetic backdrop: $name."
    } else { Write-Output "LIMIT: compositor/foreground verification unavailable for $name (reason: $([MdlQaBackdrop]::CaptureFailure())); only WebView2 pixels are included." }
}

$http = $null
$releaseCheck = [ordered]@{ hwnd=$false; portFile=$false; port=0; ipv4=0; ipv6=0; otherAddress=0; ownerVerified=$false; versionHttp=0; listHttp=0; targets=0; appTarget=$false; lastError='none' }
$other = @([Diagnostics.Process]::GetProcessesByName('MinioDropLink'))
foreach ($p in $other) { $p.Dispose() }
if ($other.Count) { throw 'Another MinioDropLink instance is running; the QA script will not inspect it.' }

function Read-ActiveDevToolsPort {
    # Microsoft/vscode-js-debug uses this path for a disposable WebView2 profile.
    foreach ($file in @((Join-Path $view 'EBWebView\DevToolsActivePort'),(Join-Path $view 'DevToolsActivePort'))) {
        $meta = Get-Item -LiteralPath $file -ErrorAction SilentlyContinue
        if (!$meta -or $meta.PSIsContainer -or $meta.Length -gt 256 -or
            ($meta.Attributes -band [IO.FileAttributes]::ReparsePoint)) { continue }
        $releaseCheck.portFile = $true
        $n = 0
        $line = Get-Content -LiteralPath $file -TotalCount 1 -ErrorAction SilentlyContinue
        if ($line -match '^[0-9]{1,5}$' -and [int]::TryParse($line,[ref]$n) -and $n -ge 1024 -and $n -le 65535) {
            return $n
        }
    }
    return 0
}
function Is-QAListenerOwner([int]$owner,[int]$appId) {
    # Query only the candidate listener process and its parent chain in this disposable runner.
    # Not a single command line, user identity or profile path is written into the diagnostic.
    if ($owner -eq $appId) { return $true }
    $row = Get-CimInstance -ClassName Win32_Process -Filter "ProcessId = $owner" -Property @('ProcessId','ParentProcessId','Name','CommandLine') -ErrorAction SilentlyContinue
    if (!$row -or $row.Name -ine 'msedgewebview2.exe') { return $false }
    if ($row.CommandLine -and $row.CommandLine.IndexOf($view,[StringComparison]::OrdinalIgnoreCase) -ge 0) { return $true }
    $parent = [int]$row.ParentProcessId
    for ($j=0;$j -lt 6 -and $parent -gt 0;$j++) {
        if ($parent -eq $appId) { return $true }
        $ancestor = Get-CimInstance -ClassName Win32_Process -Filter "ProcessId = $parent" -Property @('ParentProcessId') -ErrorAction SilentlyContinue
        if (!$ancestor) { break }
        $parent = [int]$ancestor.ParentProcessId
    }
    return $false
}
function Get-DevToolsResponse([string]$origin,[string]$resource,[string]$statusKey) {
    $response = $null
    try {
        $response = $http.GetAsync("$origin/$resource").GetAwaiter().GetResult()
        $releaseCheck[$statusKey] = [int]$response.StatusCode
        if (!$response.IsSuccessStatusCode) { return $null }
        if ($response.Content.Headers.ContentLength -gt 1048576) { throw 'Debug discovery response larger than QA limit.' }
        $raw = $response.Content.ReadAsStringAsync().GetAwaiter().GetResult()
        if ($raw.Length -gt 1048576) { throw 'Debug discovery response larger than QA limit.' }
        return ConvertFrom-Json -InputObject $raw
    } catch {
        # Only a type, never HTTP bodies, page URLs, websocket IDs or exception text.
        $releaseCheck.lastError = $_.Exception.GetBaseException().GetType().Name
        return $null
    } finally { if ($response) { $response.Dispose() } }
}
function Is-QAPage($item) {
    $kind = Property $item 'type'
    if ($kind -notin @('page','webview')) { return $false }
    $u = $null
    if (![Uri]::TryCreate((Property $item 'url'),[UriKind]::Absolute,[ref]$u)) { return $false }
    return ($u.IsDefaultPort -and !$u.UserInfo -and !$u.Query -and !$u.Fragment -and $u.AbsolutePath -in @('/','/index.html') -and
        (($u.Scheme -in @('http','https') -and $u.Host -eq 'tauri.localhost') -or
         ($u.Scheme -eq 'tauri' -and $u.Host -eq 'localhost')))
}
function Runtime-Version {
    $edge = 'Microsoft\EdgeUpdate\Clients\{F3017226-FE2A-4295-8BDF-00C3A9A7E4C5}'
    foreach ($reg in @("HKCU:\SOFTWARE\$edge","HKLM:\SOFTWARE\WOW6432Node\$edge","HKLM:\SOFTWARE\$edge")) {
        $o = Get-ItemProperty -LiteralPath $reg -Name pv -ErrorAction SilentlyContinue
        $v = Property $o 'pv'
        if ($v -match '^[0-9]+(\.[0-9]+){3}$') { return $v }
    }
    return 'unknown'
}
function Native-Label([int[]]$points) { return (-join ([char[]]$points)) }
function Wait-NativeUI([scriptblock]$probe,[string]$description,[int]$Attempts=35) {
    $last = 'none'
    for ($attempt=0;$attempt -lt $Attempts;$attempt++) {
        if ($process.HasExited) { throw "The portable app exited while awaiting $description." }
        try { $observed = & $probe; if ($observed) { return $observed } }
        catch { $last = $_.Exception.GetBaseException().GetType().Name }
        Start-Sleep -Milliseconds 150
    }
    throw "Native UIA did not reach $description (last interop error: $last)."
}
function Find-NativeUI([string]$label,$type,[switch]$Focusable,$within=$null) {
    $root = $within
    if (!$root) { $root = [Windows.Automation.AutomationElement]::FromHandle($script:nativeQaWindow) }
    if (!$root) { return $null }
    $conditions = @([Windows.Automation.PropertyCondition]::new([Windows.Automation.AutomationElement]::NameProperty,$label))
    if ($type) { $conditions += [Windows.Automation.PropertyCondition]::new([Windows.Automation.AutomationElement]::ControlTypeProperty,$type) }
    if ($Focusable) {
        $conditions += [Windows.Automation.PropertyCondition]::new([Windows.Automation.AutomationElement]::IsKeyboardFocusableProperty,$true)
    }
    $condition = if ($conditions.Count -eq 1) { $conditions[0] } else {
        [Windows.Automation.AndCondition]::new([Windows.Automation.Condition[]]$conditions)
    }
    return $root.FindFirst([Windows.Automation.TreeScope]::Descendants,$condition)
}
function Is-NativeFocus($element) {
    $current = [Windows.Automation.AutomationElement]::FocusedElement
    return ($null -ne $element -and $null -ne $current -and [Windows.Automation.Automation]::Compare($element,$current))
}
function Optional-ScrollNative($element) {
    $pattern = $null
    if ($element.TryGetCurrentPattern([Windows.Automation.ScrollItemPattern]::Pattern,[ref]$pattern)) { $pattern.ScrollIntoView() }
}
function Send-NativeKey([string]$key,[switch]$QuietValue) {
    if ($process.HasExited -or ![MdlQaBackdrop]::HasExactForeground($script:nativeQaWindow,$process.Id)) {
        if ($QuietValue) { throw 'Refusing to send protected QA text outside the exact launched test HWND.' }
        throw "Refusing to send key $key because the exact launched test HWND is not foreground."
    }
    try {
        [Windows.Forms.SendKeys]::SendWait($key)
    } catch {
        if ($QuietValue) { throw 'Could not enter protected QA text in the owned test window.' }
        throw
    }
}
function Click-ExactNativeControl($control,[string]$description) {
    if (!(Is-NativeVisibleRect $control) -or ![MdlQaBackdrop]::FocusExact($script:nativeQaWindow,$process.Id)) {
        throw "The exact $description is not safe to click."
    }
    $bounds = $control.Current.BoundingRectangle
    if (![MdlQaBackdrop]::ClickExact($script:nativeQaWindow,$process.Id,[int]($bounds.Left+$bounds.Width/2),[int]($bounds.Top+$bounds.Height/2))) {
        throw "No click was sent outside the owned window for $description."
    }
}
function Native-Frame([string]$name) {
    if ($process.HasExited -or ![MdlQaBackdrop]::HasExactForeground($script:nativeQaWindow,$process.Id)) {
        throw 'Cannot capture a native QA frame without the exact test HWND in foreground.'
    }
    if (![MdlQaBackdrop]::WriteWindow($script:nativeQaWindow,$process.Id,(Join-Path $out "$name.png"))) {
        throw "Native capture $name did not verify the synthetic compositor backdrop (reason: $([MdlQaBackdrop]::CaptureFailure()))."
    }
    Write-Output "Captured verified Windows compositor frame: $name."
}
function Header-Lightness([string]$name) {
    $image = [Drawing.Bitmap]::new((Join-Path $out "$name.png"))
    try {
        $samples = @()
        for ($x=[int]($image.Width*0.48);$x -lt [int]($image.Width*0.65);$x+=3) {
            for ($y=19;$y -lt 35;$y+=3) {
                $c = $image.GetPixel($x,$y)
                $samples += (0.2126*$c.R + 0.7152*$c.G + 0.0722*$c.B)
            }
        }
        $median = ($samples | Sort-Object)[[int][Math]::Floor($samples.Count/2)]
        return [int][Math]::Round($median)
    } finally { $image.Dispose() }
}
function Is-NativeVisibleRect($element) {
    if (!$element -or $element.Current.IsOffscreen) { return $false }
    $r = $element.Current.BoundingRectangle
    $w = [MdlQaBackdrop]::AppBounds($script:nativeQaWindow)
    return (!$r.IsEmpty -and $r.Width -gt 2 -and $r.Height -gt 2 -and
        $r.Left -ge ($w.Left-2) -and $r.Right -le ($w.Right+2) -and $r.Top -ge ($w.Top-2) -and $r.Bottom -le ($w.Bottom+2))
}
function Current-ThemePicker { return Find-NativeUI $labelTheme ([Windows.Automation.ControlType]::List) }
function Current-ThemeTrigger { return Find-NativeUI $labelTheme ([Windows.Automation.ControlType]::Button) -Focusable }
function Current-UpdateButton { return Find-NativeUI $labelUpdate ([Windows.Automation.ControlType]::Button) }
function Current-AboutButton { return Find-NativeUI $labelAbout ([Windows.Automation.ControlType]::Button) }
function Open-NativeThemePicker([switch]$Record,[string]$Prefix="motion-open") {
    # After choosing General the heading takes focus. Open from the exact
    # visible button with native pointer input; exercise navigation inside the
    # real listbox separately via Home, arrows, Enter and Escape.
    try {
        if (!$Record) {
            $trigger = Wait-NativeUI {
                $control = Current-ThemeTrigger
                if (Is-NativeVisibleRect $control) { $control }
            } 'visible appearance button'
            Click-ExactNativeControl $trigger 'appearance button'
        } else {
            if ($process.HasExited -or ![MdlQaBackdrop]::FocusExact($script:nativeQaWindow,$process.Id)) {
                throw 'Could not foreground the owned test window for appearance motion.'
            }
            $trigger = Wait-NativeUI {
                $control = Current-ThemeTrigger
                if (Is-NativeVisibleRect $control) { $control }
            } 'visible appearance button for recording'
            $r = $trigger.Current.BoundingRectangle
            $x = [int][Math]::Floor($r.Left + $r.Width / 2)
            $y = [int][Math]::Floor($r.Top + $r.Height / 2)
            if (![MdlQaBackdrop]::RecordExact($script:nativeQaWindow,$process.Id,$x,$y,(Join-Path $out $Prefix),$false)) {
                throw 'Could not record appearance motion in the owned test window.'
            }
        }
        $menu = Wait-NativeUI { Current-ThemePicker } 'appearance listbox after verified pointer activation'
        $null = Wait-NativeUI {
            $observed = Current-ThemePicker
            if ($observed) {
                (Is-NativeFocus $observed) -or
                (Is-NativeFocus (Find-NativeUI $labelSystem $null -within $observed)) -or
                (Is-NativeFocus (Find-NativeUI $labelLight $null -within $observed)) -or
                (Is-NativeFocus (Find-NativeUI $labelDark $null -within $observed))
            }
        } 'native focus on the listbox or its active descendant'
        return (Current-ThemePicker)
    } catch {
        $failure = $_
        try { Capture-VerifiedDesktop "06-$Prefix-appearance-diagnostic" } catch {}
        throw $failure
    }
}
function Native-WidthMatches([int]$expectedDip) {
    $area = [MdlQaBackdrop]::AppBounds($script:nativeQaWindow)
    $dpi = [MdlQaBackdrop]::WindowDpi($script:nativeQaWindow)
    if ($area.IsEmpty -or $dpi -le 0) { return $false }
    $scale = $dpi / 96.0
    $work = [Windows.Forms.Screen]::FromHandle($script:nativeQaWindow).WorkingArea
    $targetPx = [Math]::Min([Math]::Round($expectedDip*$scale),$work.Width - 2*[Math]::Round(7*$scale))
    return ([Math]::Abs($area.Width-$targetPx) -le 2 -and $work.Contains($area))
}
function Native-SettingsBoundsMatch {
    if (!(Native-WidthMatches 430)) { return $false }
    $p=$script:nativeQaWindow
    $scale=[MdlQaBackdrop]::WindowDpi($p)/96.0
    if($scale -le 0){return $false}
    $work=[Windows.Forms.Screen]::FromHandle($p).WorkingArea
    $limit=[Math]::Max(1,$work.Height-2*[Math]::Round(7*$scale))
    $target=[Math]::Min([Math]::Ceiling(496*$scale),$limit)
    return ([Math]::Abs([MdlQaBackdrop]::AppBounds($p).Height-$target) -le 2)
}
function Wait-NativeFixedSettings([string]$Page) {
    $null=Wait-NativeUI { Native-SettingsBoundsMatch } "$Page matches the fixed 430 by 496 DIP Settings host (clamped to the work area)" 60
}
function Assert-NativeBrandEdge([string]$Frame) {
    # Brand is a decorative SVG, not an accessible element. Read the actual
    # lavender mark from the already verified app-owned compositor frame.
    $p=$script:nativeQaWindow
    $app=[MdlQaBackdrop]::AppBounds($p)
    $scale=[MdlQaBackdrop]::WindowDpi($p)/96.0
    if($app.IsEmpty -or $scale -le 0){throw "No native app bounds when measuring brand in $Frame."}
    $ink=[MdlQaBackdrop]::ReadInk((Join-Path $out "$Frame.png"),$app,
        $app.Left+2*$scale,$app.Top+3*$scale,$app.Left+54*$scale,$app.Top+56*$scale,$scale,$true)
    if(!$ink -or $ink.Pixels -lt 40 -or $ink.Width/$scale -lt 15 -or $ink.Width/$scale -gt 27){
        throw "Could not find the expected painted top-left brand in $Frame."
    }
    $left=($ink.CenterX-($ink.Width/2)-$app.Left)/$scale
    if($null -eq $script:qaBrandOffsetDip){$script:qaBrandOffsetDip=$left}
    if($left -lt 13 -or $left -gt 18 -or [Math]::Abs($left-$script:qaBrandOffsetDip) -gt 2){
        throw ('The painted top-left brand moved in {0}: edge={1:F2} DIP; original={2:F2} DIP.' -f $Frame,$left,$script:qaBrandOffsetDip)
    }
    Write-Host ('PASS: actual top-left brand in {0} starts {1:F2} DIP from the same native window edge (baseline {2:F2} DIP).' -f
        $Frame,$left,$script:qaBrandOffsetDip)
}
function Native-ClosedPicker {
    $closePreference = Native-Label @(0x5173,0x95ed,0x754c,0x9762,0x65f6)
    return (!(Current-ThemePicker) -and (Is-NativeFocus (Current-ThemeTrigger)) -and
        (Find-NativeUI $closePreference $null -Focusable) -and !(Current-AboutButton))
}
function Check-NativePickerGeometry($picker,[string]$themeName) {
    $trigger = Current-ThemeTrigger
    if (!(Is-NativeVisibleRect $trigger) -or !(Is-NativeVisibleRect $picker)) {
        throw "$themeName appearance trigger or listbox is outside the viewport."
    }
    $r = $trigger.Current.BoundingRectangle
    $p = $picker.Current.BoundingRectangle
    if ([Math]::Abs($r.Left-$p.Left) -gt 4 -or [Math]::Abs($r.Width-$p.Width) -gt 4) {
        throw "$themeName appearance menu did not match the trigger's horizontal bounds."
    }
    foreach ($label in @($labelSystem,$labelLight,$labelDark)) {
        if (!(Is-NativeVisibleRect (Find-NativeUI $label $null -within $picker))) {
            throw "One $themeName appearance option is outside the viewport."
        }
    }
    Write-Output "Verified aligned, fully in-viewport $themeName native listbox with three visible options."
}
function Verify-NativeQA {
    if (!$hasBackdrop) { throw 'Native UIA fallback requires the disposable QA compositor backdrop.' }
    $process.Refresh()
    $script:nativeQaWindow = $process.MainWindowHandle
    if (!$script:nativeQaWindow) { throw 'The real app has no top-level window for native QA.' }
    Add-Type -AssemblyName UIAutomationClient,UIAutomationTypes
    if (![MdlQaBackdrop]::FocusExact($script:nativeQaWindow,$process.Id)) {
        throw 'The exact test window could not be foregrounded; no keyboard input was sent.'
    }
    # Exact accessibility names, independent of Windows PowerShell 5.1 source codepage.
    $labelAdd = Native-Label @(0x6dfb,0x52a0,0x4e0a,0x4f20,0x6a21,0x677f)
    $labelDrop = Native-Label @(0x62d6,0x5165,0x6587,0x4ef6,0x6216,0x70b9,0x51fb,0x9009,0x62e9)
    $labelUpload = Native-Label @(0x4e0a,0x4f20,0x5730,0x5740)
    $labelUpdate = Native-Label @(0x67e5,0x770b,0x66f4,0x65b0)
    $labelAbout = Native-Label @(0x5173,0x4e8e)
    $labelProject = Native-Label @(0x9879,0x76ee,0x4e3b,0x9875)
    $labelTheme = Native-Label @(0x5916,0x89c2)
    $labelSystem = Native-Label @(0x8ddf,0x968f,0x7cfb,0x7edf)
    $labelLight = Native-Label @(0x6d45,0x8272)
    $labelDark = Native-Label @(0x6697,0x8272)
    $labelSave = Native-Label @(0x4fdd,0x5b58,0x6a21,0x677f)
    $add = Wait-NativeUI { Find-NativeUI $labelAdd ([Windows.Automation.ControlType]::Button) } 'first-run Add upload template button' 125
    if (!(Is-NativeVisibleRect $add) -or (Find-NativeUI $labelDrop ([Windows.Automation.ControlType]::Button))) {
        throw 'First run did not show the expected action or exposed a picker without a template.'
    }
    if ($GlassProbe) {
        if (![MdlQaBackdrop]::CaptureSplit($script:nativeQaWindow,$process.Id,(Join-Path $out "glass-$GlassMode-split"))) {
            throw "Glass $GlassMode diagnostic did not establish foreground, invariant bounds and bare reference."
        }
        Write-Output "Glass $GlassMode diagnostic: sampled actual Windows compositor against a moved synthetic split."
        return
    }
    $null = Wait-NativeUI { Native-WidthMatches 232 } 'first-run window settles at 232 DIP and fits its work area' 60
    Native-Frame '01-first-run-native'
    Assert-NativeBrandEdge '01-first-run-native'
    $homeProof = Test-TauriNativeOutline -Hwnd $script:nativeQaWindow -ProcessId $process.Id -OutputDirectory $out -Name 'first-run'
    if ([Math]::Abs($homeProof.Width / ($homeProof.Dpi/96.0) - 232) -gt 9) {
        throw 'Home did not use its expected compact native width.'
    }
    # Actual pointer on the fresh control in the exact process after outline
    # instrumentation moved the window. Do not rely on prior focus/send-key state.
    $add = Wait-NativeUI { Find-NativeUI $labelAdd ([Windows.Automation.ControlType]::Button) } 'fresh Add button after native compositor proof'
    if (!(Is-NativeVisibleRect $add) -or ![MdlQaBackdrop]::FocusExact($script:nativeQaWindow,$process.Id)) {
        throw 'The exact first-run template button was not safe to click.'
    }
    $bounds = $add.Current.BoundingRectangle
    if (![MdlQaBackdrop]::ClickExact($script:nativeQaWindow,$process.Id,[int]($bounds.Left+$bounds.Width/2),[int]($bounds.Top+$bounds.Height/2))) {
        throw 'No pointer click was sent outside the owned first-run window.'
    }
    try {
        $null = Wait-NativeUI { Find-NativeUI $labelUpload ([Windows.Automation.ControlType]::Edit) } 'first-run template editor' 60
    } catch {
        Capture-VerifiedDesktop '01-template-transition-diagnostic'
        throw
    }
    $labelBack = Native-Label @(0x8fd4,0x56de)
    $labelBackSettings = Native-Label @(0x8fd4,0x56de,0x8bbe,0x7f6e)
    $labelTemplates = Native-Label @(0x6a21,0x677f,0x7ba1,0x7406)
    $labelNew = Native-Label @(0x65b0,0x589e,0x6a21,0x677f)
    $labelGeneral = Native-Label @(0x901a,0x7528)
    $closePreference = Native-Label @(0x5173,0x95ed,0x754c,0x9762,0x65f6)
    $startupLabel = Native-Label @(0x767b,0x5f55,0x65f6,0x542f,0x52a8)
    if (!(Find-NativeUI $labelNew $null) -or
        (Current-ThemeTrigger) -or (Current-AboutButton)) {
        throw 'First-run add must directly open only the new template editor.'
    }
    Wait-NativeFixedSettings 'First-run template editor'
    $settingsProof = Test-TauriNativeOutline -Hwnd $script:nativeQaWindow -ProcessId $process.Id -OutputDirectory $out -Name 'settings'
    if ($settingsProof.Width -le $homeProof.Width + 100 -or [Math]::Abs($settingsProof.Width / ($settingsProof.Dpi/96.0) - 430) -gt 9) {
        throw 'Settings did not expand the native HWND to the expected working width.'
    }
    $shownPrefix=Native-Label @(0x663e,0x793a)
    $plainSuffix=Native-Label @(0x660e,0x6587)
    $editKind=[Windows.Automation.ControlType]::Edit
    $keyA=Wait-NativeUI { Find-NativeUI 'Access Key' $editKind -Focusable } 'masked Access Key input'
    $keyS=Wait-NativeUI { Find-NativeUI 'Secret Key' $editKind -Focusable } 'masked Secret Key input'
    if (!$keyA.Current.IsPassword -or !$keyS.Current.IsPassword) { throw 'Template keys were not both masked by default.' }
    $toggleLabel="$shownPrefix Access Key $plainSuffix"
    $keyToggle=Wait-NativeUI { Find-NativeUI $toggleLabel ([Windows.Automation.ControlType]::Button) -Focusable } 'Access Key reveal button'
    Click-ExactNativeControl $keyToggle 'reveal only Access Key in the empty synthetic editor'
    $null=Wait-NativeUI {
        $left=Find-NativeUI 'Access Key' $editKind -Focusable
        $right=Find-NativeUI 'Secret Key' $editKind -Focusable
        $left -and $right -and !$left.Current.IsPassword -and $right.Current.IsPassword
    } 'only Access Key is unmasked after clicking its reveal icon'
    Click-ExactNativeControl (Find-NativeUI $toggleLabel ([Windows.Automation.ControlType]::Button) -Focusable) 'return Access Key to masked state'
    $null=Wait-NativeUI {
        $left=Find-NativeUI 'Access Key' $editKind -Focusable
        $left -and $left.Current.IsPassword
    } 'Access Key is masked again'
    Write-Output 'PASS: actual packaged editor masks both keys and toggles one independently without entering or logging any credential.'
    $save = Wait-NativeUI { Find-NativeUI $labelSave ([Windows.Automation.ControlType]::Button) } 'Save template button'
    Optional-ScrollNative $save
    $save.SetFocus()
    $null = Wait-NativeUI {
        (Is-NativeFocus (Find-NativeUI $labelSave ([Windows.Automation.ControlType]::Button))) -and
        (Is-NativeVisibleRect (Find-NativeUI $labelSave ([Windows.Automation.ControlType]::Button)))
    } 'keyboard reaches visible Save without invoking it'
    $saveBounds = (Find-NativeUI $labelSave ([Windows.Automation.ControlType]::Button)).Current.BoundingRectangle
    $prefixLabel = Native-Label @(0x5bf9,0x8c61,0x524d,0x7f00)
    $prefixField = Wait-NativeUI { Find-NativeUI $prefixLabel ([Windows.Automation.ControlType]::Edit) } 'final template field for Save alignment'
    $fieldBounds = $prefixField.Current.BoundingRectangle
    $dpiScale = $settingsProof.Dpi / 96.0
    $templateWindow = [MdlQaBackdrop]::AppBounds($script:nativeQaWindow)
    $saveGap = ($templateWindow.Bottom - $saveBounds.Bottom) / $dpiScale
    if ($saveGap -lt 3 -or $saveGap -gt 74) {
        throw "The native form clipped Save or kept excessive blank space under it ($saveGap DIP)."
    }
    if (!(Is-NativeVisibleRect $prefixField) -or
        [Math]::Abs($saveBounds.Width / $dpiScale - 104) -gt 2 -or
        [Math]::Abs($saveBounds.Height / $dpiScale - 40) -gt 2 -or
        [Math]::Abs(($saveBounds.Right - $fieldBounds.Right) / $dpiScale) -gt 2 -or
        ($saveBounds.Top - $fieldBounds.Bottom) / $dpiScale -lt 12) {
        throw "Save target sizing, right alignment, or gap did not match: save=$saveBounds; final field=$fieldBounds; scale=$dpiScale."
    }
    Write-Output 'PASS: real Save target is 104x40 CSS pixels, aligned to the form field edge, with vertical separation and keyboard focus.'
    foreach ($hiddenExpiry in @(
        (Native-Label @(0x8fc7,0x671f,0x7b56,0x7565)),
        (Native-Label @(0x94fe,0x63a5,0x6709,0x6548,0x65f6,0x957f)),
        (Native-Label @(0x94fe,0x63a5,0x6709,0x6548,0x671f))
    )) {
        if (Find-NativeUI $hiddenExpiry $null) { throw 'Template settings exposed an expiry control.' }
    }
    Write-Output 'PASS: template settings do not expose the hidden expiry policy control.'
    Native-Frame '06-save-reachable-native'
    Assert-NativeBrandEdge '06-save-reachable-native'

    # Do not save before legacy history and no-default Explorer tests.
    $back = Wait-NativeUI { Find-NativeUI $labelBack ([Windows.Automation.ControlType]::Button) } 'template editor back'
    Click-ExactNativeControl $back 'template editor back'
    $return = Wait-NativeUI { Find-NativeUI $labelBackSettings ([Windows.Automation.ControlType]::Button) } 'template manager navigational parent'
    $null = Wait-NativeUI { Find-NativeUI $labelNew ([Windows.Automation.ControlType]::Button) } 'new template action inside manager'
    Wait-NativeFixedSettings 'Template manager'
    Native-Frame '06-template-manager-empty-native'
    Assert-NativeBrandEdge '06-template-manager-empty-native'
    Click-ExactNativeControl $return 'manager back to settings'
    $null = Wait-NativeUI { (Find-NativeUI $labelTemplates ([Windows.Automation.ControlType]::Button)) -and (Current-AboutButton) } 'settings category landing'
    Wait-NativeFixedSettings 'Settings landing'
    Native-Frame '06-settings-categories-native'
    Assert-NativeBrandEdge '06-settings-categories-native'
    $general = Wait-NativeUI { Find-NativeUI $labelGeneral ([Windows.Automation.ControlType]::Button) } 'General settings category'
    Click-ExactNativeControl $general 'General settings category'
    $null = Wait-NativeUI {
        (Find-NativeUI $closePreference $null -Focusable) -and (Current-ThemeTrigger) -and
        (Find-NativeUI $startupLabel ([Windows.Automation.ControlType]::Button))
    } 'General groups Close behavior, Appearance and startup'
    if ((Find-NativeUI $labelUpload ([Windows.Automation.ControlType]::Edit)) -or (Current-AboutButton)) {
        throw 'General unexpectedly exposes template fields or the About entry.'
    }

    Wait-NativeFixedSettings 'General'
    $picker = Open-NativeThemePicker
    Send-NativeKey '{HOME}'
    Send-NativeKey '{DOWN}'
    Send-NativeKey '{ENTER}'
    $null = Wait-NativeUI { Native-ClosedPicker } 'Enter applies light and returns focus'
    Native-Frame '02-settings-light-native'
    Assert-NativeBrandEdge '02-settings-light-native'
    $picker = Open-NativeThemePicker -Record
    Check-NativePickerGeometry $picker 'light'
    Native-Frame '03-theme-picker-light-native'
    if (![MdlQaBackdrop]::RecordExact($script:nativeQaWindow,$process.Id,0,0,(Join-Path $out 'motion-close'),$true)) {
        throw 'Could not capture the actual appearance close action on the foreground window.'
    }
    $null = Wait-NativeUI { Native-ClosedPicker } 'Escape dismisses only the listbox, keeps settings and restores focus'

    $picker = Open-NativeThemePicker
    Send-NativeKey '{END}'
    Send-NativeKey '{ENTER}'
    $null = Wait-NativeUI { Native-ClosedPicker } 'Enter applies dark and returns focus'
    Native-Frame '04-settings-dark-native'
    Assert-NativeBrandEdge '04-settings-dark-native'
    $picker = Open-NativeThemePicker -Record -Prefix 'motion-dark-open'
    Check-NativePickerGeometry $picker 'dark'
    Native-Frame '05-theme-picker-dark-native'
    if (![MdlQaBackdrop]::RecordExact($script:nativeQaWindow,$process.Id,0,0,(Join-Path $out 'motion-dark-close'),$true)) {
        throw 'Could not record the dark drawer closing in the actual app.'
    }
    $null = Wait-NativeUI { Native-ClosedPicker } 'Escape in dark theme keeps settings and restores focus'

    $light = Header-Lightness '02-settings-light-native'
    $dark = Header-Lightness '04-settings-dark-native'
    if ($light -lt 150 -or $dark -gt 112 -or ($light-$dark) -lt 80) {
        throw "Actual header pixels did not switch light/dark palettes (light=$light; dark=$dark)."
    }
    $back = Wait-NativeUI { Find-NativeUI $labelBack ([Windows.Automation.ControlType]::Button) } 'General back'
    Click-ExactNativeControl $back 'back from General to settings landing'
    $null = Wait-NativeUI {
        (Current-AboutButton) -and (Find-NativeUI $labelGeneral ([Windows.Automation.ControlType]::Button)) -and
        (Find-NativeUI $labelTemplates ([Windows.Automation.ControlType]::Button))
    } 'landing again shows all three settings categories'
    Write-Output "PASS: actual Windows WebView2 via UIA + native keyboard and pointer; first run, settings, light/dark (header luma $light/$dark), aligned visible options, Escape and restored focus, reachable Save and verified desktop frames."
    Write-Output 'LIMIT: runner exposed no isolated CDP endpoint; DOM-only simulated 150% short viewport test was not run. Native screenshots are synthetic Windows CI compositor evidence, not physical mixed-monitor scaling, actual wallpaper/acrylic appearance, or real login.'
}

function Verify-NativeAbout {
    $labelAbout = Native-Label @(0x5173,0x4e8e)
    $labelUpdate = Native-Label @(0x67e5,0x770b,0x66f4,0x65b0)
    $labelProject = Native-Label @(0x9879,0x76ee,0x4e3b,0x9875)
    $labelContact = Native-Label @(0x8054,0x7cfb,0x4f5c,0x8005)
    $about = Wait-NativeUI { Current-AboutButton } 'settings-only About entry'
    Optional-ScrollNative $about
    Click-ExactNativeControl $about 'About button'
    $null = Wait-NativeUI { (Current-UpdateButton) -and (Find-NativeUI $labelProject ([Windows.Automation.ControlType]::Button)) } 'About project and updates actions without navigating'
    $vi = $process.MainModule.FileVersionInfo
    $versionText = '{0}.{1}.{2}' -f $vi.FileMajorPart,$vi.FileMinorPart,$vi.FileBuildPart
    $versionName = (Native-Label @(0x7248,0x672c)) + ' ' + $versionText
    $contact = [regex]::Match($nativeSource,'const\s+CONTACT_EMAIL\s*:\s*&str\s*=\s*"([^"]+)"').Groups[1].Value
    if ($contact -notmatch '^[\w.+-]+@[\w.-]+\.[A-Za-z]{2,}$' -or
        $nativeSource -notmatch 'fn\s+open_contact_email\s*\(\s*\)[\s\S]*?open\s*\(\s*&format!\("mailto:\{CONTACT_EMAIL\}"\)\)') {
        throw 'About does not use the approved fixed mail composer route.'
    }
    $contactAction = Wait-NativeUI { Find-NativeUI $labelContact ([Windows.Automation.ControlType]::Button) -Focusable } 'About offers a contact action without spelling the address'
    $copyContactLabel = Native-Label @(0x590d,0x5236,0x90ae,0x7bb1)
    if ((Find-NativeUI $contact $null) -or (Find-NativeUI $copyContactLabel $null) -or !(Is-NativeVisibleRect $contactAction)) {
        throw 'About revealed the address or clipped the direct contact action.'
    }
    $contactAction.SetFocus()
    $null = Wait-NativeUI { Is-NativeFocus (Find-NativeUI $labelContact ([Windows.Automation.ControlType]::Button)) } 'contact link supports keyboard focus'

    $null = Wait-NativeUI { Find-NativeUI $versionName $null } 'About version matching this running Windows executable'
    Wait-NativeFixedSettings 'About inside Settings'
    Native-Frame '07-about-dark-native'
    # The dimmed logo behind its deliberately opaque scrim no longer serves
    # as a color-threshold alignment probe. Verify the dialog's visible glyph.
    $closeName=Native-Label @(0x5173,0x95ed,0x5173,0x4e8e)
    $closeControl=Wait-NativeUI { Find-NativeUI $closeName ([Windows.Automation.ControlType]::Button) -Focusable } 'About dialog close action'
    $closeBox=$closeControl.Current.BoundingRectangle
    $appBox=[MdlQaBackdrop]::AppBounds($script:nativeQaWindow)
    $dpi=[MdlQaBackdrop]::WindowDpi($script:nativeQaWindow)/96.0
    $glyph=[MdlQaBackdrop]::ReadInk((Join-Path $out '07-about-dark-native.png'),$appBox,$closeBox.Left,$closeBox.Top,$closeBox.Right,$closeBox.Bottom,$dpi,$false)
    if (!$glyph -or $glyph.Pixels -lt 10) { throw 'No painted About close glyph could be measured.' }
    $dx=[Math]::Abs(($glyph.CenterX-$closeBox.Left-$closeBox.Width/2)/$dpi)
    $dy=[Math]::Abs(($glyph.CenterY-$closeBox.Top-$closeBox.Height/2)/$dpi)
    if ($dx -gt 1.2 -or $dy -gt 1.2) { throw "The About close glyph was off-center: dx=$dx; dy=$dy." }
    Write-Output 'PASS: native About close glyph is visually centered, within 1.2 DIP of its click target.'
    Send-NativeKey '{ESC}'
    $null = Wait-NativeUI { !(Current-UpdateButton) -and (Is-NativeFocus (Current-AboutButton)) } 'Escape restores About trigger focus'
    Write-Output ('PASS: exact About version {0}, visible and focusable direct contact without exposing the email as text; the fixed mail route was inspected, no mail app was launched, and Escape restored About focus.' -f $versionText)

}

function Read-SyntheticPinPreference {
    # Read only the app profile created by this script, never the runner's own profile.
    $file = Join-Path $local 'MinioDropLink/templates.dat'
    if (!(Test-Path -LiteralPath $file -PathType Leaf)) { return $false }
    $cipher = [IO.File]::ReadAllBytes($file)
    $plain = [Security.Cryptography.ProtectedData]::Unprotect($cipher,$null,[Security.Cryptography.DataProtectionScope]::CurrentUser)
    try {
        $book = [Text.Encoding]::UTF8.GetString($plain) | ConvertFrom-Json
        $stored = Property $book 'AlwaysOnTop'
        if ($stored -isnot [bool]) { throw 'The scratch profile does not contain a boolean pin setting.' }
        return $stored
    } finally { [Array]::Clear($plain,0,$plain.Length) }
}
function Set-NativePin([bool]$enabled) {
    $pinLabel = Native-Label @(0x7a97,0x53e3,0x7f6e,0x9876)
    $pin = Wait-NativeUI { Find-NativeUI $pinLabel ([Windows.Automation.ControlType]::Button) } 'titlebar pin'
    $current = [MdlQaBackdrop]::AlwaysOnTop($script:nativeQaWindow)
    if ($current -ne $enabled) {
        if (!(Is-NativeVisibleRect $pin) -or ![MdlQaBackdrop]::FocusExact($script:nativeQaWindow,$process.Id)) {
            throw 'The exact titlebar pin is not safe to click.'
        }
        $b = $pin.Current.BoundingRectangle
        if (![MdlQaBackdrop]::ClickExact($script:nativeQaWindow,$process.Id,[int]($b.Left+$b.Width/2),[int]($b.Top+$b.Height/2))) {
            throw 'No pin click was sent outside the owned window.'
        }
    }
    $null = Wait-NativeUI {
        ([MdlQaBackdrop]::AlwaysOnTop($script:nativeQaWindow) -eq $enabled) -and
        ((Read-SyntheticPinPreference) -eq $enabled)
    } "Windows style and saved preference both reflect topmost=$enabled" 65
    # The native command saves the preference before responding to the renderer.
    # Where WebView2 exposes the accessible toggle, also require its reply.
    for ($i=0;$i -lt 25;$i++) {
        $currentPin = Find-NativeUI $pinLabel ([Windows.Automation.ControlType]::Button)
        if (!$currentPin) { throw 'The titlebar pin disappeared while its change settled.' }
        $toggle = $null
        if (!$currentPin.TryGetCurrentPattern([Windows.Automation.TogglePattern]::Pattern,[ref]$toggle)) {
            Start-Sleep -Milliseconds 200
            return
        }
        if (($toggle.Current.ToggleState -eq [Windows.Automation.ToggleState]::On) -eq $enabled) { return }
        Start-Sleep -Milliseconds 70
    }
    throw 'The renderer did not acknowledge the persisted pin state.'
}
function Verify-NativePin {
    if ([MdlQaBackdrop]::AlwaysOnTop($script:nativeQaWindow) -or (Read-SyntheticPinPreference)) {
        throw 'A fresh template profile unexpectedly starts topmost.'
    }
    Set-NativePin $true
    Native-Frame '08-window-pinned-native'
    Set-NativePin $false
    Write-Output 'PASS: actual titlebar clicks toggle real Win32 topmost both ways, with saved preferences checked between clicks.'
}

function Release-QATestCom($object) {
    if ($null -ne $object -and [Runtime.InteropServices.Marshal]::IsComObject($object)) {
        $null = [Runtime.InteropServices.Marshal]::ReleaseComObject($object)
    }
}
function Observe-QANativeExplorerSelection([string]$Directory,[string]$ExpectedFile) {
    # Optional proof. Do not enumerate any other folder's items, close an
    # Explorer window, alter shell policy, or substitute a successful HRESULT.
    $shell=$null
    try {
        $shell=New-Object -ComObject Shell.Application
        $timer=[Diagnostics.Stopwatch]::StartNew()
        do {
            $windows=$null
            try {
                $windows=$shell.Windows()
                for ($i=0;$windows -and $i -lt [Math]::Min($windows.Count,32);$i++) {
                    $entry=$null; $document=$null; $selected=$null; $item=$null
                    try {
                        $entry=$windows.Item($i)
                        if (!$entry -or [IO.Path]::GetFileName([string]$entry.FullName) -ine 'explorer.exe') { continue }
                        $location=$null
                        if (![Uri]::TryCreate([string]$entry.LocationURL,[UriKind]::Absolute,[ref]$location) -or
                            !$location.IsFile -or $location.IsUnc -or
                            !$location.LocalPath.TrimEnd('\').Equals($Directory.TrimEnd('\'),[StringComparison]::OrdinalIgnoreCase)) { continue }
                        $document=$entry.Document
                        $selected=$document.SelectedItems()
                        if ($selected.Count -ne 1) { continue }
                        $item=$selected.Item(0)
                        if ($item -and [string]$item.Path -ieq $ExpectedFile) { return $true }
                    } catch {
                        # A removed/unsupported COM view isn't positive evidence.
                    } finally {
                        Release-QATestCom $item
                        Release-QATestCom $selected
                        Release-QATestCom $document
                        Release-QATestCom $entry
                    }
                }
            } finally { Release-QATestCom $windows }
            Start-Sleep -Milliseconds 180
        } while ($timer.Elapsed.TotalSeconds -lt 7)
    } catch {
        return $false
    } finally { Release-QATestCom $shell }
    return $false
}
function Verify-NativeHistoryDate {
    $triggerLabel=Native-Label @(0x7b5b,0x9009,0x5386,0x53f2,0x65e5,0x671f)
    $previous=Native-Label @(0x4e0a,0x4e2a,0x6708)
    $next=Native-Label @(0x4e0b,0x4e2a,0x6708)
    $today=Native-Label @(0x4eca,0x5929)
    $clear=Native-Label @(0x6e05,0x9664)
    $defaultLabel=$triggerLabel + ([char]0xff1a) + (Get-Date).ToString('yyyy-MM-dd',[Globalization.CultureInfo]::InvariantCulture)
    $trigger=Wait-NativeUI { Find-NativeUI $defaultLabel ([Windows.Automation.ControlType]::Button) -Focusable } 'History calendar trigger'
    Click-ExactNativeControl $trigger 'open packaged History calendar'
    $null=Wait-NativeUI { Is-NativeVisibleRect (Find-NativeUI $today ([Windows.Automation.ControlType]::Button)) } 'visible custom calendar footer'
    $prevButton=Wait-NativeUI { Find-NativeUI $previous ([Windows.Automation.ControlType]::Button) -Focusable } 'previous month calendar control'
    Click-ExactNativeControl $prevButton 'previous month in packaged calendar'
    $nextButton=Wait-NativeUI { Find-NativeUI $next ([Windows.Automation.ControlType]::Button) -Focusable } 'next month calendar control'
    Click-ExactNativeControl $nextButton 'next month in packaged calendar'
    Native-Frame '09-history-calendar-native'
    Send-NativeKey '{ESC}'
    $null=Wait-NativeUI { !(Find-NativeUI $today ([Windows.Automation.ControlType]::Button)) -and (Is-NativeFocus (Find-NativeUI $defaultLabel ([Windows.Automation.ControlType]::Button))) } 'Escape dismisses calendar and restores History date trigger'
    Click-ExactNativeControl $trigger 'reopen History calendar to clear the default local date'
    $clearButton=Wait-NativeUI { Find-NativeUI $clear ([Windows.Automation.ControlType]::Button) -Focusable } 'clear the selected local date'
    Click-ExactNativeControl $clearButton 'show encrypted records from all dates'
    $null=Wait-NativeUI { !(Find-NativeUI $today ([Windows.Automation.ControlType]::Button)) -and (Is-NativeFocus (Find-NativeUI $triggerLabel ([Windows.Automation.ControlType]::Button))) } 'clear selects all dates and restores focus'
    Write-Output 'PASS: native History defaults to the local date, renders the themed calendar and clears to all dates without resetting.'
}

function Verify-NativeHistorySource {
    $sourceLabel=Native-Label @(0x6e90,0x6587,0x4ef6,0x4f4d,0x7f6e)
    $fixture=Join-Path $temporaryRoot 'mdl-history-appdata-v1'
    $directory=Join-Path $fixture (Native-Label @(0x793a,0x4f8b,0x20,0x6e90,0x6587,0x4ef6))
    $validPath=Join-Path $directory 'QA-link-9.txt'
    $missingPath=Join-Path $directory 'QA-link-8.txt'
    foreach ($p in @($fixture,$directory,$validPath)) {
        if ((Get-Item -LiteralPath $p).Attributes -band [IO.FileAttributes]::ReparsePoint) {
            throw 'A synthetic source fixture must not cross a reparse point.'
        }
    }
    if (!(Test-Path -LiteralPath $validPath -PathType Leaf) -or (Test-Path -LiteralPath $missingPath)) {
        throw 'The source fixture did not seed the expected existing and removed files.'
    }
    if (Find-NativeUI $sourceLabel $null) {
        throw 'The former inline source location disclosure was still present.'
    }
    $oldRow=Wait-NativeUI { Find-NativeHistoryNameBounds 'QA-link-7.txt' } 'visible legacy filename'
    Verify-NativeHistoryContext $oldRow $false '09-history-context-legacy-native'
    $missingRow=Wait-NativeUI { Find-NativeHistoryNameBounds 'QA-link-8.txt' } 'visible filename for the known removed source'
    Verify-NativeHistoryContext $missingRow $true '09-history-context-missing-reveal-native' $missingPath -SelectMissingFixture
    $current=Wait-NativeUI { Find-NativeHistoryNameBounds 'QA-link-9.txt' } 'visible filename for the existing source'
    Verify-NativeHistoryContext $current $true '09-history-context-present-native' $validPath -SelectPresentFixture
    Write-Output 'PASS: Full History has no inline source disclosure. Context fallback, missing-file status and the exact source path remain available.'
}

function Test-NativeHistoryRect($Rect,$App) {
    return ($Rect -and !$Rect.IsEmpty -and $Rect.Width -gt 2 -and $Rect.Height -gt 2 -and
        $Rect.Left -ge ($App.Left-2) -and $Rect.Right -le ($App.Right+2) -and
        $Rect.Top -ge ($App.Top-2) -and $Rect.Bottom -le ($App.Bottom+2))
}
function Find-NativeHistoryNameBounds([string]$FileName) {
    if ($process.HasExited -or ![MdlQaBackdrop]::HasExactForeground($script:nativeQaWindow,$process.Id)) { return $null }
    $root = [Windows.Automation.AutomationElement]::FromHandle($script:nativeQaWindow)
    $app = [MdlQaBackdrop]::AppBounds($script:nativeQaWindow)
    if (!$root -or $app.IsEmpty) { return $null }
    $byName = [Windows.Automation.PropertyCondition]::new([Windows.Automation.AutomationElement]::NameProperty,$FileName)
    $nodes = $root.FindAll([Windows.Automation.TreeScope]::Descendants,$byName)
    $best = $null
    for ($i=0;$i -lt [Math]::Min($nodes.Count,12);$i++) {
        $node=$nodes[$i]
        if ($node.Current.ControlType -eq [Windows.Automation.ControlType]::Button -or !(Is-NativeVisibleRect $node)) { continue }
        $rect=$node.Current.BoundingRectangle
        if ($node.Current.ControlType -eq [Windows.Automation.ControlType]::Text -and $rect.Width -le $app.Width*.64) { return $rect }
        if (!$best -or $rect.Width*$rect.Height -lt $best.Width*$best.Height) { $best=$rect }
    }
    # WebView2 may flatten styled static text into a document rather than
    # expose a leaf name (or return the enclosing row's bounding rectangle).
    $documentType=[Windows.Automation.PropertyCondition]::new([Windows.Automation.AutomationElement]::ControlTypeProperty,[Windows.Automation.ControlType]::Document)
    $docs=$root.FindAll([Windows.Automation.TreeScope]::Descendants,$documentType)
    for ($i=0;$i -lt [Math]::Min($docs.Count,4);$i++) {
        $pattern=$null
        try {
            if (!$docs[$i].TryGetCurrentPattern([Windows.Automation.TextPattern]::Pattern,[ref]$pattern)) { continue }
            $text=$pattern.DocumentRange.FindText($FileName,$false,$false)
            if ($text -and $text.GetText(128) -ceq $FileName) {
                foreach ($rect in $text.GetBoundingRectangles()) {
                    if (Test-NativeHistoryRect $rect $app) { return $rect }
                }
            }
        } catch [Windows.Automation.ElementNotAvailableException] { }
    }
    return $best
}
function Find-NativeHistoryCopy([string]$FileName,[string]$Label,[switch]$Compact) {
    $script:historyCopyProbe='no-owned-window'
    if ($process.HasExited -or ![MdlQaBackdrop]::HasExactForeground($script:nativeQaWindow,$process.Id)) { return $null }
    $root = [Windows.Automation.AutomationElement]::FromHandle($script:nativeQaWindow)
    $app = [MdlQaBackdrop]::AppBounds($script:nativeQaWindow)
    if (!$root -or $app.IsEmpty) { return $null }
    $nameBounds=Find-NativeHistoryNameBounds $FileName
    $conditions=@(
        [Windows.Automation.PropertyCondition]::new([Windows.Automation.AutomationElement]::NameProperty,$Label),
        [Windows.Automation.PropertyCondition]::new([Windows.Automation.AutomationElement]::ControlTypeProperty,[Windows.Automation.ControlType]::Button)
    )
    $condition=[Windows.Automation.AndCondition]::new([Windows.Automation.Condition[]]$conditions)
    $found=$root.FindAll([Windows.Automation.TreeScope]::Descendants,$condition)
    $visible=0
    $matches=@()
    $scale=[Math]::Max(1,[MdlQaBackdrop]::WindowDpi($script:nativeQaWindow)/96.0)
    $limit=if ($Compact) { 8 } else { 26 }
    for ($i=0;$i -lt [Math]::Min($found.Count,12);$i++) {
        $copy=$found[$i]
        if (!$copy.Current.IsEnabled -or !(Is-NativeVisibleRect $copy)) { continue }
        $visible++
        if (!$nameBounds) { continue }
        $bounds=$copy.Current.BoundingRectangle
        if ($bounds.Left -lt ($app.Left+$app.Width*.60) -or $bounds.Left -lt ($nameBounds.Left+18*$scale)) { continue }
        $delta=[Math]::Abs(($nameBounds.Top+$nameBounds.Height/2)-($bounds.Top+$bounds.Height/2))/$scale
        if ($delta -le $limit) { $matches += [pscustomobject]@{NameBounds=$nameBounds;Copy=$copy;Delta=$delta} }
    }
    $script:historyCopyProbe="visible-name=$([bool]$nameBounds); labeled-buttons=$($found.Count); visible-buttons=$visible; right-row-candidates=$($matches.Count)"
    $ordered=@($matches | Sort-Object Delta)
    if ($ordered.Count -eq 0) { return $null }
    if ($ordered.Count -gt 1 -and $ordered[1].Delta-$ordered[0].Delta -lt 4) { return $null }
    return $ordered[0]
}
function Click-NativeHistoryName($Bounds) {
    $app = [MdlQaBackdrop]::AppBounds($script:nativeQaWindow)
    if (!(Test-NativeHistoryRect $Bounds $app) -or ![MdlQaBackdrop]::FocusExact($script:nativeQaWindow,$process.Id)) {
        throw 'The exact filename hit area is not safe to click.'
    }
    $x=[int]($Bounds.Left+[Math]::Min(16,$Bounds.Width/2))
    $y=[int]($Bounds.Top+$Bounds.Height/2)
    if (![MdlQaBackdrop]::ClickExact($script:nativeQaWindow,$process.Id,$x,$y)) {
        throw 'No filename click was sent outside the owned window.'
    }
}
function Test-NativeSourceTooltip([string]$SyntheticPath) {
    # In the chosen test states no source disclosure is open; exact visible
    # path text can only belong to its app-owned tooltip. Some WebView2
    # versions flatten role=tooltip into a Text node.
    return ($SyntheticPath -and (Is-NativeVisibleRect (Find-NativeUI $SyntheticPath $null)))
}
function Verify-NativeHistoryContext($Bounds,[bool]$CanReveal,[string]$Frame,[string]$TooltipPath='', [switch]$SelectMissingFixture,[switch]$SelectPresentFixture) {
    $app=[MdlQaBackdrop]::AppBounds($script:nativeQaWindow)
    if (!(Test-NativeHistoryRect $Bounds $app) -or ![MdlQaBackdrop]::FocusExact($script:nativeQaWindow,$process.Id)) {
        throw 'The synthetic history row is not in the exact owned foreground.'
    }
    $x=[int]($Bounds.Left+[Math]::Min(16,$Bounds.Width/2))
    $y=[int]($Bounds.Top+$Bounds.Height/2)
    $hintObserved=$false
    if($TooltipPath){
        if(![MdlQaBackdrop]::MoveExact($script:nativeQaWindow,$process.Id,$x,$y)){
            throw 'Could not hover the intended synthetic history row within its owned window.'
        }
        try {
            $null=Wait-NativeUI { Test-NativeSourceTooltip $TooltipPath } 'the exact synthetic source tooltip after a native pointer move' 14
            $hintObserved=$true
        } catch {
            Write-Host 'LIMIT: WebView2 UIA did not expose this exact synthetic tooltip before opening the menu. The pre-open frame is visual evidence for review only.'
        }
        # Deliberately do not park the pointer: a normal native capture parks
        # it outside and would dismiss exactly the tooltip being measured.
        if(![MdlQaBackdrop]::WriteWindow($script:nativeQaWindow,$process.Id,(Join-Path $out "$Frame-tooltip-before.png"),$false)){
            Write-Host ('LIMIT: the hover frame could not be captured with native foreground ownership: ' + [MdlQaBackdrop]::CaptureFailure())
        }
    }
    if (![MdlQaBackdrop]::RightClickExact($script:nativeQaWindow,$process.Id,$x,$y)) {
        throw 'Could not right-click the exact synthetic history row.'
    }
    $text=Native-Label @(0x5728,0x76ee,0x5f55,0x4e2d,0x663e,0x793a)
    $item=Wait-NativeUI {
        $c=Find-NativeUI $text $null
        if((Is-NativeVisibleRect $c)-and [bool]$c.Current.IsEnabled -eq $CanReveal){$c}
    } 'history context source action appears with expected availability'
    if (!(Test-NativeHistoryRect $item.Current.BoundingRectangle $app)){
        throw 'The source context action crossed the native window bounds.'
    }
    if($TooltipPath -and (Test-NativeSourceTooltip $TooltipPath)){throw 'A history source tooltip remained visible under its open context menu.'}
    if($TooltipPath){
        if(![MdlQaBackdrop]::WriteWindow($script:nativeQaWindow,$process.Id,(Join-Path $out "$Frame.png"),$false)){
            Write-Host ('LIMIT: the menu frame could not be captured without moving the pointer: ' + [MdlQaBackdrop]::CaptureFailure())
        }
    } else {
        Native-Frame $Frame
    }
    if($SelectMissingFixture){
        Click-ExactNativeControl $item 'reveal only the known missing synthetic source'
        $message=Native-Label @(0x65e0,0x6cd5,0x6253,0x5f00,0x6e90,0x6587,0x4ef6,0x4f4d,0x7f6e,0xff0c,0x539f,0x6587,0x4ef6,0x53ef,0x80fd,0x5df2,0x79fb,0x52a8,0x6216,0x5220,0x9664,0x3002)
        $null=Wait-NativeUI { !(Find-NativeUI $text $null) -and (Is-NativeVisibleRect (Find-NativeUI $message $null)) } 'context Reveal closed the menu and reached the missing-source status in the app'
    } elseif($SelectPresentFixture){
        Click-ExactNativeControl $item 'reveal only the known existing synthetic source'
        $directory=[IO.Path]::GetDirectoryName($TooltipPath)
        if (Observe-QANativeExplorerSelection $directory $TooltipPath) {
            Write-Output 'PASS: actual local Explorer selected the single exact synthetic file with a Unicode-and-space parent.'
        } else {
            Write-Output 'LIMIT: the runner did not make the exact synthetic Explorer selection observable.'
        }
        if (![MdlQaBackdrop]::FocusExact($script:nativeQaWindow,$process.Id)) {
            throw 'Could not restore foreground to the exact QA app after Explorer.'
        }
        $null=Wait-NativeUI { !(Find-NativeUI $text $null) } 'existing source action closes the context menu'
    } else {
        Send-NativeKey '{ESC}'
        $null=Wait-NativeUI { !(Find-NativeUI $text $null) } 'Escape closes only the history row context menu'
    }
    if($TooltipPath){
        Start-Sleep -Milliseconds 350  # Longer than the normal hover delay; pointer has not moved.
        if(Test-NativeSourceTooltip $TooltipPath){throw 'Restoring history focus after the context menu reopened the source tooltip without new hover.'}
        Native-Frame "$Frame-after-dismissal"
        if($hintObserved){Write-Output 'PASS: an observed native source tooltip disappeared under the context menu and stayed closed after dismissal without new hover.'}
    }
}
function Get-NativeHomeRailOffsets {
    $outcome=@{}
    $p=$script:nativeQaWindow
    $area=[MdlQaBackdrop]::AppBounds($p)
    $scale=[MdlQaBackdrop]::WindowDpi($p)/96.0
    if ($area.IsEmpty -or $scale -le 0) { return $outcome }
    $names=[ordered]@{
        pin=(Native-Label @(0x7a97,0x53e3,0x7f6e,0x9876))
        settings=(Native-Label @(0x8bbe,0x7f6e))
        minimize=(Native-Label @(0x6700,0x5c0f,0x5316))
        close=(Native-Label @(0x5173,0x95ed))
        activity=(Native-Label @(0x67e5,0x770b,0x4e0a,0x4f20,0x8fdb,0x5ea6))
        drop=(Native-Label @(0x62d6,0x5165,0x6587,0x4ef6,0x6216,0x70b9,0x51fb,0x9009,0x62e9))
    }
    foreach ($key in $names.Keys) {
        try {
            $item=Find-NativeUI $names[$key] ([Windows.Automation.ControlType]::Button)
            if (!(Is-NativeVisibleRect $item)) { continue }
            $bounds=$item.Current.BoundingRectangle
            if ($key -ne 'drop' -and ($bounds.Top-$area.Top)/$scale -gt 52) { continue }
            # The outer window still expands toward the right when it fits,
            # but its chrome now follows the right content edge.
            $horizontal=if ($key -eq 'drop') { ($bounds.Left-$area.Left)/$scale } else { ($area.Right-$bounds.Right)/$scale }
            $outcome[$key]=@($horizontal,(($bounds.Top-$area.Top)/$scale))
        } catch {
            # The packaged WebView2 may not expose accessible controls on this
            # runner. Native HWND motion and pixel captures remain mandatory.
        }
    }
    return $outcome
}
function Assert-NativeHomeRail([hashtable]$Folded,[hashtable]$Expanded) {
    $count=0
    foreach ($key in $Folded.Keys) {
        if (!$Expanded.ContainsKey($key)) { continue }
        $count++
        if ([Math]::Abs($Folded[$key][0]-$Expanded[$key][0]) -gt 2.5 -or
            [Math]::Abs($Folded[$key][1]-$Expanded[$key][1]) -gt 2.5) {
            throw "Native Home $key shifted from its assigned edge (upload left; chrome right)."
        }
    }
    if ($count) { Write-Output "Verified stable native edge anchoring for $count available controls (upload left, chrome right)." }
    else { Write-Output 'LIMIT: no paired UI Automation controls available for separate rail offset checks; native HWND motion evidence remains required.' }
}
function Find-NativeMotionCrossing($Trace,[string]$Axis,[double]$Threshold) {
    $prev=$null
    foreach($point in $Trace){
        $v=[double]$point.$Axis
        if($null -ne $prev -and [double]$prev.$Axis -lt $Threshold -and $v -ge $Threshold){
            $part=($Threshold-[double]$prev.$Axis)/($v-[double]$prev.$Axis)
            return $prev.time + $part*($point.time-$prev.time)
        }
        $prev=$point
    }
    return $null
}
function Assert-NativeSynchronizedMotion([string]$Name,$Samples,$From,$To) {
    $dw=$To.Width-$From.Width
    $dh=$To.Height-$From.Height
    if([Math]::Abs($dw) -lt 25 -or [Math]::Abs($dh) -lt 25){throw "Both HWND dimensions must change during $Name."}
    $trace=@(foreach($s in $Samples){
        [pscustomobject]@{time=[double]$s.milliseconds;w=([int]$s.width-$From.Width)/$dw;h=([int]$s.height-$From.Height)/$dh}
    })
    $worst=($trace|ForEach-Object{[Math]::Abs($_.w-$_.h)}|Measure-Object -Maximum).Maximum
    if($worst -gt .19){throw ('Window width and height separated into distinct phases in {0} (normalized delta {1:F3}).' -f $Name,$worst)}
    $paired=0
    foreach($target in @(.14,.84)){
        $w=Find-NativeMotionCrossing $trace 'w' $target
        $h=Find-NativeMotionCrossing $trace 'h' $target
        if($null -ne $w -and $null -ne $h){
            if([Math]::Abs($w-$h) -gt 33){throw "The two HWND axes crossed a common progress marker too far apart in $Name."}
            $paired++
        }
    }
    $t20=Find-NativeMotionCrossing $trace 'w' .20
    $t50=Find-NativeMotionCrossing $trace 'w' .50
    $t80=Find-NativeMotionCrossing $trace 'w' .80
    $distinct=@($trace|Where-Object {$_.w -gt .05 -and $_.w -lt .95}|Select-Object -ExpandProperty w -Unique).Count
    if($paired -lt 2 -or $distinct -lt 4 -or $null -eq $t20 -or $null -eq $t50 -or $null -eq $t80){
        Write-Output ("LIMIT: short native sample for $Name (crossings=$paired; intermediate sizes=$distinct); no ease-out timing claim.")
        return
    }
    $early=$t50-$t20
    $late=$t80-$t50
    if($late -lt ($early-8)){throw ('Window motion sped up rather than gently slowing in {0}: early={1:F1}ms late={2:F1}ms.' -f $Name,$early,$late)}
    if($late -lt $early+5){
        Write-Output ('PASS: both HWND axes changed together in {0}. LIMIT: easing was not clearly distinguishable at this sample cadence (early={1:F1}ms; late={2:F1}ms).' -f $Name,$early,$late)
    } else {
        Write-Output ('PASS: both HWND axes changed together and motion decelerated in {0} (max axis delta={1:F3}, 20-50%={2:F1}ms, 50-80%={3:F1}ms).' -f $Name,$worst,$early,$late)
    }
}
function Assert-NativeHomeMotionAnchor([string]$Name,$Folded,$Expanded,[double]$Scale) {
    $work=[Windows.Forms.Screen]::FromHandle($script:nativeQaWindow).WorkingArea
    $inset=[Math]::Round(7*$Scale)
    $samples=@(Import-Csv -LiteralPath (Join-Path $out $Name))
    if ($samples.Count -lt 3) { throw 'The native motion trace was unexpectedly empty.' }
    if ($Name -match 'close[.]csv$') {
        Assert-NativeSynchronizedMotion $Name $samples $Expanded $Folded
    } else {
        Assert-NativeSynchronizedMotion $Name $samples $Folded $Expanded
    }
    $maxW=[Math]::Max($Expanded.Width,($samples | ForEach-Object { [int]$_.width } | Measure-Object -Maximum).Maximum)
    $maxH=[Math]::Max($Expanded.Height,($samples | ForEach-Object { [int]$_.height } | Measure-Object -Maximum).Maximum)
    if ($Folded.Left -lt ($work.Left+$inset) -or $Folded.Top -lt ($work.Top+$inset) -or
        $Folded.Left+$maxW -gt ($work.Right-$inset) -or $Folded.Top+$maxH -gt ($work.Bottom-$inset)) {
        Write-Output "Native motion edge constrained in $Name; left/top immobility is not expected on this monitor."
        return
    }
    foreach ($sample in $samples) {
        if ([Math]::Abs([int]$sample.x-$Folded.Left) -gt 1 -or [Math]::Abs([int]$sample.y-$Folded.Top) -gt 1) {
            throw "Native Home moved its left/top during $Name despite ample work area."
        }
    }
    Write-Output "Verified fixed left/top throughout $Name ($($samples.Count) actual HWND samples)."
}

function Measure-NativeCompactFooterGap($App,$Footer,[double]$Scale,[string]$Frame) {
    $gap=($App.Bottom-$Footer.Bottom)/$Scale
    $hitHeight=$Footer.Height/$Scale
    # 9 DIP Home padding + 2 DIP sizing allowance + shell border, plus
    # fractional centering in the 29-DIP footer row. The previous mix
    # left about 19 DIP of whitespace. Never pass by shrinking the hit box.
    if($gap -lt 9 -or $gap -gt 16 -or $hitHeight -lt 27 -or $hitHeight -gt 32){
        throw ('{0}: compact footer-to-window gap is {1:F2} DIP (expected 9 to 16), with {2:F2} DIP hit height (expected 27 to 32).' -f $Frame,$gap,$hitHeight)
    }
    Write-Host ('PASS: {0} matched a {1:F2} DIP footer-to-window gap and {2:F2} DIP native hit target.' -f $Frame,$gap,$hitHeight)
    return [Math]::Round($gap,2)
}

function Verify-HistoryNativePointer {
    $script:foldedNativeProbe = ''
    try {
        $null = Wait-NativeUI {
            $process.Refresh()
            $h=$process.MainWindowHandle
            if ($h -eq [IntPtr]::Zero -or ![MdlQaBackdrop]::IsWindowVisible($h)) { return $false }
            $r=[MdlQaBackdrop]::AppBounds($h)
            $dpi=[MdlQaBackdrop]::WindowDpi($h)
            $foreground=[MdlQaBackdrop]::HasExactForeground($h,$process.Id)
            $script:foldedNativeProbe="width=$($r.Width); height=$($r.Height); dpi=$dpi; exactForeground=$foreground"
            if ($dpi -le 0 -or ![MdlQaBackdrop]::FocusExact($h,$process.Id)) { return $false }
            $script:nativeQaWindow=$h
            (Native-WidthMatches 232) -and $r.Height/($dpi/96.0) -ge 184 -and $r.Height/($dpi/96.0) -le 270
        } 'rendered 232-DIP packaged Home fixture' 110
    } catch {
        Write-Warning ("Folded fixture geometry diagnostics: " + $script:foldedNativeProbe)
        throw
    }
    $app = [MdlQaBackdrop]::AppBounds($script:nativeQaWindow)
    $scale=[MdlQaBackdrop]::WindowDpi($script:nativeQaWindow)/96.0
    $p = $script:nativeQaWindow
    $pidTest = $process.Id
    Native-Frame '08-recent-five-collapsed-native'
    Assert-NativeBrandEdge '08-recent-five-collapsed-native'
    $foldedRail=Get-NativeHomeRailOffsets
    # Map the pointer-only fixture position to live DPI. Home lost 7 DIP of
    # bottom whitespace (13 -> 9 padding plus 5 -> 2 fit allowance), not
    # button height. Prefer accessible bounds in the full acceptance route.
    $copyX = [int]($app.Right-28*$scale)
    $filenameX = [int]($app.Left+36*$scale)
    $fileY = [int]($app.Bottom-62*$scale)
    $beforeCopy=[MdlQaBackdrop]::ClipboardSequence()
    $expect='https://download.example.invalid:9443/test-bucket/jobs/synthetic-9/QA-link-9.txt?X-Amz-Signature=fixture-only'
    if (![MdlQaBackdrop]::ClickExact($p,$pidTest,$copyX,$fileY)) { throw 'Copy pointer was not sent into the owned app.' }
    $null = Wait-NativeUI {
        [MdlQaBackdrop]::ClipboardSequence() -ne $beforeCopy -and (Get-Clipboard -Raw) -ceq $expect
    } 'native Copy returns the exact seeded link'
    Start-Sleep -Milliseconds 180
    if ([MdlQaBackdrop]::AppBounds($p) -ne $app) { throw 'Copy unexpectedly changed the native Home dimensions.' }
    if (![MdlQaBackdrop]::ClickExact($p,$pidTest,$filenameX,$fileY)) { throw 'Filename pointer was not sent into the owned app.' }
    Start-Sleep -Milliseconds 240
    if ([MdlQaBackdrop]::AppBounds($p) -ne $app) { throw 'Clicking the filename unexpectedly expanded Home.' }

    # Test an actual hit well left of the glyph; the obsolete 38-DIP zone fails this.
    $expandX=[int]($app.Left+[Math]::Max(14*$scale,[Math]::Min($app.Width/2,116*$scale)-50*$scale))
    $expandY=[int]($app.Bottom-26*$scale)
    $open=[MdlQaBackdrop]::EnterAndSampleSize($p,$pidTest,(Join-Path $out 'motion-home-native-resize.csv'),(Join-Path $out '12-home-drawer-open'),$expandX,$expandY)
    if ($open -lt 3) { throw 'Native pointer expansion did not sample three distinct HWND widths.' }
    $null=Wait-NativeUI { Native-WidthMatches 430 } '430-DIP expanded native Home'
    $expanded=[MdlQaBackdrop]::AppBounds($p)
    if ($expanded.Height -lt $app.Height+100*$scale -or ![Windows.Forms.Screen]::FromHandle($p).WorkingArea.Contains($expanded)) {
        throw 'Expanded native Home did not fit five records in the current monitor work area.'
    }
    Assert-NativeHomeMotionAnchor 'motion-home-native-resize.csv' $app $expanded $scale
    Assert-NativeHomeRail $foldedRail (Get-NativeHomeRailOffsets)
    Native-Frame '08-recent-five-native'
    Assert-NativeBrandEdge '08-recent-five-native'

    # Native pointer hits well inside the broad collapse cell, not the 46-DIP history cell.
    $collapseX=[int]($expanded.Left+[Math]::Min($expanded.Width*.43,116*$scale))
    $collapseY=[int]($expanded.Bottom-26*$scale)
    $close=[MdlQaBackdrop]::EnterAndSampleSize($p,$pidTest,(Join-Path $out 'motion-home-native-close.csv'),(Join-Path $out '12-home-drawer-close'),$collapseX,$collapseY)
    if ($close -lt 3) { throw 'Native pointer collapse did not sample three distinct HWND widths.' }
    $null=Wait-NativeUI {
        $r=[MdlQaBackdrop]::AppBounds($p)
        [Math]::Abs($r.Width-$app.Width) -le 3 -and [Math]::Abs($r.Height-$app.Height) -le 3
    } 'same app and original native dimensions after left-side collapse'
    Assert-NativeHomeMotionAnchor 'motion-home-native-close.csv' $app $expanded $scale
    $restored=[MdlQaBackdrop]::AppBounds($p)
    if ([Math]::Abs($restored.Left-$app.Left) -gt 1 -or [Math]::Abs($restored.Top-$app.Top) -gt 1) {
        throw 'Native Home did not restore its original left/top after collapse.'
    }
    Native-Frame '08-recent-collapsed-after-pointer-native'
    Assert-NativeBrandEdge '08-recent-collapsed-after-pointer-native'

    $reopen=[MdlQaBackdrop]::AppBounds($p)
    $otherSide=[int]($reopen.Left+[Math]::Min($reopen.Width-14*$scale,[Math]::Min($reopen.Width/2,116*$scale)+50*$scale))
    if (![MdlQaBackdrop]::ClickExact($p,$pidTest,$otherSide,[int]($reopen.Bottom-26*$scale))) { throw 'Native pointer could not reopen from the right side of the compact footer.' }
    $null=Wait-NativeUI { Native-WidthMatches 430 } 'reopened native Home'
    Start-Sleep -Milliseconds 220
    $expanded=[MdlQaBackdrop]::AppBounds($p)
    $historyX=[int]($expanded.Right-34*$scale)
    $historyY=[int]($expanded.Bottom-26*$scale)
    if (![MdlQaBackdrop]::ClickExact($p,$pidTest,$historyX,$historyY)) { throw 'Right-end history pointer was not sent into the owned app.' }
    $null=Wait-NativeUI {
        $r=[MdlQaBackdrop]::AppBounds($p)
        (Native-WidthMatches 430) -and ($r.Height -gt $expanded.Height+80*$scale)
    } 'far-right button navigates from expanded Home to the taller full-history page'
    Native-Frame '09-history-after-restart-native'
    Assert-NativeBrandEdge '09-history-after-restart-native'
    Write-Output ("PASS: exact-package HWND pointer copied the seeded link without expanding, filename click did not expand, " +
        "opened and closed by the left zone ($open and $close real width samples), returned to original dimensions, " +
        "and the separate far-right action opened the full-history page. Portably bundled binary was not built by this test.")
}

function Verify-NativeHistory {
    if (!$Desktop -or !$HistoryFixture) { return }
    # On this runner a second WebView process did not create a usable document
    # after the first QA process was forcibly stopped. Start the exact packaged
    # entry directly with files written earlier by the separate Rust seeder.
    # The fixture has no templates, so this still tests a fresh first launch.
    if (!$HistoryOnly) {
        $backText = Native-Label @(0x8fd4,0x56de)
        $back = Wait-NativeUI { Find-NativeUI $backText ([Windows.Automation.ControlType]::Button) } 'Settings Back control'
        Click-ExactNativeControl $back 'Settings Back control'
    }
    $label = Native-Label @(0x67e5,0x770b,0x5168,0x90e8,0x5386,0x53f2,0x8bb0,0x5f55)
    $oldHeader = Native-Label @(0x5386,0x53f2,0x8bb0,0x5f55)
    $oldToggle = Native-Label @(0x66f4,0x591a,0x6700,0x8fd1,0x8bb0,0x5f55)
    $expandRecent = Native-Label @(0x5c55,0x5f00,0x6700,0x8fd1,0x8bb0,0x5f55)
    $collapseRecent = Native-Label @(0x6536,0x8d77,0x6700,0x8fd1,0x8bb0,0x5f55)
    $copyLabel = Native-Label @(0x590d,0x5236,0x8fd9,0x6761,0x94fe,0x63a5)
    $unknown = Native-Label @(0x5230,0x671f,0x65f6,0x95f4,0x672a,0x77e5)
    $labelAdd = Native-Label @(0x6dfb,0x52a0,0x4e0a,0x4f20,0x6a21,0x677f)
    try {
        # The second instance owns its own fresh WebView2 profile. The mere
        # existence of an HWND does not mean the React document has booted.
        $add = Wait-NativeUI { Find-NativeUI $labelAdd ([Windows.Automation.ControlType]::Button) } 'restarted WebView document and first-run action' 125
        if ((Find-NativeUI $oldHeader ([Windows.Automation.ControlType]::Button)) -or
            (Find-NativeUI $oldToggle ([Windows.Automation.ControlType]::Button))) {
            throw 'The compact Home must not show duplicate history actions.'
        }
    } catch {
        Capture-VerifiedDesktop '08-history-fixture-diagnostic'
        throw
    }
    $toggle = Wait-NativeUI { $control=Find-NativeUI $expandRecent ([Windows.Automation.ControlType]::Button) -Focusable; if (Is-NativeVisibleRect $control) { $control } } 'separate recent-history footer button'
    $script:historyCopyProbe='not-attempted'
    try {
        $pair = Wait-NativeUI { Find-NativeHistoryCopy 'QA-link-9.txt' $copyLabel -Compact } 'newest plain filename and its right-hand Copy button'
    } catch {
        Write-Warning "Native compact history locator: $script:historyCopyProbe"
        throw
    }
    $addBounds = $add.Current.BoundingRectangle
    $nameBounds = $pair.NameBounds
    $copyBounds = $pair.Copy.Current.BoundingRectangle
    $toggleBounds = $toggle.Current.BoundingRectangle
    if (Is-NativeVisibleRect (Find-NativeUI $label ([Windows.Automation.ControlType]::Button))) { throw 'Compact Home displayed full history before expanding.' }
    $scale = [Math]::Max(1,[MdlQaBackdrop]::WindowDpi($script:nativeQaWindow)/96.0)
    $centerDelta = [Math]::Abs(($nameBounds.Top+$nameBounds.Height/2)-($copyBounds.Top+$copyBounds.Height/2))/$scale
    $compactApp=[MdlQaBackdrop]::AppBounds($script:nativeQaWindow)
    $leftGutter=($toggleBounds.Left-$compactApp.Left)/$scale
    $rightGutter=($compactApp.Right-$toggleBounds.Right)/$scale
    if (!(Is-NativeVisibleRect $add) -or $nameBounds.Top -lt ($addBounds.Bottom-2) -or $centerDelta -gt 5 -or
        [Math]::Abs($leftGutter-$rightGutter) -gt 2 -or $leftGutter -lt 7 -or $leftGutter -gt 18 -or
        $toggleBounds.Width/$scale -lt ($compactApp.Width/$scale)-36 -or
        $toggleBounds.Top -lt ([Math]::Max($nameBounds.Bottom,$copyBounds.Bottom)-2)) {
        throw 'Compact history needs filename/Copy on one row and the separate full inner-width disclosure below.'
    }
    if ((Find-NativeUI 'QA-link-9.txt' ([Windows.Automation.ControlType]::Button)) -or
        (Is-NativeVisibleRect (Find-NativeUI $unknown $null))) {
        throw 'Compact history must not turn the filename into a button or show expanded metadata.'
    }
    for ($i=1;$i -le 8;$i++) {
        if (Find-NativeHistoryNameBounds "QA-link-$i.txt") { throw 'Old recent rows must default to collapsed.' }
    }
    $null = Wait-NativeUI { Native-WidthMatches 232 } 'collapsed recent home returns to the 232-DIP Windows layout' 60
    $folded = [MdlQaBackdrop]::AppBounds($script:nativeQaWindow)
    Native-Frame '08-recent-five-collapsed-native'
    Assert-NativeBrandEdge '08-recent-five-collapsed-native'
    $compactFooter=Wait-NativeUI { $edge=Find-NativeUI $expandRecent ([Windows.Automation.ControlType]::Button); if(Is-NativeVisibleRect $edge){$edge} } 'visible compact footer after a native frame'
    $null=Measure-NativeCompactFooterGap ([MdlQaBackdrop]::AppBounds($script:nativeQaWindow)) $compactFooter.Current.BoundingRectangle $scale '08-recent-five-collapsed-native'
    $historyFixture=Join-Path $temporaryRoot 'mdl-history-appdata-v1'
    $historySourceDir=Join-Path $historyFixture (Native-Label @(0x793a,0x4f8b,0x20,0x6e90,0x6587,0x4ef6))
    Verify-NativeHistoryContext $nameBounds $true '08-history-context-compact-native' (Join-Path $historySourceDir 'QA-link-9.txt')
    $foldedRail=Get-NativeHomeRailOffsets

    Click-NativeHistoryName $pair.NameBounds
    Start-Sleep -Milliseconds 270
    if (!(Native-WidthMatches 232) -or ([MdlQaBackdrop]::AppBounds($script:nativeQaWindow)) -ne $folded -or
        (Find-NativeHistoryNameBounds 'QA-link-8.txt')) {
        throw 'The newest filename itself must not expand the recent-history drawer.'
    }
    $pair = Wait-NativeUI { Find-NativeHistoryCopy 'QA-link-9.txt' $copyLabel -Compact } 'compact Copy button remains available'
    $pair.Copy.SetFocus()
    $null = Wait-NativeUI { Is-NativeFocus $pair.Copy } 'right-hand compact Copy keyboard focus'
    $beforeCopy = [MdlQaBackdrop]::ClipboardSequence()
    $expectedCopy = 'https://download.example.invalid:9443/test-bucket/jobs/synthetic-9/QA-link-9.txt?X-Amz-Signature=fixture-only'
    Send-NativeKey '{ENTER}'
    $null = Wait-NativeUI {
        [MdlQaBackdrop]::ClipboardSequence() -ne $beforeCopy -and (Get-Clipboard -Raw) -ceq $expectedCopy
    } 'compact Copy wrote the exact seeded synthetic newest link without logging it'
    $toggle = Find-NativeUI $expandRecent ([Windows.Automation.ControlType]::Button) -Focusable
    $toggle.SetFocus()
    $null = Wait-NativeUI { Is-NativeFocus (Find-NativeUI $expandRecent ([Windows.Automation.ControlType]::Button)) } 'focus on expand recent history footer'
    $motion = [MdlQaBackdrop]::EnterAndSampleSize($script:nativeQaWindow,$process.Id,
        (Join-Path $out 'motion-home-native-resize.csv'),(Join-Path $out '12-home-drawer-open'))
    if ($motion -lt 3) { throw 'Native home expansion did not exhibit enough distinct widths on the animation-enabled runner.' }
    $null = Wait-NativeUI {
        (Find-NativeHistoryNameBounds 'QA-link-5.txt') -and
        ([MdlQaBackdrop]::AppBounds($script:nativeQaWindow)).Height -gt $folded.Height + 25 -and
        (Native-WidthMatches 430)
    } 'four earlier recent rows appear and real native window grows wider and taller' 60
    $expanded = [MdlQaBackdrop]::AppBounds($script:nativeQaWindow)
    if (![Windows.Forms.Screen]::FromHandle($script:nativeQaWindow).WorkingArea.Contains($expanded)) {
        throw 'Expanded home window crossed the monitor work area.'
    }
    Assert-NativeHomeMotionAnchor 'motion-home-native-resize.csv' $folded $expanded $scale
    Assert-NativeHomeRail $foldedRail (Get-NativeHomeRailOffsets)
    $seenCopies=@()
    for ($i=5;$i -le 9;$i++) {
        $rowFile = "QA-link-$i.txt"
        $rowPair = Wait-NativeUI { Find-NativeHistoryCopy $rowFile $copyLabel } "expanded recent row $i, including its own right-hand Copy"
        if ($rowPair.Delta -gt 4) {
            throw 'The right-hand Copy action must align to the filename line, not the center of the expanded record.'
        }
        foreach ($seen in $seenCopies) {
            if ([Windows.Automation.Automation]::Compare($rowPair.Copy,$seen)) {
                throw 'Expanded history reused one Copy control for different visible records.'
            }
        }
        $seenCopies += $rowPair.Copy
        if($i -eq 7){Verify-NativeHistoryContext $rowPair.NameBounds $false '08-history-context-legacy-native'}
    }
    for ($i=1;$i -le 4;$i++) {
        if (Find-NativeHistoryNameBounds "QA-link-$i.txt") { throw 'The recent drawer exceeded its five-row limit.' }
    }
    $expandedToggle = Wait-NativeUI {
        $t=Find-NativeUI $collapseRecent ([Windows.Automation.ControlType]::Button) -Focusable
        if (Is-NativeVisibleRect $t) { $t }
    } 'expanded footer changes its accessible name to collapse'
    $first = $expandedToggle.Current.BoundingRectangle
    $full = Wait-NativeUI { $a=Find-NativeUI $label ([Windows.Automation.ControlType]::Button) -Focusable; if (Is-NativeVisibleRect $a) { $a } } 'complete history next to collapse in the footer'
    $fullBounds = $full.Current.BoundingRectangle
    $sideGap = ($fullBounds.Left-$first.Right)/$scale
    $verticalGap = [Math]::Abs(($fullBounds.Top+$fullBounds.Height/2)-($first.Top+$first.Height/2))/$scale
    $rightInset = ($expanded.Right-$fullBounds.Right)/$scale
    $historyWidth = $fullBounds.Width/$scale
    if ($sideGap -lt 5 -or $sideGap -gt 12 -or $verticalGap -gt 4 -or
        [Math]::Abs($historyWidth-46) -gt 3 -or [Math]::Abs($rightInset-11) -gt 4 -or
        $first.Width -lt ($expanded.Width*0.72)) {
        throw 'The broad left collapse zone and the small independently clickable far-right history zone must share one footer.'
    }
    $last = Find-NativeHistoryNameBounds 'QA-link-5.txt'
    if ($first.Top -lt ($last.Bottom-2)) { throw 'The expanded disclosure must stay on a separate footer after the last visible record.' }
    if (![MdlQaBackdrop]::WheelExact($script:nativeQaWindow,$process.Id,[int]($last.Left+$last.Width/2),[int]($last.Top+$last.Height/2))) {
        throw 'Refusing a scroll wheel event outside the exact packaged test window.'
    }
    Start-Sleep -Milliseconds 240
    $afterWheel = (Find-NativeUI $collapseRecent ([Windows.Automation.ControlType]::Button)).Current.BoundingRectangle
    if ([Math]::Abs($first.Top-$afterWheel.Top) -gt 1 -or !(Is-NativeVisibleRect (Find-NativeUI $labelAdd ([Windows.Automation.ControlType]::Button)))) {
        throw 'The fully fitting home surface scrolled when all five rows already fit.'
    }
    Native-Frame '08-recent-five-native'
    Assert-NativeBrandEdge '08-recent-five-native'
    $toggle = Find-NativeUI $collapseRecent ([Windows.Automation.ControlType]::Button) -Focusable
    $toggle.SetFocus()
    $null = Wait-NativeUI { Is-NativeFocus (Find-NativeUI $collapseRecent ([Windows.Automation.ControlType]::Button)) } 'expanded footer regains focus'
    $null = [MdlQaBackdrop]::EnterAndSampleSize($script:nativeQaWindow,$process.Id,
        (Join-Path $out 'motion-home-native-close.csv'),(Join-Path $out '12-home-drawer-close'))
    $null = Wait-NativeUI {
        $foldedToggle=Find-NativeUI $expandRecent ([Windows.Automation.ControlType]::Button) -Focusable
        !(Find-NativeHistoryNameBounds 'QA-link-8.txt') -and
        (Is-NativeVisibleRect $foldedToggle) -and (Is-NativeFocus $foldedToggle) -and
        [Windows.Automation.Automation]::Compare($toggle,$foldedToggle) -and
        [Math]::Abs(([MdlQaBackdrop]::AppBounds($script:nativeQaWindow)).Height-$folded.Height) -le 3 -and
        [Math]::Abs(([MdlQaBackdrop]::AppBounds($script:nativeQaWindow)).Width-$folded.Width) -le 3
    } 'same footer retains focus, changes to expand and returns to one visible record at original HWND height' 60
    Assert-NativeHomeMotionAnchor 'motion-home-native-close.csv' $folded $expanded $scale
    $restored=[MdlQaBackdrop]::AppBounds($script:nativeQaWindow)
    if ([Math]::Abs($restored.Left-$folded.Left) -gt 1 -or [Math]::Abs($restored.Top-$folded.Top) -gt 1) {
        throw 'Native Home did not restore its original left/top after collapse.'
    }

    $toggle = Wait-NativeUI { Find-NativeUI $expandRecent ([Windows.Automation.ControlType]::Button) -Focusable } 'separate footer button after re-collapse'
    Click-ExactNativeControl $toggle 'expand recent history from its footer again'
    $button = Wait-NativeUI { Find-NativeUI $label ([Windows.Automation.ControlType]::Button) -Focusable } 'full history action on expanded Home'
    Optional-ScrollNative $button
    Click-ExactNativeControl $button 'full history action on expanded Home'
    Verify-NativeHistoryDate
    $null = Wait-NativeUI { Find-NativeUI 'QA-link-1.txt' $null } 'older entry from the encrypted history after a new app process'
    Native-Frame '09-history-after-restart-native'
    Assert-NativeBrandEdge '09-history-after-restart-native'
    Write-Host "PASS: native compact Home puts the newest plain filename and working keyboard Copy on one row, with a separate disclosure below. The filename does not expand it. The disclosure shows four older records, each with Copy (HWND $($folded.Width)x$($folded.Height) -> $($expanded.Width)x$($expanded.Height); $motion sampled widths), no unnecessary outer scrolling, and restores the original height. Full history still opens older encrypted records."
    if (!$HistoryOnly) { Verify-NativeHistorySource }
}

function Verify-PackagedExplorerHandoff {
    # Keep this check additive: same packaged app, same scoped profile; no external targets.
    if (!$Desktop) { return }
    $owner = $process.Id
    $unicode = Native-Label @(0x822a,0x62cd)
    $inputs = @((Join-Path $run ('QA '+$unicode+' 1.txt')),(Join-Path $run 'QA file 2.txt'))
    $closeLabel = Native-Label @(0x5173,0x95ed)
    $background = Native-Label @(0x8f6c,0x5165,0x540e,0x53f0)
    $notUploaded = Native-Label @(0x6587,0x4ef6,0x5c1a,0x672a,0x4e0a,0x4f20,0xff0c,0x8bf7,0x5148,0x8bbe,0x7f6e,0x9ed8,0x8ba4,0x6a21,0x677f,0x3002)
    Set-NativePin $true
    $closeBtn = Wait-NativeUI { Find-NativeUI $closeLabel ([Windows.Automation.ControlType]::Button) } 'titlebar Close button'
    $closeBtn.SetFocus()
    $null = Wait-NativeUI { Is-NativeFocus (Find-NativeUI $closeLabel ([Windows.Automation.ControlType]::Button)) } 'Close button focus'
    Send-NativeKey '{ENTER}'
    $trayChoice = Wait-NativeUI { Find-NativeUI $background ([Windows.Automation.ControlType]::Button) } 'first-close background choice'
    Click-ExactNativeControl $trayChoice 'visible first-close background action'
    try {
        $null = Wait-NativeUI { ![MdlQaBackdrop]::IsWindowVisible($script:nativeQaWindow) } 'same app entered tray'
    } catch {
        $failure = $_
        $stillOpen = $false
        try { $stillOpen = [bool](Find-NativeUI $background ([Windows.Automation.ControlType]::Button)) } catch {}
        $exactForeground = [MdlQaBackdrop]::HasExactForeground($script:nativeQaWindow,$owner)
        Write-Warning "Native background action did not hide original HWND: choice-visible=$stillOpen; foreground-owned=$exactForeground."
        try { Capture-VerifiedDesktop '10-explorer-tray-transition-diagnostic-native' } catch {}
        throw $failure
    }
    foreach ($file in $inputs) { [IO.File]::WriteAllText($file,'synthetic no-upload fixture') }
    $children = @()
    try {
        foreach ($file in $inputs) {
            $info = [Diagnostics.ProcessStartInfo]::new($exe)
            $info.UseShellExecute = $false
            $info.WorkingDirectory = $portable
            $info.Arguments = '--explorer-upload -- "'+$file+'"'
            $info.EnvironmentVariables['LOCALAPPDATA'] = $local
            $children += [Diagnostics.Process]::Start($info)
        }
        foreach ($child in $children) {
            if (!$child.WaitForExit(7000) -or $child.ExitCode -ne 0) { throw 'The packaged Explorer launcher did not exit after handoff.' }
        }
        $null = Wait-NativeUI { [MdlQaBackdrop]::IsWindowVisible($script:nativeQaWindow) } 'original window restored from the tray by Explorer handoff'
        $null = Wait-NativeUI { Find-NativeUI $notUploaded $null } 'explicit no-default, no-upload state in original PID'
        if (![MdlQaBackdrop]::AlwaysOnTop($script:nativeQaWindow)) { throw 'Topmost window style was lost on tray restore.' }

        if ($process.HasExited -or $owner -ne $process.Id) { throw 'Original packaged app instance did not survive Explorer handoff.' }
        Native-Frame '10-explorer-no-default-native'
        Write-Output 'PASS: packaged app accepted two Unicode or spaced Explorer command-line launches into one tray instance, restored that same native window, and asked for a default template without uploading.'
    } finally {
        foreach ($child in $children) {
            if (!$child.HasExited) { try { $child.Kill() } catch {} }
            $child.Dispose()
        }
    }
}

function Set-QANativeTemplateField([string]$Label,[string]$Value,[switch]$QuietValue) {
    $edit = Wait-NativeUI { Find-NativeUI $Label ([Windows.Automation.ControlType]::Edit) } 'synthetic template editor field'
    Optional-ScrollNative $edit
    $edit.SetFocus()
    $null = Wait-NativeUI { Is-NativeFocus $edit } 'focus on synthetic template editor'
    Send-NativeKey '^a'
    Send-NativeKey $Value -QuietValue:$QuietValue
}
function Add-QANativeTemplate([string]$Name,[string]$Suffix) {
    $addLabel = Native-Label @(0x65b0,0x589e,0x6a21,0x677f)
    $saveLabel = Native-Label @(0x4fdd,0x5b58,0x6a21,0x677f)
    $managerBackLabel = Native-Label @(0x8fd4,0x56de,0x8bbe,0x7f6e)
    $add = Wait-NativeUI { Find-NativeUI $addLabel ([Windows.Automation.ControlType]::Button) } 'manager new template button'
    Click-ExactNativeControl $add 'manager new template button'
    Set-QANativeTemplateField (Native-Label @(0x6a21,0x677f,0x540d,0x79f0)) $Name
    Set-QANativeTemplateField (Native-Label @(0x4e0a,0x4f20,0x5730,0x5740)) "https://upload-$Suffix.example.invalid"
    Set-QANativeTemplateField (Native-Label @(0x4e0b,0x8f7d,0x94fe,0x63a5,0x5730,0x5740)) "https://download-$Suffix.example.invalid"
    Set-QANativeTemplateField 'Access Key' "qa-synthetic-$Suffix" -QuietValue
    Set-QANativeTemplateField 'Secret Key' "qa-secret-$Suffix" -QuietValue
    Set-QANativeTemplateField 'Bucket' "qa-bucket-$Suffix"
    $save = Wait-NativeUI { Find-NativeUI $saveLabel ([Windows.Automation.ControlType]::Button) } 'save synthetic template'
    Optional-ScrollNative $save
    $save.SetFocus()
    $null = Wait-NativeUI { Is-NativeFocus $save } 'focus on synthetic Save'
    Send-NativeKey '{ENTER}'
    $null = Wait-NativeUI {
        (Find-NativeUI $managerBackLabel ([Windows.Automation.ControlType]::Button)) -and
        (Find-NativeUI $Name ([Windows.Automation.ControlType]::Button)) -and
        !(Find-NativeUI $saveLabel ([Windows.Automation.ControlType]::Button))
    } 'saving returned to template manager with the new row' 55
}
function Read-QANativeTemplateOrder {
    $cipher = [IO.File]::ReadAllBytes((Join-Path $local 'MinioDropLink/templates.dat'))
    $plain = [Security.Cryptography.ProtectedData]::Unprotect($cipher,$null,[Security.Cryptography.DataProtectionScope]::CurrentUser)
    try {
        $book = [Text.Encoding]::UTF8.GetString($plain) | ConvertFrom-Json
        $names = @($book.Templates | ForEach-Object { $_.Name })
        $defaultId = Property $book 'ExplorerDefaultTemplateId'
        $defaultRow = @($book.Templates | Where-Object { $_.TemplateId -ceq $defaultId })
        # Return only non-sensitive identity and order, not endpoints or fixture credentials.
        $defaultName = if ($defaultRow.Count -eq 1) { $defaultRow[0].Name } else { $null }
        return [pscustomobject]@{Names=$names; DefaultName=$defaultName}
    } finally { [Array]::Clear($plain,0,$plain.Length) }
}
function Test-QANativeCredentialField([string]$Label,[string]$Expected) {
    $edit = Find-NativeUI $Label ([Windows.Automation.ControlType]::Edit)
    if (!$edit -or !$edit.Current.IsEnabled -or
        $edit.GetCurrentPropertyValue([Windows.Automation.AutomationElement]::IsPasswordProperty) -ne $false) {
        return $false
    }
    $pattern = $null
    if (!$edit.TryGetCurrentPattern([Windows.Automation.ValuePattern]::Pattern,[ref]$pattern)) { return $false }
    return [String]::Equals($pattern.Current.Value,$Expected,[StringComparison]::Ordinal)
}
function Assert-QANativeNoCredentialsOutsideEditor {
    foreach ($label in @('Access Key','Secret Key')) {
        if (Find-NativeUI $label ([Windows.Automation.ControlType]::Edit)) {
            throw 'An edit control for template credentials remained reachable outside its editor.'
        }
    }
    foreach ($label in @('qa-synthetic-a','qa-secret-a','qa-synthetic-b','qa-secret-b')) {
        if (Find-NativeUI $label $null) { throw 'A synthetic credential leaked into non-editor accessible text.' }
    }
}
function Open-QANativeSavedTemplate([string]$Name,[string]$Suffix) {
    $editor = Native-Label @(0x7f16,0x8f91,0x6a21,0x677f)
    $row = Wait-NativeUI { Find-NativeUI $Name ([Windows.Automation.ControlType]::Button) } 'saved synthetic template manager row'
    Click-ExactNativeControl $row 'saved synthetic template editor'
    $null = Wait-NativeUI {
        (Find-NativeUI $editor $null) -and
        (Test-QANativeCredentialField 'Access Key' "qa-synthetic-$Suffix") -and
        (Test-QANativeCredentialField 'Secret Key' "qa-secret-$Suffix")
    } 'saved editor exposes only this synthetic template in enabled plaintext fields' 65
    foreach ($label in @('Access Key','Secret Key')) {
        $field = Find-NativeUI $label ([Windows.Automation.ControlType]::Edit)
        Optional-ScrollNative $field
        $field.SetFocus()
        $null = Wait-NativeUI { (Is-NativeFocus $field) -and (Is-NativeVisibleRect $field) } 'saved credential field is visible and keyboard focusable'
    }
}
function Return-QANativeSavedTemplate {
    $labelBack = Native-Label @(0x8fd4,0x56de)
    $managerBackLabel = Native-Label @(0x8fd4,0x56de,0x8bbe,0x7f6e)
    $back = Wait-NativeUI { Find-NativeUI $labelBack ([Windows.Automation.ControlType]::Button) } 'back from synthetic credential editor'
    Click-ExactNativeControl $back 'back from synthetic credential editor'
    $null = Wait-NativeUI { Find-NativeUI $managerBackLabel ([Windows.Automation.ControlType]::Button) } 'manager after closing the saved editor'
    Assert-QANativeNoCredentialsOutsideEditor
}
function Verify-NativeTemplateCredentials {
    # The native capture process owns a private runtime profile, not the
    # runner's regular profile. Only the two synthetic records above are read.
    if ($env:RUNNER_ENVIRONMENT -ne 'github-hosted') {
        throw 'Credential UIA checks are permitted only in a disposable GitHub-hosted Windows runner.'
    }
    Assert-QANativeNoCredentialsOutsideEditor
    Open-QANativeSavedTemplate 'CI Alpha' 'a'
    Return-QANativeSavedTemplate
    Open-QANativeSavedTemplate 'CI Bravo' 'b'
    Return-QANativeSavedTemplate
    $managerBackLabel = Native-Label @(0x8fd4,0x56de,0x8bbe,0x7f6e)
    $managerEntry = Native-Label @(0x6a21,0x677f,0x7ba1,0x7406)
    $out = Wait-NativeUI { Find-NativeUI $managerBackLabel ([Windows.Automation.ControlType]::Button) } 'back from template manager'
    Click-ExactNativeControl $out 'back from template manager'
    $in = Wait-NativeUI { Find-NativeUI $managerEntry ([Windows.Automation.ControlType]::Button) } 'return to the template manager'
    Assert-QANativeNoCredentialsOutsideEditor
    Click-ExactNativeControl $in 'return to the template manager'
    Open-QANativeSavedTemplate 'CI Alpha' 'a'
    Return-QANativeSavedTemplate
    # Intentionally no screenshot while the credentials are visible.
    Write-Output 'PASS: native UIA switched saved template A to B and reopened A; only the active saved editor displayed its enabled plaintext fields. The manager and settings did not expose these fixture values.'
}
function Get-QAHomeButton([string]$Label) {
    return Wait-NativeUI {
        $n=Find-NativeUI $Label ([Windows.Automation.ControlType]::Button)
        if (Is-NativeVisibleRect $n) { $n }
    } 'visible known control in the synthetic Home layout'
}
function Assert-NativeInk([string]$Frame,[string]$Kind,$Rect,$App,[double]$Scale,[switch]$Accent,[switch]$Dots) {
    $ink=[MdlQaBackdrop]::ReadInk((Join-Path $out "$Frame.png"),$App,$Rect.Left,$Rect.Top,$Rect.Right,$Rect.Bottom,$Scale,[bool]$Accent)
    if (!$ink -or $ink.Pixels -lt 4 -or $ink.Width/$Scale -lt 4 -or $ink.Width/$Scale -gt 27 -or
        [Math]::Abs($ink.CenterX-($Rect.Left+$Rect.Width/2))/$Scale -gt 4 -or
        [Math]::Abs($ink.CenterY-($Rect.Top+$Rect.Height/2))/$Scale -gt 6 -or ($Dots -and $ink.Groups -ne 3)) {
        $counts=if ($ink) {"pixels=$($ink.Pixels); groups=$($ink.Groups); width=$([Math]::Round($ink.Width/$Scale,1)); dx=$([Math]::Round(($ink.CenterX-($Rect.Left+$Rect.Width/2))/$Scale,1))"} else {'no controlled pixel crop'}
        throw "Native $Kind visible glyph was not centered/recognizable in $Frame ($counts)."
    }
    return [pscustomobject]@{kind=$Kind; pixels=$ink.Pixels; groups=$ink.Groups; widthDip=[Math]::Round($ink.Width/$Scale,2);
        centerDeltaDip=[Math]::Round(($ink.CenterX-($Rect.Left+$Rect.Width/2))/$Scale,2)}
}
function Get-QARecentRowBounds {
    $label=Native-Label @(0x6700,0x8fd1,0x5b8c,0x6210)
    $root=[Windows.Automation.AutomationElement]::FromHandle($script:nativeQaWindow)
    $cond=[Windows.Automation.PropertyCondition]::new([Windows.Automation.AutomationElement]::NameProperty,$label)
    $nodes=$root.FindAll([Windows.Automation.TreeScope]::Descendants,$cond)
    for($i=0;$i -lt [Math]::Min(6,$nodes.Count);$i++){
        $node=$nodes[$i]
        if (!(Is-NativeVisibleRect $node) -or !(Find-NativeUI 'QA-link-9.txt' $null -within $node)) { continue }
        $list=$node.Current.BoundingRectangle
        if($list.Width -ge 100){return $list}
    }
    return $null
}
function Test-QAConfiguredHomeSnapshot([string]$Theme,[string]$Phase,[string]$RouteLabel) {
    $expanded=$Phase -eq 'expanded'
    $expectedWidth=if ($expanded) { 430 } else { 232 }
    $null=Wait-NativeUI { Native-WidthMatches $expectedWidth } 'settled configured native Home dimensions' 65
    $frame="13-home-$Theme-$Phase-native"
    Native-Frame $frame | Out-Host
    Assert-NativeBrandEdge $frame
    $app=[MdlQaBackdrop]::AppBounds($script:nativeQaWindow)
    $scale=[MdlQaBackdrop]::WindowDpi($script:nativeQaWindow)/96.0
    $dropLabel=Native-Label @(0x62d6,0x5165,0x6587,0x4ef6,0x6216,0x70b9,0x51fb,0x9009,0x62e9)
    $drop=(Get-QAHomeButton $dropLabel).Current.BoundingRectangle
    $expandLabel=Native-Label @(0x5c55,0x5f00,0x6700,0x8fd1,0x8bb0,0x5f55)
    $collapseLabel=Native-Label @(0x6536,0x8d77,0x6700,0x8fd1,0x8bb0,0x5f55)
    $fullLabel=Native-Label @(0x67e5,0x770b,0x5168,0x90e8,0x5386,0x53f2,0x8bb0,0x5f55)
    $foldLabel=if($expanded){$collapseLabel}else{$expandLabel}
    $toggle=(Get-QAHomeButton $foldLabel).Current.BoundingRectangle
    $footerGapDip=if(!$expanded){Measure-NativeCompactFooterGap $app $toggle $scale $frame}else{$null}
    $footerRight=$toggle.Right
    if($expanded){
        $history=(Get-QAHomeButton $fullLabel).Current.BoundingRectangle
        if([Math]::Abs($history.Width/$scale-46) -gt 2.5 -or ($history.Left-$toggle.Right)/$scale -lt 4 -or
            [Math]::Abs(($history.Top+$history.Height/2)-($toggle.Top+$toggle.Height/2))/$scale -gt 3){
            throw 'The independent 46-DIP history action and disclosure must share one footer row.'
        }
        $footerRight=$history.Right
    } elseif(Is-NativeVisibleRect (Find-NativeUI $fullLabel ([Windows.Automation.ControlType]::Button))){
        throw 'The independent history action was visible while the drawer was closed.'
    }
    if([Math]::Abs(($toggle.Left-$drop.Left)/$scale) -gt 2.5 -or [Math]::Abs(($footerRight-$drop.Right)/$scale) -gt 2.5){
        throw "Native $Phase footer and drop zone do not share their inner edges."
    }
    $row=Get-QARecentRowBounds
    if($row){
        if([Math]::Abs(($row.Left-$drop.Left)/$scale) -gt 2.5 -or [Math]::Abs(($row.Right-$drop.Right)/$scale) -gt 2.5){
            throw "Native $Phase history and drop zone do not share their inner edges."
        }
    } else {
        Write-Host "LIMIT: $frame UIA did not expose the history list container. Its rendered rows are in the native screenshot; their exact edges were not automatically asserted."
    }
    $glyph=@((Assert-NativeInk $frame 'upload mark' $drop $app $scale -Accent),
            (Assert-NativeInk $frame 'footer mark' $toggle $app $scale -Dots:(!$expanded)))
    $actions=[ordered]@{
        template=$RouteLabel
        activity=(Native-Label @(0x67e5,0x770b,0x4e0a,0x4f20,0x8fdb,0x5ea6))
        pin=(Native-Label @(0x7a97,0x53e3,0x7f6e,0x9876))
        settings=(Native-Label @(0x8bbe,0x7f6e))
        minimize=(Native-Label @(0x6700,0x5c0f,0x5316))
        close=(Native-Label @(0x5173,0x95ed))
    }
    $byName=[ordered]@{}
    $previous=$null
    foreach($key in $actions.Keys){
        $current=(Get-QAHomeButton $actions[$key]).Current.BoundingRectangle
        if(($current.Top-$app.Top)/$scale -gt 43 -or $current.Bottom -gt $drop.Top -or
            ($previous -and ($current.Left -lt $previous.Right-1 -or
                [Math]::Abs(($current.Top+$current.Height/2)-($previous.Top+$previous.Height/2))/$scale -gt 2.5))){
            throw "Native $Phase title action $key wraps, overlaps, or sits off the shared row."
        }
        $byName[$key]=[Math]::Round(($app.Right-$current.Right)/$scale,2)
        $glyph+=Assert-NativeInk $frame "titlebar $key" $current $app $scale
        $previous=$current
    }
    if($byName.close -lt 5 -or $byName.close -gt 16){
        throw "Native $Phase close control is not in the right chrome gutter."
    }
    $luma=Header-Lightness $frame
    if(($Theme -eq 'light' -and $luma -lt 140) -or ($Theme -eq 'dark' -and $luma -gt 125)){
        throw "Native captured $Phase frame did not show the requested $Theme palette ($luma)."
    }
    $report=[pscustomobject]@{theme=$Theme;phase=$Phase;widthPx=$app.Width;heightPx=$app.Height;scale=$scale;
        historyEdgesVerified=[bool]$row;footerGapDip=$footerGapDip;rightActionOffsetsDip=$byName;glyphs=$glyph}
    $report | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath (Join-Path $out "$frame.json") -Encoding UTF8
    Write-Host "PASS: packaged native $Theme $Phase Home at $expectedWidth DIP, checked footer/drop alignment, actual centered marks, and six painted titlebar actions."
    return $report
}
function Verify-QAConfiguredHomeLayouts([string]$Theme,[string]$RouteLabel) {
    if(!$HistoryFixture){Write-Host 'LIMIT: no recent-record fixture supplied; configured Home drawer layouts not measured.';return}
    Assert-QANativeNoCredentialsOutsideEditor
    $fold=Test-QAConfiguredHomeSnapshot $Theme 'compact' $RouteLabel
    $expandLabel=Native-Label @(0x5c55,0x5f00,0x6700,0x8fd1,0x8bb0,0x5f55)
    $collapseLabel=Native-Label @(0x6536,0x8d77,0x6700,0x8fd1,0x8bb0,0x5f55)
    Click-ExactNativeControl (Get-QAHomeButton $expandLabel) 'configured footer opens recent history'
    $wide=Test-QAConfiguredHomeSnapshot $Theme 'expanded' $RouteLabel
    Click-ExactNativeControl (Get-QAHomeButton $collapseLabel) 'configured footer closes recent history'
    $closed=Test-QAConfiguredHomeSnapshot $Theme 'reclosed' $RouteLabel
    foreach($key in $fold.rightActionOffsetsDip.Keys){
        if([Math]::Abs($fold.rightActionOffsetsDip[$key]-$wide.rightActionOffsetsDip[$key]) -gt 2.5 -or
            [Math]::Abs($fold.rightActionOffsetsDip[$key]-$closed.rightActionOffsetsDip[$key]) -gt 2.5){
            throw "Native $Theme titlebar $key does not keep its right-edge anchor through expansion and closing."
        }
    }
    if([Math]::Abs($fold.heightPx-$closed.heightPx) -gt 3){throw 'Configured Home did not recover its prior height.'}
}
function Set-QAHomeLightTheme {
    $settingsLabel=Native-Label @(0x8bbe,0x7f6e)
    $generalLabel=Native-Label @(0x901a,0x7528)
    $labelBack=Native-Label @(0x8fd4,0x56de)
    $labelTheme=Native-Label @(0x5916,0x89c2)
    $labelSystem=Native-Label @(0x8ddf,0x968f,0x7cfb,0x7edf)
    $labelLight=Native-Label @(0x6d45,0x8272)
    $labelDark=Native-Label @(0x6697,0x8272)
    $labelAbout=Native-Label @(0x5173,0x4e8e)
    Click-ExactNativeControl (Get-QAHomeButton $settingsLabel) 'settings to switch the synthetic Home palette'
    Click-ExactNativeControl (Get-QAHomeButton $generalLabel) 'General to switch the synthetic Home palette'
    $null=Open-NativeThemePicker
    Send-NativeKey '{HOME}'
    Send-NativeKey '{DOWN}'
    Send-NativeKey '{ENTER}'
    $null=Wait-NativeUI { Native-ClosedPicker } 'light theme selection returns focus in General'
    Click-ExactNativeControl (Get-QAHomeButton $labelBack) 'General back after light theme'
    $null=Wait-NativeUI { Current-AboutButton } 'settings landing after applying light theme'
    Click-ExactNativeControl (Get-QAHomeButton $labelBack) 'Home after light theme'
}
function Assert-QATransferFrames([string]$Prefix,[int]$Count,$App,$IdleRect) {
    # Compare only the real idle panel content, excluding the trigger/hover
    # pixels. Native capture inputs were guarded by the same exact HWND/PID.
    $x=[int][Math]::Floor($IdleRect.Left-$App.Left)
    $y=[int][Math]::Floor($IdleRect.Top-$App.Top)
    $w=[int][Math]::Ceiling($IdleRect.Width)
    $h=[int][Math]::Ceiling($IdleRect.Height)
    $metric=[MdlQaBackdrop]::TransitionMix($Prefix,$Count,$x,$y,$w,$h)
    if(!$metric -or $metric.SignalPixels -lt 8){
        Write-Host 'LIMIT: the idle panel did not supply enough changed pixels at its known screen bounds for transition measurement.'
    } elseif($metric.DistinctSteps -lt 2) {
        Write-Host ("LIMIT: sampled compositor endpoints differ but intermediate states could not be separated (samples={0}; peakGapMs={1}; signal pixels={2}); not proof of smooth motion." -f
            $metric.DistinctSteps,$metric.PeakGap,$metric.SignalPixels)
    } else {
        Write-Host ("PASS: actual idle-panel compositor trace found {0} distinct intermediate paint levels (10 to 90 percent between stable endpoints; signal pixels={1}; peakGapMs={2})." -f
            $metric.DistinctSteps,$metric.SignalPixels,$metric.PeakGap)
    }
}
function Verify-QAIdleTransfer([string]$Theme) {
    $openLabel=Native-Label @(0x67e5,0x770b,0x4e0a,0x4f20,0x8fdb,0x5ea6)
    $closeLabel=Native-Label @(0x6536,0x8d77,0x4e0a,0x4f20,0x8fdb,0x5ea6)
    $idleLabel=Native-Label @(0x6682,0x65e0,0x4e0a,0x4f20)
    $null=Wait-NativeUI { Native-WidthMatches 232 } 'settled configured Home before opening idle progress'
    Native-Frame "13-home-$Theme-idle-transfer-before-native"
    $p=$script:nativeQaWindow
    $before=[MdlQaBackdrop]::AppBounds($p)
    $count=26
    $openPrefix=Join-Path $out "14-transfer-$Theme-open"
    $closePrefix=Join-Path $out "14-transfer-$Theme-close"
    $trigger=Get-QAHomeButton $openLabel
    $r=$trigger.Current.BoundingRectangle
    if(![MdlQaBackdrop]::RecordExact($p,$process.Id,[int]($r.Left+$r.Width/2),[int]($r.Top+$r.Height/2),$openPrefix,$false,$count)){
        throw 'Opening progress was not captured in the same foreground HWND at fixed position and size.'
    }
    $idle=Wait-NativeUI { $n=Find-NativeUI $idleLabel $null; if(Is-NativeVisibleRect $n){$n} } 'configured idle transfer shows no uploads'
    $idleRect=$idle.Current.BoundingRectangle
    Native-Frame "13-home-$Theme-idle-transfer-native"
    if([MdlQaBackdrop]::AppBounds($p) -ne $before){throw 'Opening progress resized or moved the Home HWND.'}
    $null=Get-QAHomeButton $closeLabel
    if(![MdlQaBackdrop]::RecordExact($p,$process.Id,0,0,$closePrefix,$true,$count)){
        throw 'Dismissing progress with Escape was not captured in the same foreground HWND at fixed position and size.'
    }
    $null=Wait-NativeUI {
        $trigger=Find-NativeUI $openLabel ([Windows.Automation.ControlType]::Button)
        (Is-NativeVisibleRect $trigger) -and !(Is-NativeVisibleRect (Find-NativeUI $idleLabel $null))
    } 'Escape closes the overlay without leaving Home'
    Native-Frame "13-home-$Theme-idle-transfer-closed-native"
    if([MdlQaBackdrop]::AppBounds($p) -ne $before){throw 'Closing progress resized or moved the Home HWND.'}
    Assert-QATransferFrames $openPrefix $count $before $idleRect
    Assert-QATransferFrames $closePrefix $count $before $idleRect
}
function Verify-NativeTemplateManager {
    # Run after the no-default Explorer QA, which must see an untouched empty
    # profile. No template below can reach a network: endpoints are .invalid
    # and this phase invokes only settings controls, never a transfer action.
    $managerBackLabel = Native-Label @(0x8fd4,0x56de,0x8bbe,0x7f6e)
    $null = Wait-NativeUI { Find-NativeUI $managerBackLabel ([Windows.Automation.ControlType]::Button) } 'Explorer no-default setup opens template manager directly'
    Add-QANativeTemplate 'CI Alpha' 'a'
    Add-QANativeTemplate 'CI Bravo' 'b'
    $first = Read-QANativeTemplateOrder
    if ($first.Names.Count -ne 2 -or $first.DefaultName) {
        throw 'Saving two named templates did not preserve the explicit unset default.'
    }
    $firstName = $first.Names[0]
    $secondName = $first.Names[1]
    $defaultLabel = Native-Label @(0x8bbe,0x4e3a,0x9ed8,0x8ba4)
    $defaultButton = Wait-NativeUI { Find-NativeUI $defaultLabel ([Windows.Automation.ControlType]::Button) } 'first template explicit default button'
    Click-ExactNativeControl $defaultButton 'set first template as default'
    $null = Wait-NativeUI { (Read-QANativeTemplateOrder).DefaultName -ceq $firstName } 'explicit first default saved into DPAPI'
    $pin = (Native-Label @(0x5c06,0x20)) + $secondName + (Native-Label @(0x20,0x7f6e,0x9876,0x5e76,0x8bbe,0x4e3a,0x9ed8,0x8ba4))
    $secondButton = Wait-NativeUI { Find-NativeUI $pin ([Windows.Automation.ControlType]::Button) } 'promote second template action'
    Click-ExactNativeControl $secondButton 'promote second template and set default'
    $null = Wait-NativeUI {
        $meta = Read-QANativeTemplateOrder
        $top = Find-NativeUI $secondName ([Windows.Automation.ControlType]::Button)
        $next = Find-NativeUI $firstName ([Windows.Automation.ControlType]::Button)
        ($meta.Names -join ',') -ceq "$secondName,$firstName" -and $meta.DefaultName -ceq $secondName -and
        $top -and $next -and $top.Current.BoundingRectangle.Top -lt $next.Current.BoundingRectangle.Top
    } 'promoted row visibly first and protected default follows exact order'
    Wait-NativeFixedSettings 'Populated template manager'
    Native-Frame '10-template-order-default-native'
    Assert-NativeBrandEdge '10-template-order-default-native'
    $move = (Native-Label @(0x4e0b,0x79fb,0x20)) + $secondName
    $down = Wait-NativeUI { Find-NativeUI $move ([Windows.Automation.ControlType]::Button) } 'move-down action on promoted template'
    Click-ExactNativeControl $down 'move the promoted template back down'
    $null = Wait-NativeUI {
        $meta = Read-QANativeTemplateOrder
        ($meta.Names -join ',') -ceq "$firstName,$secondName" -and $meta.DefaultName -ceq $firstName
    } 'moving the first row down persists the new first template as default'
    Write-Output 'PASS: native editor saved two disposable templates back to their manager; no implicit default on save, explicit default, promotion and move-down preserve rendered order and the DPAPI default identity.'
    Verify-NativeTemplateCredentials

    # The actual configured compact screen exposes the template in the
    # titlebar, never in the drop target. No synthetic upload is invoked.
    $managerBack = Wait-NativeUI { Find-NativeUI $managerBackLabel ([Windows.Automation.ControlType]::Button) } 'manager back before configured Home'
    Click-ExactNativeControl $managerBack 'return to settings after fixture setup'
    $goHomeLabel = Native-Label @(0x8fd4,0x56de)
    $goHome = Wait-NativeUI { Find-NativeUI $goHomeLabel ([Windows.Automation.ControlType]::Button) } 'settings back before configured Home'
    Click-ExactNativeControl $goHome 'return to configured compact Home'
    $uploadRouteLabel=(Native-Label @(0x4e0a,0x4f20,0x6a21,0x677f,0xff1a)) + 'CI Alpha ' + [char]0x00b7 + ' qa-bucket-a'
    $dropLabel=Native-Label @(0x62d6,0x5165,0x6587,0x4ef6,0x6216,0x70b9,0x51fb,0x9009,0x62e9)
    $route = Wait-NativeUI { $el=Find-NativeUI $uploadRouteLabel ([Windows.Automation.ControlType]::Button) -Focusable; if (Is-NativeVisibleRect $el) { $el } } 'template icon in configured compact titlebar'
    $drop = Wait-NativeUI { $el=Find-NativeUI $dropLabel ([Windows.Automation.ControlType]::Button); if (Is-NativeVisibleRect $el) { $el } } 'configured upload target'
    if ($route.Current.BoundingRectangle.Bottom -gt $drop.Current.BoundingRectangle.Top) {
        throw 'The template selector overlaps the compact upload box.'
    }
    Native-Frame '11-configured-compact-home-native'
    Assert-NativeBrandEdge '11-configured-compact-home-native'
    Click-ExactNativeControl $route 'titlebar template selector'
    $null = Wait-NativeUI {
        $picker=Find-NativeUI $uploadRouteLabel ([Windows.Automation.ControlType]::List)
        if (Is-NativeVisibleRect $picker) { $picker }
    } 'valid template popup in configured compact native surface'
    Native-Frame '11-configured-compact-template-menu-native'
    Send-NativeKey '{ESC}'
    $null=Wait-NativeUI { !(Find-NativeUI $uploadRouteLabel ([Windows.Automation.ControlType]::List)) } 'configured Home dismissed its template listbox'
    Write-Output 'PASS: configured compact Home keeps the template icon completely above the upload box; the genuine Windows WebView2 opens its listbox inside the native outer bounds.'
    Verify-QAConfiguredHomeLayouts 'dark' $uploadRouteLabel
    Verify-QAIdleTransfer 'dark'
    Set-QAHomeLightTheme
    Verify-QAConfiguredHomeLayouts 'light' $uploadRouteLabel
    Verify-QAIdleTransfer 'light'
    Write-Output 'LIMIT: these native screenshots exercise configured idle and drawer states; this fixture never starts an active upload, and this is not mixed-monitor or actual desktop Acrylic validation.'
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
    private int split = int.MinValue;
    [DllImport("dwmapi.dll")] private static extern int DwmFlush();
    [DllImport("winmm.dll")] private static extern uint timeBeginPeriod(uint milliseconds);
    [DllImport("winmm.dll")] private static extern uint timeEndPeriod(uint milliseconds);
    public static bool CaptureSplit(IntPtr handle,int pid,string prefix) {
        if(instance==null || !FocusExact(handle,pid))return false;
        var app=AppBounds(handle);
        var area=Rectangle.Inflate(app,6,6);
        if(app.Width<160 || app.Height<80 || !Screen.PrimaryScreen.WorkingArea.Contains(area))return false;
        var csv=new System.Collections.Generic.List<string>();
        csv.Add("phase,x_screen,y_screen,r,g,b,split_screen_x,x_app,y_app");
        try {
            for(int phase=0;phase<2;phase++){
                int edge=app.Left+(phase==0?app.Width*3/8:app.Width*5/8);
                instance.Invoke((Action)(() => { instance.split=edge; instance.Refresh(); }));
                DwmFlush(); Thread.Sleep(350);
                if(!HasExactForeground(handle,pid)||AppBounds(handle)!=app)return false;
                using(var frame=new Bitmap(area.Width,area.Height)){
                    using(var g=Graphics.FromImage(frame)){g.CopyFromScreen(area.Location,Point.Empty,area.Size);}
                    // Verify that a sharp synthetic reference is really visible above the app.
                    if(frame.GetPixel(2,0).R>30 || frame.GetPixel(frame.Width-3,0).R<225)return false;
                    frame.Save(prefix+"-"+phase+".png",ImageFormat.Png);
                    foreach(int y in new[]{-6,0,1,3,7,12,18,24,30,36,48,60}){
                        for(int x=-6;x<app.Width+6;x++){
                            var c=frame.GetPixel(x+6,y+6);
                            csv.Add(phase+","+(app.Left+x)+","+(app.Top+y)+","+c.R+","+c.G+","+c.B+","+edge+","+x+","+y);
                        }
                    }
                }
            }
            System.IO.File.WriteAllLines(prefix+".csv",csv.ToArray());
            return true;
        } finally { instance.Invoke((Action)(() => { instance.split=int.MinValue; instance.Refresh(); })); }
    }
    private static volatile bool available;
    [StructLayout(LayoutKind.Sequential)] private struct RECT { public int left, top, right, bottom; }
    [StructLayout(LayoutKind.Sequential)] private struct POINT { public int x, y; }
    [DllImport("user32.dll")] private static extern IntPtr WindowFromPoint(POINT point);
    [DllImport("user32.dll")] private static extern bool SetCursorPos(int x,int y);
    [DllImport("user32.dll")] private static extern bool GetCursorPos(out POINT point);
    [DllImport("user32.dll",CharSet=CharSet.Unicode)] private static extern int GetClassName(IntPtr window,System.Text.StringBuilder name,int capacity);
    [DllImport("user32.dll")] private static extern void mouse_event(uint flags,uint dx,uint dy,uint data,UIntPtr extraInfo);
    [DllImport("user32.dll")] private static extern void keybd_event(byte vk,byte scan,uint flags,UIntPtr extraInfo);
    [DllImport("user32.dll")] private static extern bool GetWindowRect(IntPtr window, out RECT r);
    [DllImport("user32.dll")] private static extern bool SetForegroundWindow(IntPtr window);
    [DllImport("user32.dll")] private static extern bool SetWindowPos(IntPtr h, IntPtr after, int x, int y, int cx, int cy, uint flags);
    [DllImport("user32.dll")] private static extern IntPtr GetForegroundWindow();
    [DllImport("user32.dll")] private static extern uint GetDpiForWindow(IntPtr handle);
    [DllImport("user32.dll",EntryPoint="GetClipboardSequenceNumber")] public static extern uint ClipboardSequence();
    [DllImport("user32.dll",EntryPoint="SystemParametersInfoW")] private static extern bool GetMotion(uint action,uint param,out int value,uint flags);
    [DllImport("user32.dll",EntryPoint="SystemParametersInfoW")] private static extern bool SetMotion(uint action,uint param,IntPtr value,uint flags);
    public static int ClientMotion() {
        int isOn; return GetMotion(0x1042,0,out isOn,0)?(isOn!=0?1:0):-1;
    }
    public static bool SetClientMotion(bool isOn) {
        // Broadcast in this disposable desktop only, without SPIF_UPDATEINIFILE.
        return SetMotion(0x1043,0,isOn?new IntPtr(1):IntPtr.Zero,2)&&ClientMotion()==(isOn?1:0);
    }
    [DllImport("user32.dll")] private static extern IntPtr GetAncestor(IntPtr window,uint flags);
    [DllImport("user32.dll")] private static extern uint GetWindowThreadProcessId(IntPtr window,out uint processId);
    [DllImport("user32.dll", EntryPoint="GetWindowLongPtrW")] private static extern IntPtr GetWindowLongPtr(IntPtr handle,int index);
    private sealed class DrawerFrame {
        public Bitmap Image;
        public long Milliseconds;
        public Rectangle Bounds;
    }
    [DllImport("user32.dll")] private static extern IntPtr GetTopWindow(IntPtr window);
    [DllImport("user32.dll")] private static extern IntPtr GetWindow(IntPtr window,uint command);
    private static bool NoOtherVisibleWindow(Rectangle area,IntPtr app,IntPtr backdrop) {
        // Conservative z-order exclusion also rejects foreign windows too
        // small to be detected by the regular synthetic hit-test grid.
        var win=GetTopWindow(IntPtr.Zero);
        for(int hops=0;win!=IntPtr.Zero && hops<512;hops++) {
            if(win==backdrop)return true;
            if(win!=app && IsWindowVisible(win) && AppBounds(win).IntersectsWith(area))return false;
            win=GetWindow(win,2); // GW_HWNDNEXT, lower in z order
        }
        return false;
    }
    private static void TryDrawerFrame(System.Collections.Generic.List<DrawerFrame> frames,IntPtr handle,int pid,IntPtr backdrop,Rectangle bounds,long time) {
        Bitmap image=null;
        try {
            var area=Rectangle.Inflate(bounds,6,6);
            if(backdrop==IntPtr.Zero || area.Width<100 || area.Height<60 || area.Width>1200 || area.Height>1000 ||
                !Screen.PrimaryScreen.WorkingArea.Contains(area) || !HasExactForeground(handle,pid) ||
                AppBounds(handle)!=bounds || !NoOtherVisibleWindow(area,handle,backdrop) || !OwnedCrop(area,handle,backdrop)) return;
            image=new Bitmap(area.Width,area.Height);
            using(var dc=Graphics.FromImage(image))dc.CopyFromScreen(area.Location,Point.Empty,area.Size);
            if(!HasExactForeground(handle,pid) || AppBounds(handle)!=bounds || !NoOtherVisibleWindow(area,handle,backdrop) || !OwnedCrop(area,handle,backdrop)) return;
            int w=image.Width,h=image.Height;
            if(!Known(image.GetPixel(0,0))||!Known(image.GetPixel(w-1,0))||!Known(image.GetPixel(0,h-1))||
                !Known(image.GetPixel(w-1,h-1))||Known(image.GetPixel(w/2,h/2))) return;
            frames.Add(new DrawerFrame{Image=image,Milliseconds=time,Bounds=bounds});
            image=null;
        } catch(Exception) {
            // Drawing is optional, unlike actual native size and UIA checks.
        } finally {if(image!=null)image.Dispose();}
    }
    public static int EnterAndSampleSize(IntPtr handle,int expectedProcess,string csvFile,string framePrefix) {
        return EnterAndSampleSize(handle,expectedProcess,csvFile,framePrefix,-1,-1);
    }
    public static int EnterAndSampleSize(IntPtr handle,int expectedProcess,string csvFile,string framePrefix,int clickX,int clickY) {
        if(!HasExactForeground(handle,expectedProcess))return 0;
        var bounds=AppBounds(handle);
        if(bounds.IsEmpty)return 0;
        var work=Screen.FromHandle(handle).WorkingArea;
        var sizes=new System.Collections.Generic.HashSet<int>();
        var rows=new System.Collections.Generic.List<string>();
        rows.Add("milliseconds,x,y,width,height");
        var frames=new System.Collections.Generic.List<DrawerFrame>();
        IntPtr backdrop=IntPtr.Zero;
        if(framePrefix!=null && framePrefix.Length!=0 && instance!=null && Ready.WaitOne(0) &&
            System.Environment.GetEnvironmentVariable("GITHUB_ACTIONS")=="true" &&
            System.Environment.GetEnvironmentVariable("RUNNER_ENVIRONMENT")=="github-hosted") {
            try {backdrop=(IntPtr)instance.Invoke((Func<IntPtr>)(()=>instance.Handle));} catch(Exception){}
        }
        if(backdrop!=IntPtr.Zero) {
            if(ParkOwnedPointer(handle,expectedProcess,backdrop,true))Thread.Sleep(90);
            TryDrawerFrame(frames,handle,expectedProcess,backdrop,bounds,-1);
        }
        bool precise=timeBeginPeriod(1)==0;
        try {
            if(!HasExactForeground(handle,expectedProcess))return 0;
            long nextFrame=20;
            var watch=System.Diagnostics.Stopwatch.StartNew();
            if(clickX>=0 && clickY>=0) {
                if(!ClickExact(handle,expectedProcess,clickX,clickY))return 0;
                if(backdrop!=IntPtr.Zero)ParkOwnedPointer(handle,expectedProcess,backdrop,true);
            } else {
                keybd_event(0x0d,0,0,UIntPtr.Zero);keybd_event(0x0d,0,2,UIntPtr.Zero);
            }
            do {
                if(!HasExactForeground(handle,expectedProcess))return 0;
                var r=AppBounds(handle);
                if(r.IsEmpty||!work.Contains(r))return 0;
                sizes.Add(r.Width);
                long elapsed=watch.ElapsedMilliseconds;
                rows.Add(elapsed+","+r.X+","+r.Y+","+r.Width+","+r.Height);
                if(backdrop!=IntPtr.Zero && elapsed>=nextFrame && elapsed<=350 && frames.Count<9) {
                    nextFrame=elapsed+40;
                    TryDrawerFrame(frames,handle,expectedProcess,backdrop,r,elapsed);
                }
                Thread.Sleep(8);
            } while(watch.ElapsedMilliseconds<460);
            System.IO.File.WriteAllLines(csvFile,rows.ToArray());
            if(backdrop!=IntPtr.Zero) {
                TryDrawerFrame(frames,handle,expectedProcess,backdrop,AppBounds(handle),watch.ElapsedMilliseconds);
                for(int k=0;k<frames.Count;k++) {
                    var f=frames[k]; var r=f.Bounds;
                    var time=f.Milliseconds<0?"before":f.Milliseconds.ToString("D3")+"ms";
                    var file=framePrefix+"-"+k.ToString("D2")+"-"+time+"-"+r.X+"_"+r.Y+"-"+r.Width+"x"+r.Height+".png";
                    try { f.Image.Save(file,ImageFormat.Png); }
                    catch(Exception) { try {System.IO.File.Delete(file);}catch(Exception){} }
                }
            }
            return sizes.Count;
        } finally {
            if(precise)timeEndPeriod(1);
            foreach(var frame in frames)frame.Image.Dispose();
        }
    }
    public static bool AlwaysOnTop(IntPtr handle) { return (GetWindowLongPtr(handle,-20).ToInt64()&8L)!=0; }
    public static uint WindowDpi(IntPtr handle) { return GetDpiForWindow(handle); }
    [DllImport("user32.dll")] public static extern bool IsWindowVisible(IntPtr handle);
    public static Rectangle AppBounds(IntPtr handle) {
        RECT r;
        return GetWindowRect(handle,out r)?Rectangle.FromLTRB(r.left,r.top,r.right,r.bottom):Rectangle.Empty;
    }
    public static bool HasExactForeground(IntPtr handle,int expectedProcess) {
        if(handle==IntPtr.Zero)return false;
        IntPtr foreground=GetForegroundWindow();
        if(foreground==IntPtr.Zero || GetAncestor(foreground,2)!=handle)return false;
        uint owner;
        GetWindowThreadProcessId(handle,out owner);
        return owner==(uint)expectedProcess;
    }
    public static bool ClickExact(IntPtr handle,int expectedProcess,int x,int y) {
        var p=new POINT { x=x, y=y };
        if(!HasExactForeground(handle,expectedProcess) || !AppBounds(handle).Contains(x,y) || !SetCursorPos(x,y))return false;
        var child=WindowFromPoint(p);
        if(child==IntPtr.Zero || GetAncestor(child,2)!=handle || !HasExactForeground(handle,expectedProcess))return false;
        mouse_event(0x0002,0,0,0,UIntPtr.Zero);
        mouse_event(0x0004,0,0,0,UIntPtr.Zero);
        return true;
    }
    public static bool MoveExact(IntPtr handle,int expectedProcess,int x,int y) {
        var p=new POINT { x=x, y=y };
        if(!HasExactForeground(handle,expectedProcess) || !AppBounds(handle).Contains(x,y))return false;
        var child=WindowFromPoint(p);
        if(child==IntPtr.Zero || GetAncestor(child,2)!=handle || !SetCursorPos(x,y))return false;
        return HasExactForeground(handle,expectedProcess) && TopWindowAt(x,y)==handle;
    }
    public static bool RightClickExact(IntPtr handle,int expectedProcess,int x,int y) {
        if(!MoveExact(handle,expectedProcess,x,y))return false;
        mouse_event(0x0008,0,0,0,UIntPtr.Zero);
        mouse_event(0x0010,0,0,0,UIntPtr.Zero);
        return true;
    }
    public static bool WheelExact(IntPtr handle,int expectedProcess,int x,int y) {
        if(!HasExactForeground(handle,expectedProcess) || !AppBounds(handle).Contains(x,y) || !SetCursorPos(x,y))return false;
        var child=WindowFromPoint(new POINT { x=x, y=y });
        if(child==IntPtr.Zero || GetAncestor(child,2)!=handle || !HasExactForeground(handle,expectedProcess))return false;
        mouse_event(0x0800,0,0,unchecked((uint)(-360)),UIntPtr.Zero);
        return true;
    }
    public static bool RecordExact(IntPtr handle,int expectedProcess,int x,int y,string prefix,bool escape) {
        return RecordExact(handle,expectedProcess,x,y,prefix,escape,46);
    }
    public static bool RecordExact(IntPtr handle,int expectedProcess,int x,int y,string prefix,bool escape,int sampleCount) {
        if(sampleCount<16||sampleCount>46||!HasExactForeground(handle,expectedProcess))return false;
        var area=AppBounds(handle);
        if(area.Width<100 || area.Height<80 || !Screen.PrimaryScreen.WorkingArea.Contains(area))return false;
        var frames=new System.Collections.Generic.List<Bitmap>();
        var times=new System.Collections.Generic.List<long>();
        var clock=new System.Diagnostics.Stopwatch();
        // Windows may otherwise round every short wait up to a 15.6 ms tick,
        // which together with GDI can skip most of the closing animation.
        // Balance the timer request even if the isolated capture is interrupted.
        bool preciseTimer=timeBeginPeriod(1)==0;
        try {
            for(int i=0;i<sampleCount;i++){
                if(!HasExactForeground(handle,expectedProcess)||AppBounds(handle)!=area)return false;
                if(i==1){
                    clock.Start();
                    if(escape){keybd_event(0x1b,0,0,UIntPtr.Zero);keybd_event(0x1b,0,2,UIntPtr.Zero);}
                    else if(!ClickExact(handle,expectedProcess,x,y)) return false;
                }
                var b=new Bitmap(area.Width,area.Height);
                frames.Add(b);times.Add(i==0?-1:clock.ElapsedMilliseconds);
                using(var g=Graphics.FromImage(b)){g.CopyFromScreen(area.Location,Point.Empty,area.Size);}
                int rest=(int)(i*11-clock.ElapsedMilliseconds);
                if(i>0 && rest>0)Thread.Sleep(rest);
            }
            for(int i=0;i<frames.Count;i++)frames[i].Save(prefix+"-"+i.ToString("D2")+".png",ImageFormat.Png);
            System.IO.File.WriteAllLines(prefix+".csv",times.ConvertAll(v=>v.ToString()).ToArray());
            return true;
        } finally {
            if(preciseTimer)timeEndPeriod(1);
            foreach(var b in frames)b.Dispose();
        }
    }
    public sealed class TransferMetric {
        public int SignalPixels, DistinctSteps;
        public long PeakGap;
    }
    public static TransferMetric TransitionMix(string prefix,int count,int x,int y,int w,int h) {
        string[] ts=System.IO.File.ReadAllLines(prefix+".csv");
        if(ts.Length!=count||count<3||x<0||y<0||w<2||h<2)return null;
        using(var start=new Bitmap(prefix+"-00.png"))
        using(var end=new Bitmap(prefix+"-"+(count-1).ToString("D2")+".png")){
            if(start.Size!=end.Size||x+w>start.Width||y+h>start.Height)return null;
            var points=new System.Collections.Generic.List<Point>();
            var from=new System.Collections.Generic.List<Color>();
            var to=new System.Collections.Generic.List<Color>();
            for(int j=y;j<y+h;j++)for(int i=x;i<x+w;i++){
                Color a=start.GetPixel(i,j),b=end.GetPixel(i,j);
                if(Math.Max(Math.Max(Math.Abs(b.R-a.R),Math.Abs(b.G-a.G)),Math.Abs(b.B-a.B))<36)continue;
                points.Add(new Point(i,j));from.Add(a);to.Add(b);
            }
            var result=new TransferMetric { SignalPixels=points.Count };
            if(points.Count<8)return result;
            var levels=new System.Collections.Generic.HashSet<int>();
            long prior=-1;
            for(int k=1;k<count-1;k++){
                long time;if(!long.TryParse(ts[k],out time))return null;
                if(prior>=0&&time<220)result.PeakGap=Math.Max(result.PeakGap,time-prior);
                prior=time;
                if(time>260)continue;
                using(var mid=new Bitmap(prefix+"-"+k.ToString("D2")+".png")){
                    if(mid.Size!=start.Size)return null;
                    double projection=0,power=0;
                    for(int i=0;i<points.Count;i++){
                        Color a=from[i],b=to[i],v=mid.GetPixel(points[i].X,points[i].Y);
                        int dr=b.R-a.R,dg=b.G-a.G,db=b.B-a.B;
                        projection+=dr*(v.R-a.R)+dg*(v.G-a.G)+db*(v.B-a.B);
                        power+=dr*dr+dg*dg+db*db;
                    }
                    double level=projection/power;
                    if(level>.10&&level<.90)levels.Add((int)Math.Floor(level*10));
                }
            }
            result.DistinctSteps=levels.Count;
            return result;
        }
    }
    public static bool FocusExact(IntPtr handle,int expectedProcess) {
        uint owner;
        if(handle==IntPtr.Zero || GetWindowThreadProcessId(handle,out owner)==0 || owner!=(uint)expectedProcess)return false;
        SetWindowPos(handle,IntPtr.Zero,0,0,0,0,0x13);
        SetForegroundWindow(handle);
        for(int i=0;i<10;i++){
            if(HasExactForeground(handle,expectedProcess))return true;
            Thread.Sleep(90);
        }
        return false;
    }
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
        if(split!=int.MinValue){
            e.Graphics.Clear(Color.FromArgb(16,16,16));
            int x=split-Left;
            using(var light=new SolidBrush(Color.FromArgb(240,240,240))) e.Graphics.FillRectangle(light,x,0,ClientSize.Width-x,ClientSize.Height);
            return;
        }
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
    private static string captureFailure = "not-attempted";
    public static string CaptureFailure() { return captureFailure; }
    private static IntPtr TopWindowAt(int x,int y) {
        var hit=WindowFromPoint(new POINT{x=x,y=y});
        return hit==IntPtr.Zero?IntPtr.Zero:GetAncestor(hit,2);
    }
    private static bool ParkOwnedPointer(IntPtr app,int expectedProcess,IntPtr backdrop,bool allowResize) {
        if(backdrop==IntPtr.Zero || !HasExactForeground(app,expectedProcess))return false;
        var window=AppBounds(app);
        if(window.IsEmpty)return false;
        var work=Screen.PrimaryScreen.WorkingArea;
        var near=Rectangle.Inflate(window,12,12);
        double scale=Math.Max(1.0,GetDpiForWindow(app)/96.0);
        int expansion=(int)Math.Ceiling(220*scale);
        // In motion mode stay outside even the possible horizontal growth
        // of the 232 -> 430 DIP window, independent of its animated height.
        foreach(int offset in new[]{18,34,68}) {
            int[] columns={work.Left+offset,work.Right-1-offset};
            if(Math.Abs(columns[0]-(window.Left+window.Width/2))<Math.Abs(columns[1]-(window.Left+window.Width/2)))
                Array.Reverse(columns);
            foreach(int x in columns) foreach(int y in new[]{work.Top+offset,work.Bottom-1-offset,work.Top+work.Height/2}) {
                if(!work.Contains(x,y) || near.Contains(x,y) ||
                   (allowResize && x>=window.Left-expansion && x<=window.Right+expansion) ||
                   TopWindowAt(x,y)!=backdrop || !HasExactForeground(app,expectedProcess)) continue;
                POINT actual;
                if(SetCursorPos(x,y)&&GetCursorPos(out actual)&&actual.x==x&&actual.y==y&&TopWindowAt(x,y)==backdrop)
                    return true;
            }
        }
        return false;
    }
    private static string OwnerCategory(IntPtr owner,IntPtr app,IntPtr backdrop) {
        if(owner==IntPtr.Zero)return "none";
        if(owner==app)return "app";
        if(owner==backdrop)return "fixture";
        // Never log arbitrary window classes, titles, owner IDs, or paths.
        var name=new System.Text.StringBuilder(96);
        if(GetClassName(owner,name,name.Capacity)==0)return "other";
        var kind=name.ToString();
        if(kind.Equals("tooltips_class32",StringComparison.OrdinalIgnoreCase))return "tooltip";
        if(kind.StartsWith("Chrome_WidgetWin_",StringComparison.Ordinal))return "chrome-like";
        if(kind=="#32768")return "menu";
        if(kind=="Shell_TrayWnd"||kind=="Shell_SecondaryTrayWnd")return "taskbar";
        return "other";
    }
    private static string CropOwnershipFailure(Rectangle area,IntPtr app,IntPtr backdrop) {
        // The exterior samples must be the actual synthetic window, not
        // an obscuring window that happens to use a similar pixel color.
        foreach(int x in new[]{area.Left,area.Right-1}) foreach(int y in new[]{area.Top,area.Bottom-1}) {
            var corner=TopWindowAt(x,y);
            if(corner!=backdrop)return "corner-"+OwnerCategory(corner,app,backdrop);
        }
        var center=TopWindowAt(area.Left+area.Width/2,area.Top+area.Height/2);
        if(center!=app)return "center-"+OwnerCategory(center,app,backdrop);
        for(int y=area.Top;y<area.Bottom;y+=16) for(int x=area.Left;x<area.Right;x+=16) {
            var owner=TopWindowAt(x,y);
            if(owner!=app && owner!=backdrop)return "grid-"+OwnerCategory(owner,app,backdrop);
        }
        return null;
    }
    private static bool OwnedCrop(Rectangle area,IntPtr app,IntPtr backdrop) {
        return CropOwnershipFailure(area,app,backdrop)==null;
    }
    public sealed class Ink {
        public double CenterX, CenterY;
        public int Pixels, Width, Groups;
    }
    private static int Luma(Color c) { return (54*c.R+183*c.G+19*c.B)/256; }
    public static Ink ReadInk(string png, Rectangle app,double l,double t,double r,double b,double scale,bool accent) {
        // The screenshots use an exact six physical pixel margin. Do not
        // silently inspect unrelated pixels or a frame from another window size.
        using(var image=new Bitmap(png)) {
            if(image.Width!=app.Width+12||image.Height!=app.Height+12||scale<=0)return null;
            int x0=(int)Math.Ceiling(l-app.Left+6+Math.Min(accent?12:5,(r-l)/scale*.23)*scale);
            int x1=(int)Math.Floor(r-app.Left+6-Math.Min(accent?12:5,(r-l)/scale*.23)*scale);
            int y0=(int)Math.Ceiling(t-app.Top+6+Math.Min(accent?10:5,(b-t)/scale*.23)*scale);
            int y1=(int)Math.Floor(b-app.Top+6-Math.Min(accent?10:5,(b-t)/scale*.23)*scale);
            if(x0<6||y0<6||x1>image.Width-6||y1>image.Height-6||x1<=x0||y1<=y0)return null;
            var levels=new int[256];
            for(int y=y0;y<y1;y++) for(int x=x0;x<x1;x++) levels[Luma(image.GetPixel(x,y))]++;
            int sky=0,n=0,half=(x1-x0)*(y1-y0)/2;
            for(;sky<255;sky++){n+=levels[sky];if(n>half)break;}
            int loX=x1,hiX=x0,loY=y1,hiY=y0,pixels=0;
            bool[] columns=new bool[x1-x0];
            for(int y=y0;y<y1;y++) for(int x=x0;x<x1;x++) {
                var c=image.GetPixel(x,y);
                bool include=accent?(c.B-c.G>=29&&c.B-c.R>=17&&Math.Abs(Luma(c)-sky)>=22):Math.Abs(Luma(c)-sky)>=35;
                if(!include)continue;
                pixels++;columns[x-x0]=true;
                loX=Math.Min(loX,x);hiX=Math.Max(hiX,x);loY=Math.Min(loY,y);hiY=Math.Max(hiY,y);
            }
            if(pixels==0)return new Ink();
            int groups=0;bool prev=false;
            foreach(bool column in columns){if(column&&!prev)groups++;prev=column;}
            return new Ink { CenterX=(loX+hiX+1)/2.0+app.Left-6, CenterY=(loY+hiY+1)/2.0+app.Top-6,
                Pixels=pixels,Width=hiX-loX+1,Groups=groups };
        }
    }
    public static bool WriteWindow(IntPtr handle,int expectedProcess,string file) {
        return WriteWindow(handle,expectedProcess,file,true);
    }
    public static bool WriteWindow(IntPtr handle,int expectedProcess,string file,bool parkPointer) {
        captureFailure="synthetic-backdrop-unavailable";
        if(instance==null || !Ready.WaitOne(0) || instance.IsDisposed) return false;
        IntPtr backdrop;
        try { backdrop=(IntPtr)instance.Invoke((Func<IntPtr>)(()=>instance.Handle)); }
        catch(InvalidOperationException) { return false; }
        captureFailure="expected-pid-not-foreground";
        if(!FocusExact(handle,expectedProcess)) return false;
        bool parked=parkPointer&&ParkOwnedPointer(handle,expectedProcess,backdrop,false);
        // Tray restore can trigger an asynchronous 232->430 DIP animation.
        // Do not cache its old origin/extent before the compositor settles.
        Thread.Sleep(230);
        Rectangle previous=Rectangle.Empty;
        int unchanged=0;
        for(int attempt=0;attempt<22;attempt++) {
            if(attempt!=0) Thread.Sleep(65);
            if(!HasExactForeground(handle,expectedProcess)) {
                captureFailure="expected-pid-not-foreground"; return false;
            }
            if(!IsWindowVisible(handle)) { captureFailure="app-not-visible"; continue; }
            var bounds=AppBounds(handle);
            unchanged=bounds==previous?unchanged+1:0;
            previous=bounds;
            if(unchanged<2) { captureFailure="app-bounds-not-settled"; continue; }
            var area=Rectangle.Inflate(bounds,6,6);
            if(bounds.IsEmpty || area.Width<100 || area.Height<60 || !Screen.PrimaryScreen.WorkingArea.Contains(area)) {
                captureFailure="crop-outside-synthetic-work-area"; continue;
            }
            DwmFlush();
            if(AppBounds(handle)!=bounds) { unchanged=0;captureFailure="app-bounds-changed-before-capture";continue; }
            var ownership=CropOwnershipFailure(area,handle,backdrop);
            if(ownership!=null) {
                captureFailure="crop-not-owned:"+ownership+(parked?":pointer-parked":":pointer-unmoved");continue;
            }
            using(var bitmap=new Bitmap(area.Width,area.Height))
            using(var g=Graphics.FromImage(bitmap)){
                try{g.CopyFromScreen(area.Location,Point.Empty,area.Size);}
                catch(System.ComponentModel.Win32Exception){captureFailure="screen-copy-failed";continue;}
                if(!HasExactForeground(handle,expectedProcess) || AppBounds(handle)!=bounds || !OwnedCrop(area,handle,backdrop)) {
                    unchanged=0;captureFailure="crop-changed-during-capture";continue;
                }
                // Retain the original exact color-palette assertions.
                int w=bitmap.Width,h=bitmap.Height;
                if(!Known(bitmap.GetPixel(0,0))||!Known(bitmap.GetPixel(w-1,0))
                    ||!Known(bitmap.GetPixel(0,h-1))||!Known(bitmap.GetPixel(w-1,h-1))
                    ||Known(bitmap.GetPixel(w/2,h/2))) {
                    captureFailure="corner-palette-or-app-center-did-not-match";continue;
                }
                bitmap.Save(file,ImageFormat.Png);
                captureFailure="none";
                return true;
            }
        }
        return false;
    }
}
'@
}

try {
    foreach($p in @($portable,$local,$view)) { $null = New-Item -ItemType Directory -Force -Path $p }
    Expand-Archive -LiteralPath $zip -DestinationPath $portable -Force
    if ($Desktop) {
        $hasBackdrop = [MdlQaBackdrop]::Start()
        $originalMotion = [MdlQaBackdrop]::ClientMotion()
        if ($originalMotion -eq 0) {
            $restoreClientMotion = $false
            if (![MdlQaBackdrop]::SetClientMotion($true)) {
                Write-Warning 'Runner could not temporarily enable client-area animations; any stationary frames are not motion evidence.'
            }
        }
        Write-Host "Synthetic desktop animation setting: original=$originalMotion; sampled=$([MdlQaBackdrop]::ClientMotion())."
    }
    $exe = Join-Path $portable 'MinioDropLink.exe'
    # Use Chromium's OS-selected port; never take an address from a target description.
    $launch = [Diagnostics.ProcessStartInfo]::new($exe)
    $launch.UseShellExecute = $false
    $launch.WorkingDirectory = $portable
    if ($HistoryFixture) {
        # Keep the same disposable, Windows-tested WebView ancestry as the
        # ordinary first-run test. Only copy the nine encrypted history files
        # written by the separate fixture process, never any settings or secret.
        $from = Join-Path $temporaryRoot 'mdl-history-appdata-v1\MinioDropLink\history-v1'
        $sealed = @(Get-ChildItem -LiteralPath $from -File -ErrorAction Stop | Where-Object {
            $_.Name -match '^[0-9a-f]{32}\.dat$' -and !($_.Attributes -band [IO.FileAttributes]::ReparsePoint)
        })
        if ($sealed.Count -ne 9) { throw 'Expected exactly nine disposable encrypted history records.' }
        $to = New-Item -ItemType Directory -Path (Join-Path $local 'MinioDropLink\history-v1') -Force
        foreach ($item in $sealed) { Copy-Item -LiteralPath $item.FullName -Destination $to.FullName }
    }
    $launch.EnvironmentVariables.Remove('MINIODROPLINK_GLASS_PROBE')
    $launch.EnvironmentVariables['LOCALAPPDATA'] = $local
    $launch.EnvironmentVariables['WEBVIEW2_USER_DATA_FOLDER'] = $view
    if ($HistoryOnly) {
        $launch.EnvironmentVariables.Remove('WEBVIEW2_ADDITIONAL_BROWSER_ARGUMENTS')
    } else {
        $launch.EnvironmentVariables['WEBVIEW2_ADDITIONAL_BROWSER_ARGUMENTS'] = '--remote-debugging-port=0 --remote-debugging-address=127.0.0.1'
    }
    foreach ($key in @('WEBVIEW2_PIPE_FOR_SCRIPT_DEBUGGER','WEBVIEW2_WAIT_FOR_SCRIPT_DEBUGGER','MINIODROPLINK_UPGRADE_QA')) {
        $launch.EnvironmentVariables.Remove($key)
    }
    if ($GlassProbe -and $GlassMode -eq 'preview') {
        $launch.Arguments = '--test-window-glass'
    } elseif ($GlassProbe) {
        $launch.EnvironmentVariables['MINIODROPLINK_UPGRADE_QA'] = '1'
        $launch.EnvironmentVariables['MINIODROPLINK_GLASS_PROBE'] = $GlassMode
    }
    if (!$HistoryOnly) {
        Add-Type -AssemblyName System.Net.Http
        $handler = [Net.Http.HttpClientHandler]::new()
        $handler.UseProxy = $false
        $handler.AllowAutoRedirect = $false
        $http = [Net.Http.HttpClient]::new($handler,$true)
        $http.Timeout = [TimeSpan]::FromMilliseconds(1000)
        $http.MaxResponseContentBufferSize = 1048576
    }
    $process = [Diagnostics.Process]::Start($launch)
    if ($HistoryOnly) {
        if (!$hasBackdrop) { throw 'History-only native capture requires the disposable synthetic backdrop.' }
        Add-Type -AssemblyName UIAutomationClient,UIAutomationTypes
        $script:nativeQaWindow = Wait-NativeUI {
            $process.Refresh()
            $h=$process.MainWindowHandle
            if ($h -ne [IntPtr]::Zero -and [MdlQaBackdrop]::IsWindowVisible($h)) { $h }
        } 'native top-level HWND from the exact launched package' 90
        if (![MdlQaBackdrop]::FocusExact($script:nativeQaWindow,$process.Id)) {
            throw 'History-only native capture could not foreground the exact app HWND.'
        }
        try { Verify-HistoryNativePointer } catch {
            $failure=$_
            try { Capture-VerifiedDesktop '09-history-diagnostic-native' } catch {}
            throw $failure
        }
        return
    }
    $page = $null
    $selectedAddress = $null
    $clock = [Diagnostics.Stopwatch]::StartNew()
    $hadWindow = $false
    while ($clock.Elapsed.TotalSeconds -lt 40) {
        if ($process.HasExited) { throw "The portable app exited before its WebView2 entry point ($($process.ExitCode))." }
        $process.Refresh()
        $hadWindow = $hadWindow -or ($process.MainWindowHandle -ne [IntPtr]::Zero)
        $port = Read-ActiveDevToolsPort
        if ($port) {
            $releaseCheck.port = $port
            $listeners = @(Get-NetTCPConnection -State Listen -LocalPort $port -ErrorAction SilentlyContinue)
            $releaseCheck.ipv4 = @($listeners | Where-Object LocalAddress -eq '127.0.0.1').Count
            $releaseCheck.ipv6 = @($listeners | Where-Object LocalAddress -eq '::1').Count
            $releaseCheck.otherAddress = @($listeners | Where-Object LocalAddress -NotIn @('127.0.0.1','::1')).Count
            if ($releaseCheck.otherAddress) { throw 'Refusing to attach: the QA debug listener is not loopback-only.' }
            if ($listeners.Count) {
                $unknown = @($listeners | Where-Object { !(Is-QAListenerOwner $_.OwningProcess $process.Id) })
                $releaseCheck.ownerVerified = !$unknown.Count
                if (!$releaseCheck.ownerVerified) { throw 'Refusing to attach: could not verify the QA listener belongs to the disposable app.' }
                foreach ($address in @('127.0.0.1','::1')) {
                    if (!@($listeners | Where-Object LocalAddress -eq $address).Count) { continue }
                    $authority = if ($address -eq '::1') { "[$address]:$port" } else { "$($address):$port" }
                    $origin = "http://$authority"
                    if (!$releaseCheck.versionHttp) { $null = Get-DevToolsResponse $origin 'json/version' 'versionHttp' }
                    $entries = Get-DevToolsResponse $origin 'json/list' 'listHttp'
                    $releaseCheck.targets = @($entries | Where-Object { $null -ne $_ }).Count
                    foreach ($entry in $entries) {
                        if (Is-QAPage $entry) { $page = $entry; $selectedAddress = $authority; break }
                    }
                    if ($page) { break }
                }
            }
        }
        if ($page) { break }
        Start-Sleep -Milliseconds 250
    }
    $releaseCheck.hwnd = $hadWindow
    $releaseCheck.appTarget = ($null -ne $page)
    $who = [Security.Principal.WindowsPrincipal]::new([Security.Principal.WindowsIdentity]::GetCurrent())
    $releaseCheck['elevated'] = $who.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
    $releaseCheck['webview2'] = Runtime-Version
    Write-Output ('WebView2 loopback discovery: ' + ($releaseCheck | ConvertTo-Json -Compress))
    if (!$page -or $Desktop) {
        # Keep the native suite and motion captures authoritative even if a future runner permits CDP.
        Capture-VerifiedDesktop '00-native-window-before-uia'
        Add-Type -AssemblyName System.Security
        Verify-NativeQA
        if ($GlassProbe) { return }
        $aboutFailure = $null
        try { Verify-NativeAbout } catch {
            $aboutFailure = $_
            Capture-VerifiedDesktop '07-about-diagnostic'
            $closeLabel = Native-Label @(0x5173,0x95ed,0x5173,0x4e8e)
            $closeAbout = Find-NativeUI $closeLabel ([Windows.Automation.ControlType]::Button)
            if ($closeAbout) { Click-ExactNativeControl $closeAbout 'About close control' }
        }
        $pinFailure = $null
        try { Verify-NativePin } catch {
            $pinFailure = $_
            Capture-VerifiedDesktop '08-pin-diagnostic-native'
        }
        $historyFailure = $null
        try { Verify-NativeHistory } catch {
            $historyFailure = $_
            # Another acceptance check may fail next. Keep this first failure
            # in the log rather than letting it be masked by the later throw.
            Write-Warning "Native history failed: $($historyFailure.Exception.Message)"
            Capture-VerifiedDesktop '09-history-diagnostic-native'
        }
        # Same-tree Explorer regressions were covered by their separate packaged
        # Windows job. The transient candidate focuses on the changed views.
        if (!$FocusedPolish) { Verify-PackagedExplorerHandoff }
        if ($historyFailure) { throw $historyFailure }
        if ($pinFailure) { throw $pinFailure }
        if ($aboutFailure) { throw $aboutFailure }
        if ($Desktop) { Verify-NativeTemplateManager }
        return
    }
    $endpoint = $null
    if (![Uri]::TryCreate((Property $page 'webSocketDebuggerUrl'),[UriKind]::Absolute,[ref]$endpoint) -or
        $endpoint.Scheme -ne 'ws' -or $endpoint.DnsSafeHost -notin @('localhost','127.0.0.1','::1','[::1]') -or
        $endpoint.Port -ne $releaseCheck.port -or $endpoint.UserInfo -or $endpoint.Query -or $endpoint.Fragment -or
        $endpoint.AbsolutePath -notmatch '^/devtools/page/[A-Za-z0-9_-]{1,128}$') { throw 'Unexpected debug websocket endpoint.' }
    # Force the already verified numeric loopback endpoint even if DevTools advertises localhost.
    $dest = [Uri]("ws://$selectedAddress" + $endpoint.AbsolutePath)
    $socket = [Net.WebSockets.ClientWebSocket]::new()
    $socket.Options.Proxy = [Net.GlobalProxySelection]::GetEmptyWebProxy()
    $cts = [Threading.CancellationTokenSource]::new(8000)
    try { $null = $socket.ConnectAsync($dest,$cts.Token).GetAwaiter().GetResult() } finally { $cts.Dispose() }

    Await-UI "!!document.querySelector('.empty .primary') && !document.querySelector('.drop')" 'clean first-run state'
    Capture-Web '01-first-run-webview'
    Capture-VerifiedDesktop '01-first-run-windows'


    $null = Evaluate "document.querySelector('.empty .primary').click(); true"
    Await-UI "!!document.querySelector('.settings input[name=upload][placeholder]') && document.querySelector('.settings h1')?.textContent===String.fromCodePoint(0x65b0,0x589e,0x6a21,0x677f)" 'first-run action opens the template editor directly'
    if (!(Evaluate "(()=>{const f=document.querySelector('.settings form');return !!f&&!f.querySelector('[name=expiry], [name=expiresIn]')&&!f.textContent.includes(String.fromCodePoint(0x8fc7,0x671f,0x7b56,0x7565));})()")) {
        throw 'The settings renderer exposed an expiry control.'
    }
    'PASS: actual WebView2 renders a setup example without filling the upload endpoint.'
    $null = Cdp 'Emulation.setDeviceMetricsOverride' @{width=418;height=430;deviceScaleFactor=1.5;mobile=$false}
    try {
        Await-UI "(()=>{const s=document.querySelector('.settings-scroll'),b=s?.querySelector('.primary');return !!b&&s.scrollHeight>s.clientHeight+20&&b.getBoundingClientRect().bottom>s.getBoundingClientRect().bottom;})()" 'short template viewport genuinely needs scrolling'
        $null = Evaluate "document.querySelector('.settings .primary').scrollIntoView({block:'end'}); true"
        Await-UI "(()=>{const s=document.querySelector('.settings-scroll').getBoundingClientRect(),b=document.querySelector('.settings .primary').getBoundingClientRect();return b.bottom<=s.bottom+1&&b.top>=s.top;})()" 'short viewport still scrolls to Save'
        Capture-Web '05-short-viewport-simulated-150-webview'
    } finally { $null = Cdp 'Emulation.clearDeviceMetricsOverride' }
    $null = Evaluate "document.querySelector('.settings-fixed-heading button').click(); true"
    Await-UI "!!document.querySelector('.template-manager')" 'template editor back to manager'
    $null = Evaluate "document.querySelector('.settings-fixed-heading button').click(); true"
    Await-UI "document.querySelectorAll('.template-settings-nav button').length===2 && !!document.querySelector('.settings-actions button')" 'settings landing shows category buttons and About'
    $null = Evaluate "Array.from(document.querySelectorAll('.template-settings-nav button')).find(b=>b.textContent.includes(String.fromCodePoint(0x901a,0x7528))).click(); true"
    Await-UI "document.querySelector('.settings h1')?.textContent===String.fromCodePoint(0x901a,0x7528) && document.querySelectorAll('.settings .choice').length===3 && !document.querySelector('.settings form')" 'General groups only close, appearance and startup'
    Select-Theme 'light'
    Capture-Web '02-settings-light-webview'
    Capture-VerifiedDesktop '02-settings-light-windows'

    $appearance = "document.querySelector('.settings button[aria-label='+JSON.stringify(String.fromCodePoint(0x5916,0x89c2))+']')"
    $null = Evaluate "$appearance.focus(); true"
    Tap-Key 'ArrowDown' 'ArrowDown' 40
    Await-UI "(()=>{const p=document.querySelector('[role=listbox][data-state=open][data-positioned=true]');return !!p&&document.activeElement===p&&p.querySelectorAll('[role=option]').length===3;})()" 'keyboard focus on the open appearance listbox'
    if (!(Evaluate "(()=>{let a=$appearance.getBoundingClientRect(),p=document.querySelector('[role=listbox]').getBoundingClientRect();return Math.abs(a.left-p.left)<=2&&Math.abs(a.width-p.width)<=2&&p.top>=0&&p.bottom<=innerHeight+1;})()")) { throw 'The theme popup did not align to its field or stay in the viewport.' }
    Capture-Web '03-theme-picker-light-webview'
    Tap-Key 'Escape' 'Escape' 27
    Await-UI "!document.querySelector('[role=listbox]') && !!document.querySelector('.settings') && document.activeElement===$appearance" 'Escape returns focus to the picker without closing General'
    Select-Theme 'dark'
    Capture-Web '04-settings-dark-webview'
    Capture-VerifiedDesktop '04-settings-dark-windows'

    $null = Evaluate "document.querySelector('.settings-fixed-heading button').click(); true"
    Await-UI "document.querySelectorAll('.template-settings-nav button').length===2 && !!document.querySelector('.settings-actions button')" 'General returns to the category landing'
    "PASS: actual portable Tauri/WebView2 first-run editor, category navigation, light/dark General, keyboard/focus and popup alignment, simulated 1.5 device scale and short editor viewport."
    'LIMIT: the browser-only branch does not prove desktop template ordering, visible Explorer selection or native mixed-monitor DPI. Desktop screenshots, when included, are CI compositor captures over a synthetic background.'
} finally {
    if ($socket) { $socket.Dispose() }
    if ($http) { $http.Dispose() }
    if ($process) {
        if (!$process.HasExited) {
            Stop-Process -Id $process.Id -Force -ErrorAction SilentlyContinue
            $null = $process.WaitForExit(8000)
        }
        $process.Dispose()
    }
    if ($Desktop) {
        if ($null -ne $restoreClientMotion -and ![MdlQaBackdrop]::SetClientMotion($restoreClientMotion)) {
            Write-Warning 'Could not restore the disposable runner session motion preference.'
        }
        [MdlQaBackdrop]::StopBackdrop()
    }
    if (Test-Path -LiteralPath $run) {
        # A terminated WebView2 child can retain its own isolated profile briefly.
        Remove-Item -LiteralPath $run -Recurse -Force -ErrorAction SilentlyContinue
    }
}
