# Functions for the verified, app-owned native capture harness only.
function Initialize-HomeActivity {
    $profileDir = Join-Path $local 'MinioDropLink'
    if ($HomeActivity) {
        $source = Join-Path $temporaryRoot 'mdl-home-appdata-v1\MinioDropLink\history-v1'
        $files = @(Get-ChildItem -LiteralPath $source -File | Where-Object {
            $_.Name -match '^[0-9a-f]{32}\.dat$' -and !($_.Attributes -band [IO.FileAttributes]::ReparsePoint)
        })
        if ($files.Count -ne 56) { throw 'Expected exactly 56 protected synthetic home records.' }
        $dest = New-Item -ItemType Directory -Path (Join-Path $profileDir 'history-v1') -Force
        foreach ($file in $files) { Copy-Item -LiteralPath $file.FullName -Destination $dest.FullName }
        $port=9
        $theme=1
    } else {
        if (!(Test-Path -LiteralPath (Join-Path $profileDir 'history-v1') -PathType Container)) { throw 'Missing protected Home reopen fixture.' }
        $python = [Diagnostics.ProcessStartInfo]::new((Get-Command python -CommandType Application | Select-Object -First 1).Source)
        $python.UseShellExecute=$false
        $python.Arguments='"'+(Join-Path $repoRoot 'tests\tauri_home_loopback.py')+'" "'+$run+'"'
        $script:homeLoopback=[Diagnostics.Process]::Start($python)
        $portFile=Join-Path $run 'home-loopback.port'
        for($i=0;$i -lt 100 -and !(Test-Path -LiteralPath $portFile);$i++){
            if($script:homeLoopback.HasExited){throw 'Synthetic S3 listener exited.'}
            Start-Sleep -Milliseconds 100
        }
        $port=0
        if(!(Test-Path -LiteralPath $portFile) -or ![int]::TryParse((Get-Content -LiteralPath $portFile -Raw),[ref]$port) -or $port -lt 1024 -or $port -gt 65535){throw 'No valid loopback-only S3 fixture port.'}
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
function Home-NativeBounds {
    $null=Wait-NativeUI { Native-WidthMatches 232 } 'Home native 232-DIP width' 75
    $rect=[MdlQaBackdrop]::AppBounds($script:nativeQaWindow)
    $scale=[MdlQaBackdrop]::WindowDpi($script:nativeQaWindow)/96.0
    if($scale -le 0 -or $rect.Height/$scale -gt 498){throw 'Home native height exceeded the bounded 496-DIP envelope.'}
    $drop=(Get-QAHomeButton '拖入文件或点击选择').Current.BoundingRectangle
    $footer=(Get-QAHomeButton '查看全部历史记录').Current.BoundingRectangle
    if($drop.Bottom -gt $footer.Top){throw 'Upload target overlaps footer.'}
    return @{App=$rect;Drop=$drop;Footer=$footer;Scale=$scale}
}
function Home-OpenAndBack([string]$Name,[string]$Frame) {
    Click-ExactNativeControl (Get-QAHomeButton '查看全部历史记录') 'direct ellipsis to complete History'
    $null=Wait-NativeUI { (Native-WidthMatches 430) -and (Find-NativeHistoryNameBounds $Name) } 'direct full History (old records still present)' 90
    Native-Frame $Frame
    Click-ExactNativeControl (Get-QAHomeButton '返回') 'return from full History'
    $null=Wait-NativeUI { (Native-WidthMatches 232) -and (Home-Blank) } 'return to unchanged empty Home' 75
}
function Set-HomeDarkTheme {
    $labelTheme=Native-Label @(0x5916,0x89c2)
    $labelSystem=Native-Label @(0x8ddf,0x968f,0x7cfb,0x7edf)
    $labelLight=Native-Label @(0x6d45,0x8272)
    $labelDark=Native-Label @(0x6697,0x8272)
    $labelAbout=Native-Label @(0x5173,0x4e8e)
    Click-ExactNativeControl (Get-QAHomeButton '设置') 'open General to change the synthetic palette'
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
function Verify-HomeActivity {
    if($HomeActivityFirstRun){
        $add=Wait-NativeUI { Find-NativeUI '添加上传模板' ([Windows.Automation.ControlType]::Button) } 'first-run CTA' 125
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
    $null=Wait-NativeUI { Find-NativeUI '拖入文件或点击选择' ([Windows.Automation.ControlType]::Button) } 'configured real Home entry point' 125
    if($HomeActivity){
        $null=Wait-NativeUI { (Find-NativeHistoryNameBounds 'QA-home-56.txt') -and (Find-NativeHistoryNameBounds 'QA-home-55.txt') } 'multiple finished records directly visible' 90
        Native-Frame 'home-light-filled-native'
        if((Header-Lightness 'home-light-filled-native') -lt 140){throw 'Light Home palette was not captured.'}
        $before=Home-NativeBounds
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
        $after=Home-NativeBounds
        if($before.App -ne $after.App -or [Math]::Abs($before.Drop.Top-$after.Drop.Top) -gt 2 -or [Math]::Abs($before.Footer.Top-$after.Footer.Top) -gt 2){throw 'Scrolling a capped Home moved or resized the upload/footer shell.'}
        Native-Frame 'home-light-oldest-native'
        Set-HomeDarkTheme
        $null=Home-NativeBounds
        Native-Frame 'home-dark-filled-native'
        if((Header-Lightness 'home-dark-filled-native') -gt 125){throw 'Dark Home palette was not captured.'}
        $hashes=@(Get-HomeIdHashes)
        if($hashes.Count -ne 56){throw 'Unexpected initial protected history count.'}
        Click-ExactNativeControl (Get-QAHomeButton '清空首页记录') 'clear only Home visibility'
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
        Click-ExactNativeControl (Get-QAHomeButton '查看上传进度') 'verify the held upload plus a separately queued file'
        $null=Wait-NativeUI { Find-NativeUI '排队 1' $null } 'one queued behind the held real upload' 100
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
        Click-ExactNativeControl (Get-QAHomeButton '查看上传进度') 'inspect synthetic failed transfer'
        $null=Wait-NativeUI { $s=Get-HomeFixtureState; $failure=Find-NativeUI '移除失败记录：QA-arrival-failed.bin' ([Windows.Automation.ControlType]::Button); $s -and $s.rejected -gt 0 -and $failure } 'failed real transfer remains only in upload progress' 400
        Send-NativeKey '{ESC}'
        $null=Wait-NativeUI { Find-NativeUI '查看上传进度' ([Windows.Automation.ControlType]::Button) } 'return to Home from failed transfer'
        if((Find-NativeHistoryNameBounds 'QA-arrival-failed.bin') -or @(Get-HomeIdHashes).Count -ne 58){throw 'Failed transfer incorrectly entered the completed Home/history.'}
        Native-Frame 'home-after-failure-native'
        Write-Host 'PASS: actual packaged restart preserves cleared Home and full History; two pinned-mc loopback uploads arrive newest-first and serially; rejected third upload does not enter success history.'
    }
    Click-ExactNativeControl (Get-QAHomeButton '关闭') 'normal native exit with saved Exit preference'
    if(!$process.WaitForExit(12000) -or $process.ExitCode -ne 0){throw 'Home fixture did not exit normally.'}
    Write-Host 'LIMIT: synthetic Windows Runner compositor captures settled states. Intermediate jelly timing and mixed-monitor DPI require separate motion/real desktop evidence.'
}
