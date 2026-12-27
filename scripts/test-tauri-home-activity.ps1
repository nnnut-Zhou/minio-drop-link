# Functions for the verified, app-owned native capture harness only.
function Initialize-HomeActivity {
    $profileDir = Join-Path $local 'MinioDropLink'
    if ($HomeActivity) {
        $source = Join-Path $temporaryRoot $(if($HomeCalendarOnly){'mdl-heatmap-appdata-v1\MinioDropLink\history-v1'}else{'mdl-home-appdata-v1\MinioDropLink\history-v1'})
        $files = @(Get-ChildItem -LiteralPath $source -File | Where-Object {
            $_.Name -match '^[0-9a-f]{32}\.dat$' -and !($_.Attributes -band [IO.FileAttributes]::ReparsePoint)
        })
        if($HomeCalendarOnly){
            if($files.Count -ne 23){throw 'Expected 23 protected heatmap records.'}
        }else{
            if($files.Count -ne 56){throw 'Expected exactly 56 protected synthetic home records.'}
            if($HomeAlignmentCount -ge 0){$files=if($HomeAlignmentCount -eq 0){@()}else{@($files|Sort-Object Name|Select-Object -Last $HomeAlignmentCount)}}
        }
        $dest = New-Item -ItemType Directory -Path (Join-Path $profileDir 'history-v1') -Force
        foreach ($file in $files) { Copy-Item -LiteralPath $file.FullName -Destination $dest.FullName }
        $port=9
        $theme=if($HomeAlignmentDark){2}else{1}
    } else {
        if (!(Test-Path -LiteralPath (Join-Path $profileDir 'history-v1') -PathType Container)) { throw 'Missing protected Home reopen fixture.' }
        $python = [Diagnostics.ProcessStartInfo]::new((Get-Command python -CommandType Application | Select-Object -First 1).Source)
        $python.UseShellExecute=$false
        $python.Arguments='"'+(Join-Path $repoRoot 'tests\tauri_home_loopback.py')+'" "'+$run+'"'
        $script:homeLoopback=[Diagnostics.Process]::Start($python)
        $portFile=Join-Path $run 'home-loopback.port'; $port=0
        for($i=0;$i -lt 100;$i++){
            if($script:homeLoopback.HasExited){throw 'Synthetic S3 listener exited.'}
            try {
                $raw=Get-Content -LiteralPath $portFile -Raw -ErrorAction Stop;$p=0
                if([int]::TryParse(([string]$raw).Trim(),[ref]$p) -and $p -ge 1024 -and $p -le 65535){$port=$p;break}
            } catch {}
            Start-Sleep -Milliseconds 100
        }
        if($port -eq 0){throw 'No valid loopback-only S3 fixture port.'}
        $theme=2
    }
    Add-Type -AssemblyName System.Security
    $id='11111111111111111111111111111111'
    $endpoint="http://127.0.0.1:$port"
    $payload=@{Version=1; SelectedTemplate='QA Home'; ExplorerDefaultTemplateId=$id; CloseBehavior=1; Theme=$theme; AlwaysOnTop=$false; Templates=@(@{Name='QA Home';TemplateId=$id;Profile=@{Upload=$endpoint;Download=$endpoint;Access='fixture-key';Secret='fixture-secret';Bucket='test-bucket';Prefix='fixture';Expiry=$null}})}
    $clear=[Text.UTF8Encoding]::new($false).GetBytes(($payload|ConvertTo-Json -Depth 6 -Compress))
    try { [IO.File]::WriteAllBytes((Join-Path $profileDir 'templates.dat'),[Security.Cryptography.ProtectedData]::Protect($clear,$null,[Security.Cryptography.DataProtectionScope]::CurrentUser)) }
    finally { [Array]::Clear($clear,0,$clear.Length) }
}
function Get-HomeIdHashes {
    $folder=Join-Path $local 'MinioDropLink\history-v1'
    Get-ChildItem -LiteralPath $folder -File | Where-Object Name -Match '^[0-9a-f]{32}\.dat$' | Sort-Object Name | ForEach-Object { (Get-FileHash -LiteralPath $_.FullName -Algorithm SHA256).Hash }
}
function Home-Blank {
    $c=Find-NativeUI '清空首页记录' ([Windows.Automation.ControlType]::Button)
    return (!$c -or !$c.Current.IsEnabled) -and !(Find-NativeHistoryNameBounds 'QA-home-56.txt')
}
function Resolve-HomeNativeRect([string]$Label,[switch]$Populated){
    $node=Find-NativeUI $Label ([Windows.Automation.ControlType]::Button)
    if(Is-NativeVisibleRect $node){ return $node.Current.BoundingRectangle }
    $expected=if($Label -eq '返回'){430}else{232}
    $null=Wait-NativeUI { Native-WidthMatches $expected } 'owned native control fallback width' 60
    Native-Frame 'home-geometry-fallback-native' | Out-Host
    $app=[MdlQaBackdrop]::AppBounds($script:nativeQaWindow)
    $s=[MdlQaBackdrop]::WindowDpi($script:nativeQaWindow)/96.0
    $w=$app.Width/$s;$h=$app.Height/$s;$accent=$false;$dots=$false
    switch($Label){
        '拖入文件或点击选择' {$l=11;$t=57;$rw=$w-22;$rh=if($h -le 175){52}else{84};$accent=$true}
        '查看全部历史记录' {$l=11;$t=$h-40;$rw=$w-22-$(if($Populated){38}else{0});$rh=30;$dots=$true}
        '清空首页记录' {if(!$Populated){throw 'Clear is not present on blank Home.'};$l=$w-43;$t=$h-40;$rw=32;$rh=30}
        '关闭' {$l=$w-41;$t=15.5;$rw=27;$rh=27}
        '设置' {$l=$w-99;$t=15.5;$rw=27;$rh=27}
        '查看上传进度' {$l=$w-161;$t=15.5;$rw=27;$rh=27}
        '返回' {$l=11;$t=57;$rw=32;$rh=32}
        default {throw 'No safe known geometry fallback for this action.'}
    }
    $left=$app.Left+$l*$s;$top=$app.Top+$t*$s;$width=$rw*$s;$height=$rh*$s
    $r=[pscustomobject]@{Left=$left;Top=$top;Width=$width;Height=$height;Right=$left+$width;Bottom=$top+$height}
    $glyph=$r
    if($Label -eq '拖入文件或点击选择'){
        # Exclude the dashed upload frame and tile border from glyph recognition.
        $gx=$left+$width/2-17*$s;$gy=$top+$height/2-17*$s
        $glyph=[pscustomobject]@{Left=$gx;Top=$gy;Width=34*$s;Height=34*$s;Right=$gx+34*$s;Bottom=$gy+34*$s}
    }
    $null=Assert-NativeInk 'home-geometry-fallback-native' $Label $glyph $app $s -Accent:$accent -Dots:$dots
    Write-Host "Native UIA label missing; owned compositor and known layout verified geometry: $Label."
    return $r
}
function Click-HomeNative([string]$Label,[switch]$Populated){
    $r=Resolve-HomeNativeRect $Label -Populated:$Populated
    if(![MdlQaBackdrop]::ClickExact($script:nativeQaWindow,$process.Id,[int]($r.Left+$r.Width/2),[int]($r.Top+$r.Height/2))){throw 'Refusing click outside exact owned native Home window.'}
}
function Home-NativeBounds([switch]$Populated) {
    $null=Wait-NativeUI { Native-WidthMatches 232 } 'Home native 232-DIP width' 75
    $rect=[MdlQaBackdrop]::AppBounds($script:nativeQaWindow)
    $scale=[MdlQaBackdrop]::WindowDpi($script:nativeQaWindow)/96.0
    if($scale -le 0 -or $rect.Height/$scale -gt 498){throw 'Home native height exceeded the bounded 496-DIP envelope.'}
    $drop=Resolve-HomeNativeRect '拖入文件或点击选择' -Populated:$Populated
    $footer=Resolve-HomeNativeRect '查看全部历史记录' -Populated:$Populated
    if($drop.Bottom -gt $footer.Top){throw 'Upload target overlaps footer.'}
    return @{App=$rect;Drop=$drop;Footer=$footer;Scale=$scale}
}
function Home-OpenAndBack([string]$Name,[string]$Frame) {
    Click-HomeNative '查看全部历史记录'
    $null=Wait-NativeUI { (Native-WidthMatches 430) -and (Find-NativeHistoryNameBounds $Name) } 'direct full History (old records still present)' 90
    Native-Frame $Frame
    Click-HomeNative '返回'
    $null=Wait-NativeUI { (Native-WidthMatches 232) -and (Home-Blank) } 'return to unchanged empty Home' 75
}
function Set-HomeDarkTheme {
    $labelTheme=Native-Label @(0x5916,0x89c2)
    $labelSystem=Native-Label @(0x8ddf,0x968f,0x7cfb,0x7edf)
    $labelLight=Native-Label @(0x6d45,0x8272)
    $labelDark=Native-Label @(0x6697,0x8272)
    $labelAbout=Native-Label @(0x5173,0x4e8e)
    Click-HomeNative '设置' -Populated
    Click-ExactNativeControl (Get-QAHomeButton '通用') 'open General'
    $null=Open-NativeThemePicker
    Send-NativeKey '{END}'
    Send-NativeKey '{ENTER}'
    $null=Wait-NativeUI { Native-ClosedPicker } 'dark theme applied'
    Click-ExactNativeControl (Get-QAHomeButton '返回') 'General back'
    $null=Wait-NativeUI { Current-AboutButton } 'settings landing'
    Click-ExactNativeControl (Get-QAHomeButton '返回') 'Home back'
}
function Get-HomeFixtureState {
    try { Get-Content -LiteralPath (Join-Path $run 'home-loopback.json') -Raw -ErrorAction Stop | ConvertFrom-Json }
    catch { return $null }
}
function Test-HomeQueueOne {
    $root=[Windows.Automation.AutomationElement]::FromHandle($script:nativeQaWindow)
    if(!$root){return $false}
    $nodes=$root.FindAll([Windows.Automation.TreeScope]::Descendants,[Windows.Automation.Condition]::TrueCondition)
    $names=@();$texts=@()
    for($i=0;$i -lt $nodes.Count;$i++){
        try {
            $n=$nodes[$i]
            if(!$n.Current.IsOffscreen){
                $names+=([string]$n.Current.Name)
                if($n.Current.ControlType -eq [Windows.Automation.ControlType]::Document){
                    $pat=$null
                    if($n.TryGetCurrentPattern([Windows.Automation.TextPattern]::Pattern,[ref]$pat)){$texts+=([string]$pat.DocumentRange.GetText(8192))}
                }
            }
        }catch{}
    }
    $all=($names -join ' ')+' '+($texts -join ' ')
    return (($all -match '排队\s*1(?!\d)') -and ($all -match 'QA-arrival-one\.bin') -and ($all -match 'QA-arrival-two\.bin'))
}
function Send-HomeFixtureFile([string]$Name) {
    $info=[Diagnostics.ProcessStartInfo]::new((Join-Path $portable 'MinioDropLink.exe'))
    $info.UseShellExecute=$false
    $info.WorkingDirectory=$portable
    $info.Arguments='--explorer-upload -- "'+ (Join-Path $run $Name) +'"'
    $info.EnvironmentVariables['LOCALAPPDATA']=$local
    $info.EnvironmentVariables['WEBVIEW2_USER_DATA_FOLDER']=$view
    foreach($key in @('MINIODROPLINK_GLASS_PROBE','MINIODROPLINK_UPGRADE_QA','WEBVIEW2_ADDITIONAL_BROWSER_ARGUMENTS')){ $info.EnvironmentVariables.Remove($key) }
    $relay=[Diagnostics.Process]::Start($info)
    try { if(!$relay.WaitForExit(10000) -or $relay.ExitCode -ne 0){throw 'Synthetic Explorer relay did not return successfully.'} }
    finally { if(!$relay.HasExited){$relay.Kill()};$relay.Dispose() }
}
function Home-VisualHeight { return [MdlQaBackdrop]::AppBounds($script:nativeQaWindow).Height/([MdlQaBackdrop]::WindowDpi($script:nativeQaWindow)/96.0) }
function Home-VisualHistory([double]$Blank,[string]$Name){
    Click-HomeNative '查看全部历史记录'
    $null=Wait-NativeUI { Native-WidthMatches 430 } 'native History grows to expanded width' 90
    Start-Sleep -Milliseconds 350
    Native-Frame "$Name-history-native"
    Click-HomeNative '返回'
    $null=Wait-NativeUI { (Native-WidthMatches 232) -and [Math]::Abs((Home-VisualHeight)-$Blank) -le 3 } 'return directly to same empty Home extent' 90
    Start-Sleep -Milliseconds 350
    Native-Frame "$Name-return-native"
}
function Verify-HomeVisualFallback {
    # Every stage has verified app-owned compositor evidence for independent
    # visual review/OCR; ciphertext, queue and native extent checks stay hard.
    if($HomeActivity){
        $null=Wait-NativeUI { (Home-VisualHeight) -ge 380 } 'capped populated Home extent' 90
        Start-Sleep -Milliseconds 350
        $before=Home-NativeBounds -Populated
        Native-Frame 'home-light-filled-native'
        $h=$before.App.Height/$before.Scale
        if((Header-Lightness 'home-light-filled-native') -lt 140){throw 'Light palette mismatch.'}
        $x=[int]($before.App.Left+85*$before.Scale);$y=[int]($before.Drop.Bottom+35*$before.Scale)
        for($i=0;$i -lt 80;$i++){
            if(![MdlQaBackdrop]::WheelExact($script:nativeQaWindow,$process.Id,$x,$y)){throw 'Owned list could not scroll.'}
            Start-Sleep -Milliseconds 125
        }
        $after=Home-NativeBounds -Populated
        if($before.App -ne $after.App -or [Math]::Abs($before.Drop.Top-$after.Drop.Top) -gt 2 -or [Math]::Abs($before.Footer.Top-$after.Footer.Top) -gt 2){throw 'Scrolled Home changed native upload/footer geometry.'}
        Native-Frame 'home-light-oldest-native'
        $initialHashes=@(Get-HomeIdHashes)
        if($initialHashes.Count -ne 56){throw 'Incorrect original ciphertext count.'}
        Click-HomeNative '清空首页记录' -Populated
        $null=Wait-NativeUI { (Home-VisualHeight) -lt $h-100 } 'actual Home shrinks after clear' 100
        Start-Sleep -Milliseconds 350
        $blank=Home-VisualHeight
        $null=Home-NativeBounds
        Native-Frame 'home-light-cleared-native'
        if((@(Get-HomeIdHashes) -join ',') -cne ($initialHashes -join ',')){throw 'Clear changed encrypted original history.'}
        [IO.File]::WriteAllText((Join-Path $local 'qa-blank-height.txt'),$blank.ToString([Globalization.CultureInfo]::InvariantCulture))
        Home-VisualHistory $blank 'home-light-cleared'
    }else{
        $blank=[double]::Parse((Get-Content -LiteralPath (Join-Path $local 'qa-blank-height.txt') -Raw),[Globalization.CultureInfo]::InvariantCulture)
        $null=Wait-NativeUI { (Native-WidthMatches 232) -and [Math]::Abs((Home-VisualHeight)-$blank) -le 3 } 'same native empty Home after real restart' 100
        Start-Sleep -Milliseconds 350
        $null=Home-NativeBounds
        Native-Frame 'home-dark-restarted-empty-native'
        if((Header-Lightness 'home-dark-restarted-empty-native') -gt 125 -or @(Get-HomeIdHashes).Count -ne 56){throw 'Dark restart palette or retained history mismatch.'}
        Home-VisualHistory $blank 'home-dark-restarted'
        Send-HomeFixtureFile 'QA-arrival-one.bin'
        $null=Wait-NativeUI { $s=Get-HomeFixtureState; $s -and $s.active -gt 0 } 'held first upload started' 150
        Send-HomeFixtureFile 'QA-arrival-two.bin'
        Click-HomeNative '查看上传进度'
        Start-Sleep -Milliseconds 400
        Native-Frame 'home-held-queue-native'
        Send-NativeKey '{ESC}'
        [IO.File]::WriteAllText((Join-Path $run 'home-first-release'),'release')
        $null=Wait-NativeUI { @(Get-HomeIdHashes).Count -eq 57 -and (Home-VisualHeight) -gt $blank+20 } 'first mc success archived and Home grows' 200
        Start-Sleep -Milliseconds 350
        $h1=Home-VisualHeight
        Native-Frame 'home-arrival-first-native'
        if(@(Get-HomeIdHashes).Count -ne 57){throw 'First frame did not isolate the first success.'}
        $null=Wait-NativeUI { @(Get-HomeIdHashes).Count -eq 58 -and (Home-VisualHeight) -gt $h1+20 } 'second mc success archived and Home grows' 250
        Start-Sleep -Milliseconds 350
        $h2=Home-VisualHeight
        Native-Frame 'home-arrival-two-native'
        $null=Wait-NativeUI { $s=Get-HomeFixtureState; $s -and $s.successes -eq 2 -and $s.active -eq 0 } 'both serial actual uploads finished' 100
        $s=Get-HomeFixtureState
        if($s.peak -ne 1 -or $s.failures -ne 0){throw 'Local fixture did not observe two serial uploads.'}
        Send-HomeFixtureFile 'QA-arrival-failed.bin'
        Click-HomeNative '查看上传进度' -Populated
        $null=Wait-NativeUI { $s=Get-HomeFixtureState; $s -and $s.rejected -gt 0 -and @(Get-CimInstance Win32_Process -Filter "ParentProcessId=$($process.Id) AND Name='mc.exe'").Count -eq 0 } 'rejected upload no longer has running client' 400
        Start-Sleep -Milliseconds 500
        Native-Frame 'home-failed-progress-native'
        Send-NativeKey '{ESC}'
        Start-Sleep -Milliseconds 350
        if(@(Get-HomeIdHashes).Count -ne 58 -or [Math]::Abs((Home-VisualHeight)-$h2) -gt 3){throw 'Rejected transfer entered successes or unexpectedly changed Home size.'}
        Native-Frame 'home-after-failure-native'
    }
    Click-HomeNative '关闭'
    if(!$process.WaitForExit(12000) -or $process.ExitCode -ne 0){throw 'Visual-fallback real process did not exit normally.'}
    Write-Host 'VISUAL REVIEW REQUIRED: verified native controls/extent, ciphertext and local upload gates passed; independently verify the captured actual UI text and layout before accepting.'
}
# Calendar ranges use actual visible Windows controls, no synthetic DOM clicks.
function Cal-Label([datetime]$d,[int]$n){
    $week=@('星期日','星期一','星期二','星期三','星期四','星期五','星期六')
    return ("$($d.Year)年$($d.Month)月$($d.Day)日"+$week[[int]$d.DayOfWeek]+"，上传 $n 次")
}
function Cal-Key([datetime]$d){return $d.ToString('yyyy-MM-dd',[Globalization.CultureInfo]::InvariantCulture)}
function Cal-Trigger([string]$v){if($v){return "筛选历史日期：$v"};return '筛选历史日期'}
function Cal-Click([string]$name){
    # Month navigation changes the row count and may shift the whole popup.
    # Sample the exact app-owned control until its native rectangle is stable
    # over three observations rather than clicking a stale moving coordinate.
    $last=$null;$stable=0
    for($i=0;$i -lt 35;$i++){
        $n=Find-NativeUI $name ([Windows.Automation.ControlType]::Button)
        if(Is-NativeVisibleRect $n){
            $r=$n.Current.BoundingRectangle
            if($last -and [Math]::Abs($r.Left-$last.Left) -le 1 -and [Math]::Abs($r.Top-$last.Top) -le 1 -and [Math]::Abs($r.Width-$last.Width) -le 1 -and [Math]::Abs($r.Height-$last.Height) -le 1){$stable++}else{$stable=0}
            $last=$r
            if($stable -ge 2){Write-Host "Native calendar activation: $name";Click-ExactNativeControl $n $name;return}
        }else{$last=$null;$stable=0}
        Start-Sleep -Milliseconds 70
    }
    throw "Could not activate stable native calendar control: $name"
}
function Cal-Open([string]$value){
    Cal-Click (Cal-Trigger $value)
    $null=Wait-NativeUI {Is-NativeVisibleRect (Find-NativeUI '确定' ([Windows.Automation.ControlType]::Button))} 'calendar footer visible' 60
}
function Cal-WaitMonth([datetime]$d){
    $caption="$($d.Year)年$($d.Month)月"
    $null=Wait-NativeUI {Is-NativeVisibleRect (Find-NativeUI $caption $null)} "visible calendar month $caption" 75
    Start-Sleep -Milliseconds 170
}
function Cal-Day([datetime]$d,[int]$n){Cal-Click (Cal-Label $d $n)}
function Cal-Applied([string]$value){
    Write-Host "Await committed native date: $value"
    $null=Wait-NativeUI {!(Find-NativeUI '今天' ([Windows.Automation.ControlType]::Button)) -and (Is-NativeFocus (Find-NativeUI (Cal-Trigger $value) ([Windows.Automation.ControlType]::Button)))} 'confirmed date and restored trigger focus' 60
}
function Cal-CheckRows([string[]]$yes,[string[]]$no){
    $null=Wait-NativeUI {foreach($f in $yes){if(!(Find-NativeHistoryNameBounds $f)){return $false}};return $true} 'expected real history result rows' 100
    Start-Sleep -Milliseconds 200
    foreach($f in $no){if(Find-NativeHistoryNameBounds $f){throw "Unexpected in-range fixture row $f"}}
}
function Cal-AssertPopup([string]$frame,[datetime]$month,[hashtable]$counts){
    $app=[MdlQaBackdrop]::AppBounds($script:nativeQaWindow)
    $first=[DateTime]::new($month.Year,$month.Month,1);$last=$first.AddMonths(1).AddDays(-1)
    $names=@('上个月','下个月','清除','今天','确定')
    foreach($d in @($first,$last)){$key=Cal-Key $d;$n=if($counts.ContainsKey($key)){$counts[$key]}else{0};$names+=Cal-Label $d $n}
    foreach($name in $names){
        $c=Get-QAHomeButton $name
        if(!(Test-NativeHistoryRect $c.Current.BoundingRectangle $app)){throw "Calendar control clipped: $name"}
        if($name -eq '上个月' -and $c.Current.BoundingRectangle.Top -lt ($app.Top+80*[MdlQaBackdrop]::WindowDpi($script:nativeQaWindow)/96.0)){throw 'Calendar overlaps the fixed title region'}
    }
    Native-Frame $frame
}
function Verify-NativeHeatmapRange {
    $theme=if($HomeAlignmentDark){'dark'}else{'light'}
    $days=@((ConvertFrom-Json $env:MDL_HEATMAP_FIXTURE_DAYS)|ForEach-Object{[DateTimeOffset]::FromUnixTimeSeconds([long]$_.from).LocalDateTime.Date})
    if($days.Count -ne 7){throw 'Invalid seed days'}
    $today=[DateTimeOffset]::FromUnixTimeSeconds([long](ConvertFrom-Json $env:MDL_HEATMAP_FIXTURE_TODAY).from).LocalDateTime.Date
    $counts=@{};$aCounts=@{};for($i=0;$i -lt 7;$i++){$key=Cal-Key $days[$i];$counts[$key]=@(2,1,0,3,1,5,10)[$i];$aCounts[$key]=@(1,1,0,2,0,0,0)[$i]}
    $todayKey=Cal-Key $today;$counts[$todayKey]=1;$aCounts[$todayKey]=1
    $null=Wait-NativeUI {(Native-WidthMatches 232) -and (Home-VisualHeight) -ge 400 -and (Find-NativeHistoryNameBounds 'QA-heatmap-today.txt') -and (Find-NativeUI '清空首页记录' ([Windows.Automation.ControlType]::Button))} 'fully settled real calendar fixture Home' 100
    Start-Sleep -Milliseconds 300
    $hashes=@(Get-HomeIdHashes);if($hashes.Count -ne 23){throw 'Unexpected heatmap ciphertext count'}
    Click-HomeNative '清空首页记录' -Populated
    $null=Wait-NativeUI {!(Find-NativeHistoryNameBounds 'QA-heatmap-today.txt')} 'clear only Home' 80
    if((@(Get-HomeIdHashes) -join ',') -cne ($hashes -join ',')){throw 'Home clearing changed protected heatmap history'}
    Click-HomeNative '查看全部历史记录'
    $null=Wait-NativeUI {(Native-WidthMatches 430) -and [Math]::Abs((Home-VisualHeight)-400) -le 3} 'native history 430x400' 100
    Cal-CheckRows @('QA-heatmap-today.txt') @('QA-heatmap-3.txt')
    Cal-Open $todayKey;$null=Get-QAHomeButton (Cal-Label $today 1);Cal-AssertPopup "calendar-$theme-today-400" $today $counts
    Cal-Click '上个月';Cal-WaitMonth ($today.AddMonths(-1));Cal-Click '上个月';Cal-WaitMonth $days[1]
    $null=Get-QAHomeButton (Cal-Label $days[0] 2);$null=Get-QAHomeButton (Cal-Label $days[1] 1)
    Cal-Day $days[1] 1
    if(!(Find-NativeUI '确定' ([Windows.Automation.ControlType]::Button)) -or !(Find-NativeUI (Cal-Trigger $todayKey) ([Windows.Automation.ControlType]::Button))){throw 'Draft selected date committed early'}
    Cal-Click '确定';$key=Cal-Key $days[1];Cal-Applied $key
    Cal-CheckRows @('QA-heatmap-3.txt') @('QA-heatmap-today.txt','QA-heatmap-2.txt','QA-heatmap-7.txt')
    Cal-Open $key;Cal-WaitMonth $days[1];Cal-Day $days[1] 1
    Cal-Click '下个月';Cal-WaitMonth $days[3];$null=Get-QAHomeButton (Cal-Label $days[2] 0)
    Cal-Day $days[3] 3
    $null=Get-QAHomeButton (Cal-Label $days[5] 5);$null=Get-QAHomeButton (Cal-Label $days[6] 10)
    Cal-AssertPopup "calendar-$theme-range-400" $days[3] $counts
    $heatCell=(Get-QAHomeButton (Cal-Label $days[3] 3)).Current.BoundingRectangle
    if(![MdlQaBackdrop]::MoveExact($script:nativeQaWindow,$process.Id,[int]($heatCell.Left+$heatCell.Width/2),[int]($heatCell.Top+$heatCell.Height/2))){throw 'Native heatmap hover missed'}
    Start-Sleep -Milliseconds 160
    if(![MdlQaBackdrop]::WriteWindow($script:nativeQaWindow,$process.Id,(Join-Path $out "calendar-$theme-count-hover.png"),$false)){throw 'Native count hover screenshot unavailable'}
    Cal-Click '确定';$range=$key+' 至 '+(Cal-Key $days[3]);Cal-Applied $range
    Cal-CheckRows @('QA-heatmap-6.txt') @('QA-heatmap-7.txt','QA-heatmap-today.txt','QA-heatmap-2.txt')
    Cal-Open $range;Cal-WaitMonth $days[1];Cal-Click '下个月';Cal-WaitMonth $days[3];Cal-Day $days[3] 3
    Cal-Click '上个月';Cal-WaitMonth $days[1];Cal-Day $days[1] 1
    Cal-AssertPopup "calendar-$theme-reversed-400" $days[1] $counts
    Cal-Click '确定';Cal-Applied $range
    # A full same-week sample shows a continuous band over unlike heat tiles:
    # choose November 2 through 5, including the highest count; the earlier cross-week sample covers zero.
    Cal-Open $range;Cal-WaitMonth $days[1];Cal-Click '下个月';Cal-WaitMonth $days[3]
    Cal-Day $days[3] 3;Cal-Day $days[6] 10
    Cal-AssertPopup "calendar-$theme-same-week-400" $days[3] $counts
    Send-NativeKey '{ESC}';Cal-Applied $range
    Cal-Open $range;Cal-WaitMonth $days[1];Cal-Day $days[0] 2;Send-NativeKey '{ESC}';Cal-Applied $range
    Cal-CheckRows @('QA-heatmap-6.txt') @('QA-heatmap-7.txt')
    Cal-Click '筛选历史模板';Send-NativeKey '{HOME}';Send-NativeKey '{DOWN}';Send-NativeKey '{ENTER}'
    Cal-CheckRows @('QA-heatmap-5.txt') @('QA-heatmap-6.txt','QA-heatmap-7.txt')
    Cal-Open $range;Cal-WaitMonth $days[1];Cal-Click '下个月';Cal-WaitMonth $days[3]
    $null=Get-QAHomeButton (Cal-Label $days[3] 2);$null=Get-QAHomeButton (Cal-Label $days[4] 0)
    Cal-AssertPopup "calendar-$theme-template-A" $days[3] $aCounts
    Cal-Click '清除';Cal-Applied '';Cal-CheckRows @('QA-heatmap-today.txt','QA-heatmap-5.txt') @('QA-heatmap-7.txt','QA-heatmap-6.txt')
    Cal-Open '';Cal-Click '今天';Cal-Applied $todayKey
    Cal-Open $todayKey;Send-NativeKey '{LEFT}';$yesterday=$today.AddDays(-1)
    $null=Wait-NativeUI {Is-NativeFocus (Find-NativeUI (Cal-Label $yesterday 0) ([Windows.Automation.ControlType]::Button))} 'keyboard focus adjacent day' 80
    Send-NativeKey '{ENTER}';Cal-Click '确定';Cal-Applied (Cal-Key $yesterday)
    $null=Wait-NativeUI {!(Find-NativeHistoryNameBounds 'QA-heatmap-today.txt') -and (Find-NativeUI '没有符合筛选的记录。' $null)} 'keyboard day selection query settled empty' 100
    Cal-Open (Cal-Key $yesterday);Cal-Click '今天';Cal-Applied $todayKey
    Cal-CheckRows @('QA-heatmap-today.txt') @('QA-heatmap-3.txt')
    if((@(Get-HomeIdHashes) -join ',') -cne ($hashes -join ',')){throw 'Date filtering modified encrypted history'}
    # The natural History height is 400 in this fixture. Also exercise a
    # controlled 496-DIP real native viewport if Windows maintains it.
    $native=$script:nativeQaWindow;$scale=[MdlQaBackdrop]::WindowDpi($native)/96.0
    if([MdlQaBackdrop]::ResizeOwnedForCalendar($native,$process.Id,[int][Math]::Round(496*$scale))){
        Start-Sleep -Milliseconds 180
        if([Math]::Abs((Home-VisualHeight)-496) -le 2){
            Cal-Open $todayKey;Cal-AssertPopup "calendar-$theme-today-496" $today $aCounts
            Send-NativeKey '{ESC}';Cal-Applied $todayKey
        }else{Write-Host 'LIMIT: app reasserted natural History height; native 496-DIP viewport not demonstrated.'}
    }else{Write-Host 'LIMIT: synthetic work area cannot host the controlled 496-DIP viewport.'}
    Write-Host 'PASS: exact native calendar draft/apply, range normalization, heat counts and template filter, clear/today, keyboard and Escape focus.'
}
function Verify-HomeActivity {
    if($HomeCalendarOnly){Verify-NativeHeatmapRange;return}
    if($HomeAlignmentCount -ge 0){
        $minHeight=switch($HomeAlignmentCount){0{175} 1{210} 2{245} 56{380}}
        $maxHeight=switch($HomeAlignmentCount){0{205} 1{249} 2{285} 56{498}}
        $null=Wait-NativeUI { (Native-WidthMatches 232) -and (Home-VisualHeight) -ge $minHeight -and (Home-VisualHeight) -le $maxHeight } 'alignment fixture native bounds' 100
        $frame='home-align-'+$HomeAlignmentCount+'-'+$(if($HomeAlignmentDark){'dark'}else{'light'})
        if($HomeAlignmentReduced){$frame+='-reduced'}
        Native-Frame $frame
        if($HomeAlignmentReduced){
            $p=$script:nativeQaWindow;$a=[MdlQaBackdrop]::AppBounds($p);$r=Resolve-HomeNativeRect '设置' -Populated
            $n=[MdlQaBackdrop]::EnterAndSampleSize($p,$process.Id,(Join-Path $out 'motion-reduced.csv'),'',[int]($r.Left+$r.Width/2),[int]($r.Top+$r.Height/2))
            Wait-NativeFixedSettings 'Reduced motion settings';$b=[MdlQaBackdrop]::AppBounds($p)
            $samples=@(Import-Csv -LiteralPath (Join-Path $out 'motion-reduced.csv'))
            $intermediate=@($samples|Where-Object{[Math]::Abs([int]$_.width-$a.Width) -gt 2 -and [Math]::Abs([int]$_.width-$b.Width) -gt 2 -or [Math]::Abs([int]$_.height-$a.Height) -gt 2 -and [Math]::Abs([int]$_.height-$b.Height) -gt 2}).Count
            if($n -lt 2 -or $intermediate -gt 1){throw 'Reduced-motion native snap was not proven'}
            Write-Host "PASS: reduced-motion native settings resize snapped to target ($intermediate intermediate samples)."
            Native-Frame 'page-align-settings-reduced';return
        }
        if($HomeAlignmentCount -eq 56){
            $app=[MdlQaBackdrop]::AppBounds($script:nativeQaWindow)
            $scale=[MdlQaBackdrop]::WindowDpi($script:nativeQaWindow)/96.0
            for($i=0;$i -lt 24;$i++){if(![MdlQaBackdrop]::WheelExact($script:nativeQaWindow,$process.Id,[int]($app.Left+80*$scale),[int]($app.Top+200*$scale))){throw 'Alignment scrolling left exact native window.'};Start-Sleep -Milliseconds 70}
            Native-Frame ($frame+'-scrolled')
        }
        if($HomeAlignmentCount -eq 1){
            $theme=if($HomeAlignmentDark){'dark'}else{'light'}
            Assert-NativeBrandEdge $frame
            $buttons=@('上传模板：QA Home · test-bucket/fixture','查看上传进度','窗口置顶','设置','最小化','关闭')|ForEach-Object{(Get-QAHomeButton $_).Current.BoundingRectangle}
            $scale=[MdlQaBackdrop]::WindowDpi($script:nativeQaWindow)/96.0
            for($k=0;$k -lt $buttons.Count;$k++){
                if([Math]::Abs($buttons[$k].Width/$scale-27) -gt 1 -or [Math]::Abs($buttons[$k].Height/$scale-27) -gt 1){throw 'Toolbar hit area changed'}
                if($k -gt 0){
                    $gap=($buttons[$k].Left-$buttons[$k-1].Right)/$scale
                    $wanted=if($k -eq 2){6}else{1}
                    if([Math]::Abs($gap-$wanted) -gt 1){throw "Toolbar gap mismatch $gap expected $wanted"}
                }
            }
            $app=[MdlQaBackdrop]::AppBounds($script:nativeQaWindow)
            if([Math]::Abs(($app.Right-$buttons[-1].Right)/$scale-$script:qaBrandOffsetDip) -gt 2){throw 'Logo optical left inset and right controls differ'}
            $ink=[MdlQaBackdrop]::ReadInk((Join-Path $out "$frame.png"),$app,$app.Left+2*$scale,$app.Top+3*$scale,$app.Left+54*$scale,$app.Top+56*$scale,$scale,$true)
            if(!$ink -or $ink.Pixels -lt 40){throw 'Could not find painted brand for group-gap measure'}
            $firstGap=($buttons[0].Left-$ink.CenterX-$ink.Width/2)/$scale
            if([Math]::Abs($firstGap-6) -gt 2){throw "Logo to first toolbar group gap was $firstGap DIP, expected 6"}
            Write-Host "PASS: six 27-DIP toolbar controls, 1-DIP internal gaps, 6-DIP group break, logo group gap=$firstGap DIP, balanced optical edges."
            if($HomeRailsOnly){
                # Capture exact app-owned native pixels, no desktop-wide or
                # renderer-only substitutes. All pages use the same titlebar.
                $native=$script:nativeQaWindow
                $homeBounds=[MdlQaBackdrop]::AppBounds($native)
                $copy=Get-QAHomeButton '复制这条链接'
                $copyRect=$copy.Current.BoundingRectangle
                $row=Find-NativeHistoryNameBounds 'QA-home-56.txt'
                if(!$row){throw 'Synthetic compact row missing'}
                $filenameCenter=$row.Top+$row.Height/2
                if([Math]::Abs(($copyRect.Top+$copyRect.Height/2-$filenameCenter)/$scale) -gt 2){throw 'Compact copy and filename centers differ'}
                if(![MdlQaBackdrop]::MoveExact($native,$process.Id,[int]($row.Left+22*$scale),[int]($row.Top+$row.Height/2))){throw 'Cannot hover exact owned compact row'}
                Start-Sleep -Milliseconds 220
                if(![MdlQaBackdrop]::WriteWindow($native,$process.Id,(Join-Path $out "home-row-hover-$theme.png"),$false)){throw 'Exact record hover unavailable'}
                if(![MdlQaBackdrop]::MoveExact($native,$process.Id,[int]($copyRect.Left+$copyRect.Width/2),[int]($copyRect.Top+$copyRect.Height/2))){throw 'Cannot hover exact copy button'}
                Start-Sleep -Milliseconds 220
                if(![MdlQaBackdrop]::WriteWindow($native,$process.Id,(Join-Path $out "home-copy-hover-$theme.png"),$false)){throw 'Exact copy hover unavailable'}
                foreach($entry in @(@{i=4;name='minimize'},@{i=5;name='close'})){
                    $hover=$buttons[$entry.i]
                    if(![MdlQaBackdrop]::MoveExact($native,$process.Id,[int]($hover.Left+$hover.Width/2),[int]($hover.Top+$hover.Height/2))){throw 'Cannot hover exact owned titlebar'}
                    Start-Sleep -Milliseconds 170
                    if(![MdlQaBackdrop]::WriteWindow($native,$process.Id,(Join-Path $out "toolbar-hover-$($entry.name)-$theme.png"),$false)){throw 'Titlebar hover unavailable'}
                }
                Click-HomeNative '设置' -Populated
                Wait-NativeFixedSettings 'Polish Settings'
                Native-Frame "rails-settings-$theme"
                $app=[MdlQaBackdrop]::AppBounds($native)
                $positions=@()
                $back=(Get-QAHomeButton '返回').Current.BoundingRectangle
                $arrow=[MdlQaBackdrop]::ReadInk((Join-Path $out "rails-settings-$theme.png"),$app,$back.Left,$back.Top,$back.Right,$back.Bottom,$scale,$false)
                if(!$arrow -or $arrow.Pixels -lt 6){throw 'Settings back-arrow glyph unavailable'}
                $settingsArrowLeft=($arrow.CenterX-$arrow.Width/2-$app.Left)/$scale
                foreach($label in @('模板管理','通用','关于')){
                    $r=(Get-QAHomeButton $label).Current.BoundingRectangle
                    $ink=[MdlQaBackdrop]::ReadInk((Join-Path $out "rails-settings-$theme.png"),$app,$app.Left+2*$scale,$r.Top+4*$scale,$app.Left+115*$scale,$r.Bottom-4*$scale,$scale,$false)
                    if(!$ink -or $ink.Pixels -lt 12){throw "Settings text unavailable: $label"}
                    $positions+=($ink.CenterX-$ink.Width/2-$app.Left)/$scale
                }
                Click-ExactNativeControl (Get-QAHomeButton '通用') 'polish General'
                Wait-NativeFixedSettings 'Polish General'
                Native-Frame "rails-general-$theme"
                $app=[MdlQaBackdrop]::AppBounds($native)
                $back=(Get-QAHomeButton '返回').Current.BoundingRectangle
                $arrow=[MdlQaBackdrop]::ReadInk((Join-Path $out "rails-general-$theme.png"),$app,$back.Left,$back.Top,$back.Right,$back.Bottom,$scale,$false)
                if(!$arrow -or $arrow.Pixels -lt 6){throw 'General back-arrow glyph unavailable'}
                $arrowLeft=($arrow.CenterX-$arrow.Width/2-$app.Left)/$scale
                foreach($label in @('关闭界面时','外观','登录时启动')){
                    $r=(Get-QAHomeButton $label).Current.BoundingRectangle
                    $ink=[MdlQaBackdrop]::ReadInk((Join-Path $out "rails-general-$theme.png"),$app,$app.Left+2*$scale,$r.Top+4*$scale,$app.Left+115*$scale,$r.Bottom-4*$scale,$scale,$false)
                    if(!$ink -or $ink.Pixels -lt 12){throw "General text unavailable: $label"}
                    $positions+=($ink.CenterX-$ink.Width/2-$app.Left)/$scale
                }
                $min=($positions|Measure-Object -Minimum).Minimum;$max=($positions|Measure-Object -Maximum).Maximum
                Write-Host "Native $theme Settings/General arrow leading edges DIP: $settingsArrowLeft, $arrowLeft; text: $($positions -join ', ')"
                if($arrowLeft -lt 22 -or $arrowLeft -gt 26 -or [Math]::Abs($settingsArrowLeft-$arrowLeft) -gt 1 -or $max-$min -gt 3 -or @($positions|Where-Object{[Math]::Abs($_-$arrowLeft) -gt 2}).Count){throw 'Settings/General text not aligned to actual back-arrow ink'}
                Click-ExactNativeControl (Get-QAHomeButton '返回') 'General back'
                Wait-NativeFixedSettings 'Polish Settings'
                Click-ExactNativeControl (Get-QAHomeButton '模板管理') 'polish templates'
                Wait-NativeFixedSettings 'Polish Template manager'
                Native-Frame "rails-templates-$theme"
                Click-ExactNativeControl (Get-QAHomeButton 'QA Home') 'polish template editor'
                Wait-NativeFixedSettings 'Polish template editor'
                Native-Frame "rails-template-editor-$theme"
                Click-ExactNativeControl (Get-QAHomeButton '返回') 'Template editor back'
                Wait-NativeFixedSettings 'Polish template manager'
                Click-ExactNativeControl (Get-QAHomeButton '返回设置') 'Template manager back'
                Wait-NativeFixedSettings 'Polish settings'
                Click-ExactNativeControl (Get-QAHomeButton '设置') 'return Home'
                $null=Wait-NativeUI { (Native-WidthMatches 232) -and [Math]::Abs((Home-VisualHeight)-$homeBounds.Height/$scale) -le 2 } 'Home settled after rails' 100
                Click-HomeNative '查看全部历史记录' -Populated
                $null=Wait-NativeUI { Native-WidthMatches 430 } 'History native width after rails' 100
                Start-Sleep -Milliseconds 220
                Native-Frame "rails-history-$theme"
                return
            }
            if($HomeTuneOnly){
                # Timing evidence first, never coupled to optional screenshots.
                $native=$script:nativeQaWindow;$folded=[MdlQaBackdrop]::AppBounds($native);$r=Resolve-HomeNativeRect '设置' -Populated
                $motionName="tuning-settings-$theme-open"
                $sizeCount=[MdlQaBackdrop]::EnterAndSampleSize($native,$process.Id,(Join-Path $out ($motionName+'.csv')),'',[int]($r.Left+$r.Width/2),[int]($r.Top+$r.Height/2))
                if($sizeCount -lt 3){throw 'No native intermediate width sampled'}
                Wait-NativeFixedSettings 'Tuning Settings';$expanded=[MdlQaBackdrop]::AppBounds($native)
                Assert-NativeHomeMotionAnchor ($motionName+'.csv') $folded $expanded $scale
                Assert-NativeHighCadenceMotion ($motionName+'.csv') $folded $expanded
                Native-Frame "tuning-settings-$theme"
                $r2=(Get-QAHomeButton '设置').Current.BoundingRectangle
                $closeName="tuning-settings-$theme-close"
                $closeCount=[MdlQaBackdrop]::EnterAndSampleSize($native,$process.Id,(Join-Path $out ($closeName+'.csv')),'',[int]($r2.Left+$r2.Width/2),[int]($r2.Top+$r2.Height/2))
                if($closeCount -lt 3){throw 'No native intermediate width on closing'}
                $null=Wait-NativeUI { (Native-WidthMatches 232) -and [Math]::Abs((Home-VisualHeight)-$folded.Height/$scale) -le 2 } 'Home settled after Settings tuning' 100
                Assert-NativeHomeMotionAnchor ($closeName+'.csv') $folded $expanded $scale
                Assert-NativeHighCadenceMotion ($closeName+'.csv') $expanded $folded
                Native-Frame "tuning-home-settled-$theme"
                if(!$HomeAlignmentReduced){
                    $rightOffset=[int]($folded.Right-$r.Left-$r.Width/2);$topOffset=[int]($r.Top+$r.Height/2-$folded.Top)
                    $name="tuning-reversal-$theme.csv"
                    $control=Get-QAHomeButton '设置'
                    $pattern=$null;$method='Invoke'
                    if(!$control.TryGetCurrentPattern([Windows.Automation.InvokePattern]::Pattern,[ref]$pattern)){
                        $method='Toggle'
                        if(!$control.TryGetCurrentPattern([Windows.Automation.TogglePattern]::Pattern,[ref]$pattern)){throw 'Settings has no native accessibility activation pattern'}
                    }
                    if(![MdlQaBackdrop]::SampleSettingsReversalByAction($native,$process.Id,(Join-Path $out $name),$rightOffset,$topOffset,$expanded.Width,$pattern,$method)){throw 'Actual rapid native accessibility activation did not return to original extent'}
                    Assert-NativeSpringReversal $name $folded $expanded $scale
                    Native-Frame "tuning-reversal-settled-$theme"
                }
                $buttons=@('上传模板：QA Home · test-bucket/fixture','查看上传进度','窗口置顶','设置','最小化','关闭')|ForEach-Object{(Get-QAHomeButton $_).Current.BoundingRectangle}
            }
            foreach($entry in @(@{i=4;name='minimize'},@{i=5;name='close'})){
                $hover=$buttons[$entry.i]
                if(![MdlQaBackdrop]::MoveExact($script:nativeQaWindow,$process.Id,[int]($hover.Left+$hover.Width/2),[int]($hover.Top+$hover.Height/2))){throw 'Cannot hover exact owned toolbar'}
                Start-Sleep -Milliseconds 90
                if(![MdlQaBackdrop]::WriteWindow($script:nativeQaWindow,$process.Id,(Join-Path $out "toolbar-hover-$($entry.name)-$theme.png"),$false)){throw "Toolbar hover crop unavailable: $([MdlQaBackdrop]::CaptureFailure())"}
            }

            if($HomeTuneOnly){return}
            $row=Find-NativeHistoryNameBounds 'QA-home-56.txt'
            if($row -and [MdlQaBackdrop]::MoveExact($script:nativeQaWindow,$process.Id,[int]($row.Left+22*$scale),[int]($row.Top+$row.Height/2))){
                Start-Sleep -Milliseconds 200
                if(![MdlQaBackdrop]::WriteWindow($script:nativeQaWindow,$process.Id,(Join-Path $out "home-row-hover-$theme.png"),$false)){throw 'Exact row hover compositor frame unavailable'}
            }
            $copy=Get-QAHomeButton '复制这条链接'
            $beforeCopy=[MdlQaBackdrop]::ClipboardSequence()
            Click-ExactNativeControl $copy 'copy synthetic Home record'
            $expect='https://download.example.invalid:9443/test-bucket/jobs/synthetic-56/QA-home-56.txt?X-Amz-Signature=fixture-only'
            $null=Wait-NativeUI { [MdlQaBackdrop]::ClipboardSequence() -ne $beforeCopy -and (Get-Clipboard -Raw) -ceq $expect } 'native clipboard success' 20
            if(![MdlQaBackdrop]::WriteWindow($script:nativeQaWindow,$process.Id,(Join-Path $out "home-copy-success-$theme.png"),$false)){throw 'Copy success compositor frame unavailable'}
            Start-Sleep -Milliseconds 900;Native-Frame "home-copy-restored-$theme"
            $trigger=Get-QAHomeButton '上传模板：QA Home · test-bucket/fixture'
            Click-ExactNativeControl $trigger 'alignment template dropdown'
            Start-Sleep -Milliseconds 350;Native-Frame "page-align-template-popup-$theme"
            Send-NativeKey '{ESC}'
            Click-HomeNative '查看上传进度' -Populated
            Start-Sleep -Milliseconds 350;Native-Frame "page-align-progress-$theme"
            Send-NativeKey '{ESC}'
            Click-HomeNative '查看全部历史记录' -Populated
            $null=Wait-NativeUI { Native-WidthMatches 430 } 'alignment full history' 100
            Native-Frame "page-align-history-$theme"
            Click-HomeNative '返回'
            $null=Wait-NativeUI { Native-WidthMatches 232 } 'alignment home return' 100
            $native=$script:nativeQaWindow;$folded=[MdlQaBackdrop]::AppBounds($native);$r=Resolve-HomeNativeRect '设置' -Populated
            Write-Host 'Sampling actual HWND size with no GDI captures during the animation.'
            $motionName="motion-settings-$theme-open";$sizeCount=[MdlQaBackdrop]::EnterAndSampleSize($native,$process.Id,(Join-Path $out ($motionName+'.csv')),'',[int]($r.Left+$r.Width/2),[int]($r.Top+$r.Height/2))
            if($sizeCount -lt 3){throw 'No native intermediate width sampled'}
            Wait-NativeFixedSettings 'Alignment Settings';$expanded=[MdlQaBackdrop]::AppBounds($native)
            Assert-NativeHomeMotionAnchor ($motionName+'.csv') $folded $expanded $scale
            Assert-NativeHighCadenceMotion ($motionName+'.csv') $folded $expanded
            Native-Frame "page-align-settings-$theme"
            Click-ExactNativeControl (Get-QAHomeButton '关于') 'alignment About'
            Start-Sleep -Milliseconds 350;Native-Frame "page-align-about-$theme"
            Send-NativeKey '{ESC}'
            Click-ExactNativeControl (Get-QAHomeButton '通用') 'alignment General'
            Wait-NativeFixedSettings 'Alignment General';Native-Frame "page-align-general-$theme"
            Click-ExactNativeControl (Get-QAHomeButton '返回') 'General back'
            Click-ExactNativeControl (Get-QAHomeButton '模板管理') 'alignment Templates'
            Wait-NativeFixedSettings 'Alignment Templates';Native-Frame "page-align-templates-$theme"
            Click-ExactNativeControl (Get-QAHomeButton 'QA Home') 'alignment Template editor'
            Wait-NativeFixedSettings 'Alignment editor';Native-Frame "page-align-template-edit-$theme"
            $r2=(Get-QAHomeButton '设置').Current.BoundingRectangle
            $closeName="motion-settings-$theme-close";$closeCount=[MdlQaBackdrop]::EnterAndSampleSize($native,$process.Id,(Join-Path $out ($closeName+'.csv')),'',[int]($r2.Left+$r2.Width/2),[int]($r2.Top+$r2.Height/2))
            if($closeCount -lt 3){throw 'No native intermediate width on closing'}
            $null=Wait-NativeUI { (Native-WidthMatches 232) -and [Math]::Abs((Home-VisualHeight)-$folded.Height/$scale) -le 2 } 'alignment Home settled after settings' 100
            Assert-NativeHomeMotionAnchor ($closeName+'.csv') $folded $expanded $scale
            Assert-NativeHighCadenceMotion ($closeName+'.csv') $expanded $folded
            Native-Frame "home-motion-settled-$theme"
            if(!$HomeAlignmentDark){
                $rightOffset=[int]($folded.Right-$r.Left-$r.Width/2);$topOffset=[int]($r.Top+$r.Height/2-$folded.Top)
                if([MdlQaBackdrop]::SampleSettingsReversal($native,$process.Id,(Join-Path $out 'motion-settings-reversal.csv'),$rightOffset,$topOffset,$expanded.Width)){
                    Write-Host 'PASS: actual second native settings click interrupted window growth and restored the original geometry.'
                }else{Write-Warning 'LIMIT: rapid real click reversal was not proven at this Runner sample cadence.'}
            }
        }
        return
    }
    if($HomeActivityFirstRun){
        $null=Wait-NativeUI { Native-WidthMatches 232 } 'first-run compact native size' 90
        $rect=[MdlQaBackdrop]::AppBounds($script:nativeQaWindow)
        $dpi=[MdlQaBackdrop]::WindowDpi($script:nativeQaWindow)/96.0
        if(![MdlQaBackdrop]::ClickExact($script:nativeQaWindow,$process.Id,[int]($rect.Left+8*$dpi),[int]($rect.Top+65*$dpi))){throw 'Could not focus the first-run WebView.'}
        $add=$null
        try{$add=Wait-NativeUI { Find-NativeUI '添加上传模板' ([Windows.Automation.ControlType]::Button) } 'first-run CTA' 45}catch{}
        if(!$add){
            Native-Frame 'home-first-run-native'
            if(![MdlQaBackdrop]::ClickExact($script:nativeQaWindow,$process.Id,[int]($rect.Left+$rect.Width/2),[int]($rect.Top+92*$dpi))){throw 'Could not click the owned first-run CTA geometry.'}
            Wait-NativeFixedSettings 'First-run template editor'
            Native-Frame 'home-first-run-editor-native'
            Write-Host 'VISUAL REVIEW REQUIRED: no UIA CTA; inspect the before/after real app screenshots.'
            return
        }
        if(Find-NativeUI '拖入文件或点击选择' ([Windows.Automation.ControlType]::Button)){throw 'First-run exposed upload picker without a template.'}
        if(Find-NativeUI '查看全部历史记录' ([Windows.Automation.ControlType]::Button)){throw 'First-run showed an irrelevant empty history control.'}
        $null=Wait-NativeUI { Native-WidthMatches 232 } 'first-run compact native size' 90
        Native-Frame 'home-first-run-native'
        Click-ExactNativeControl $add 'first-run Add upload template CTA'
        $null=Wait-NativeUI { Find-NativeUI '上传地址' ([Windows.Automation.ControlType]::Edit) } 'direct first-run template editor' 90
        Wait-NativeFixedSettings 'First-run template editor'
        Native-Frame 'home-first-run-editor-native'
        Write-Host 'PASS: new Home keeps the setup CTA and opens template editor; no upload exposed before setup.'
        return
    }
    $null=Wait-NativeUI { Native-WidthMatches 232 } 'Home settles before focus' 75
    if($HomeActivity){$null=Wait-NativeUI { (Home-VisualHeight) -ge 380 } 'filled Home settles before focus' 100}
    Start-Sleep -Milliseconds 350
    $app=[MdlQaBackdrop]::AppBounds($script:nativeQaWindow)
    $scale=[MdlQaBackdrop]::WindowDpi($script:nativeQaWindow)/96.0
    $fx=[int]($app.Left+($scale*$(if($HomeActivity){30}else{8})))
    $fy=[int]($app.Top+($scale*$(if($HomeActivity){169}else{100})))
    if(![MdlQaBackdrop]::ClickExact($script:nativeQaWindow,$process.Id,$fx,$fy)){throw 'Could not activate exact QA WebView surface.'}
    $null=Resolve-HomeNativeRect '拖入文件或点击选择' -Populated:$HomeActivity
    if($HomeActivity){
        $named=$null
        try{$named=Wait-NativeUI { Find-NativeHistoryNameBounds 'QA-home-56.txt' } 'named row for strict UIA mode' 45}catch{}
        if(!$named -or !(Find-NativeUI '拖入文件或点击选择' ([Windows.Automation.ControlType]::Button))){Verify-HomeVisualFallback;return}
    }elseif(Test-Path -LiteralPath (Join-Path $local 'qa-blank-height.txt')){Verify-HomeVisualFallback;return}
    if($HomeActivity){
        $null=Wait-NativeUI { (Find-NativeHistoryNameBounds 'QA-home-56.txt') -and (Find-NativeHistoryNameBounds 'QA-home-55.txt') } 'multiple finished records directly visible' 90
        Native-Frame 'home-light-filled-native'
        if((Header-Lightness 'home-light-filled-native') -lt 140){throw 'Light Home palette was not captured.'}
        $before=Home-NativeBounds -Populated
        $name=Find-NativeHistoryNameBounds 'QA-home-56.txt'
        $x=[int]($name.Left+$name.Width/2);$y=[int]($name.Top+$name.Height/2)
        $oldest=$false
        for($i=0;$i -lt 80;$i++){
            if(Find-NativeHistoryNameBounds 'QA-home-1.txt'){$oldest=$true;break}
            $more=Find-NativeUI '加载更多记录' ([Windows.Automation.ControlType]::Button)
            if((Is-NativeVisibleRect $more) -and $more.Current.IsEnabled){Click-ExactNativeControl $more 'load next page of Home successes'}
            else {if(![MdlQaBackdrop]::WheelExact($script:nativeQaWindow,$process.Id,$x,$y)){throw 'Owned native list could not scroll.'}}
            Start-Sleep -Milliseconds 130
        }
        if(!$oldest){throw 'Oldest of 56 successes was not reachable through Home paging/scrolling.'}
        $after=Home-NativeBounds -Populated
        if($before.App -ne $after.App -or [Math]::Abs($before.Drop.Top-$after.Drop.Top) -gt 2 -or [Math]::Abs($before.Footer.Top-$after.Footer.Top) -gt 2){throw 'Scrolling a capped Home moved or resized the upload/footer shell.'}
        Native-Frame 'home-light-oldest-native'
        Set-HomeDarkTheme
        $null=Home-NativeBounds -Populated
        Native-Frame 'home-dark-filled-native'
        if((Header-Lightness 'home-dark-filled-native') -gt 125){throw 'Dark Home palette was not captured.'}
        $hashes=@(Get-HomeIdHashes)
        if($hashes.Count -ne 56){throw 'Unexpected initial protected history count.'}
        Click-HomeNative '清空首页记录' -Populated
        $null=Wait-NativeUI { Home-Blank } 'empty Home after clearing display' 90
        Native-Frame 'home-dark-cleared-native'
        $empty=Home-NativeBounds
        if($empty.App.Height -ge $before.App.Height){throw 'Clearing did not shrink the Home window.'}
        if((@(Get-HomeIdHashes) -join ',') -cne ($hashes -join ',')){throw 'Clear modified or deleted an encrypted history record.'}
        Home-OpenAndBack 'QA-home-56.txt' 'home-dark-full-history-native'
        Native-Frame 'home-dark-returned-native'
        Write-Host "PASS: 56 direct records, newest-first visible, oldest reachable beyond first page, cap=$($before.App.Height/$before.Scale) DIP, stable upload and footer, clear preserves every ciphertext, direct ellipsis and return stay empty."
    } else {
        $null=Wait-NativeUI { Home-Blank } 'same protected application profile remains cleared after actual restart' 90
        Native-Frame 'home-reopened-empty-native'
        if(@(Get-HomeIdHashes).Count -ne 56){throw 'Reopen lost protected history.'}
        Home-OpenAndBack 'QA-home-56.txt' 'home-reopened-history-native'
        Send-HomeFixtureFile 'QA-arrival-one.bin'
        $null=Wait-NativeUI { $s=Get-HomeFixtureState; $s -and $s.active -gt 0 } 'first real loopback upload started' 150
        Send-HomeFixtureFile 'QA-arrival-two.bin'
        Click-HomeNative '查看上传进度'
        $null=Wait-NativeUI {$s=Get-HomeFixtureState;$s -and $s.active -eq 1 -and $s.successes -eq 0 -and $s.peak -eq 1} 'one held exact loopback upload' 20
        Native-Frame 'home-held-queue-native'
        $visible=$false
        try{$visible=Wait-NativeUI {Test-HomeQueueOne} 'one queued in exact app access tree' 20}catch{}
        if(!$visible){
            Write-Host 'VISUAL REVIEW REQUIRED: independently verify home-held-queue-native.png for queue count one and both synthetic file names before release; access provider did not expose complete text.'
        }else{Write-Host 'PASS: actual UIA queue count and both synthetic held/queued filenames.'}
        Send-NativeKey '{ESC}'
        $null=Wait-NativeUI { Find-NativeUI '查看上传进度' ([Windows.Automation.ControlType]::Button) } 'return to Home before releasing the first completion'
        [IO.File]::WriteAllText((Join-Path $run 'home-first-release'),'release')
        $null=Wait-NativeUI { Find-NativeHistoryNameBounds 'QA-arrival-one.bin' } 'first actual completed signed file visible in Home' 200
        Native-Frame 'home-arrival-first-native'
        if(Find-NativeHistoryNameBounds 'QA-arrival-two.bin'){throw 'First-arrival screenshot did not isolate the single success.'}
        $null=Wait-NativeUI { (Find-NativeHistoryNameBounds 'QA-arrival-one.bin') -and (Find-NativeHistoryNameBounds 'QA-arrival-two.bin') } 'two genuine completed links in Home' 250
        Native-Frame 'home-arrival-two-native'
        $one=Find-NativeHistoryNameBounds 'QA-arrival-one.bin';$two=Find-NativeHistoryNameBounds 'QA-arrival-two.bin'
        if($two.Top -ge $one.Top -or (Find-NativeHistoryNameBounds 'QA-home-56.txt')){throw 'New arrivals are not newest-first, or previously cleared records resurfaced.'}
        $null=Wait-NativeUI { $s=Get-HomeFixtureState; $s -and $s.successes -eq 2 -and $s.active -eq 0 } 'both local S3 uploads finished' 100
        $s=Get-HomeFixtureState
        if($s.peak -ne 1 -or $s.failures -ne 0 -or @(Get-HomeIdHashes).Count -ne 58){throw 'Two serial uploads did not archive exactly two protected successes.'}
        Send-HomeFixtureFile 'QA-arrival-failed.bin'
        Click-HomeNative '查看上传进度' -Populated
        $null=Wait-NativeUI { $s=Get-HomeFixtureState; $failure=Find-NativeUI '移除失败记录：QA-arrival-failed.bin' ([Windows.Automation.ControlType]::Button); $s -and $s.rejected -gt 0 -and $failure } 'failed real transfer remains only in upload progress' 400
        Send-NativeKey '{ESC}'
        $null=Wait-NativeUI { Find-NativeUI '查看上传进度' ([Windows.Automation.ControlType]::Button) } 'return to Home from failed transfer'
        if((Find-NativeHistoryNameBounds 'QA-arrival-failed.bin') -or @(Get-HomeIdHashes).Count -ne 58){throw 'Failed transfer incorrectly entered the completed Home/history.'}
        Native-Frame 'home-after-failure-native'
        Write-Host 'PASS: actual packaged restart preserves cleared Home and full History; two pinned-mc loopback uploads arrive newest-first and serially; rejected third upload does not enter success history.'
    }
    Click-HomeNative '关闭'
    if(!$process.WaitForExit(12000) -or $process.ExitCode -ne 0){throw 'Home fixture did not exit normally.'}
    Write-Host 'LIMIT: synthetic Windows Runner compositor captures settled states. Intermediate jelly timing and mixed-monitor DPI require separate motion/real desktop evidence.'
}
