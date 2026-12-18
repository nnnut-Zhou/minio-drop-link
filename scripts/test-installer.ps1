[CmdletBinding()]
param(
    [Parameter(Mandatory=$true)][string] $Installer,
    [Parameter(Mandatory=$true)][string] $PortableZip
)
$ErrorActionPreference = 'Stop'
if ($env:GITHUB_ACTIONS -ne 'true') { throw 'Run only in the disposable Windows CI account.' }
$root = Split-Path -Parent $PSScriptRoot
$appDir = Join-Path $env:LOCALAPPDATA 'Programs\MinioDropLink'
$app = Join-Path $appDir 'MinioDropLink.exe'
$state = Join-Path $env:LOCALAPPDATA 'MinioDropLink\templates.dat'
$run = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Run'
$marker = 'HKCU:\Software\MinioDropLink'
$smoke = Join-Path $root 'out\Smoke.exe'
$temp = Join-Path $env:RUNNER_TEMP ('mdl-setup-test-' + [Guid]::NewGuid().ToString('N'))
$installer = (Resolve-Path -LiteralPath $Installer).Path
$installArgs = '/VERYSILENT','/SUPPRESSMSGBOXES','/SP-','/NORESTART'
$uninstallArgs = '/VERYSILENT','/SUPPRESSMSGBOXES','/NORESTART'
function RunValue { return (Get-ItemProperty -LiteralPath $run -Name MinioDropLink -ErrorAction SilentlyContinue).MinioDropLink }
function Call($exe,$flags) {
    $result=Start-Process -FilePath $exe -ArgumentList $flags -PassThru -Wait
    if ($result.ExitCode -ne 0) { throw "$exe exited $($result.ExitCode)" }
}
Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
public static class MdlNative {
 [DllImport("user32.dll")] public static extern IntPtr GetWindowDpiAwarenessContext(IntPtr h);
 [DllImport("user32.dll")] public static extern bool AreDpiAwarenessContextsEqual(IntPtr a,IntPtr b);
 [DllImport("user32.dll")] public static extern uint GetDpiForWindow(IntPtr h);
}
'@
if ((Test-Path $appDir) -or (Test-Path $state) -or (RunValue) -or (Test-Path $marker)) { throw 'Installer test requires a clean Windows user.' }
$process = $null
try {
    Call $installer $installArgs
    if (!(Test-Path $app) -or (RunValue)) { throw 'Application missing or startup unexpectedly enabled by installer.' }
    if ((Get-ItemProperty -LiteralPath $marker).InstalledExe -ne $app) { throw 'Installer did not record the stable current-user path.' }
    Expand-Archive -LiteralPath $PortableZip -DestinationPath $temp
    foreach($file in Get-ChildItem -LiteralPath $temp -File) {
        if ((Get-FileHash $file.FullName).Hash -ne (Get-FileHash (Join-Path $appDir $file.Name)).Hash) {
            throw "Installed payload differs from portable: $($file.Name)"
        }
    }
    if (!(Test-Path (Join-Path ([Environment]::GetFolderPath('Programs')) 'MinioDropLink.lnk'))) { throw 'Current-user Start menu shortcut missing.' }
    Add-Type -AssemblyName System.Drawing
    $icon=[Drawing.Icon]::ExtractAssociatedIcon($app)
    if (!$icon) { throw 'No icon in the installed application PE.' }
    $pixels=$icon.ToBitmap()
    try{
        $brand=$pixels.GetPixel([int]($pixels.Width/4),[int]($pixels.Height/2))
        if([Math]::Abs($brand.R-9)+[Math]::Abs($brand.G-106)+[Math]::Abs($brand.B-75) -gt 18) { throw 'Extracted PE icon is not the branded artwork.' }
        "PASS: Windows extracted branded PE icon $($pixels.Width)x$($pixels.Height)."
    } finally {$pixels.Dispose();$icon.Dispose()}
    & $smoke --seed-installer-preferences
    if($LASTEXITCODE -ne 0 -or !(Test-Path $state)){throw 'Could not seed fake current-user preferences.'}
    $profileHash=(Get-FileHash $state).Hash

    $process=Start-Process -FilePath $app -PassThru
    for($i=0;$i -lt 40 -and $process.MainWindowHandle -eq 0 -and !$process.HasExited;$i++){
        Start-Sleep -Milliseconds 200;$process.Refresh()
    }
    if($process.HasExited -or $process.MainWindowHandle -eq 0){throw 'Real installed app did not show a normal main window.'}
    $handle=$process.MainWindowHandle
    if(![MdlNative]::AreDpiAwarenessContextsEqual([MdlNative]::GetWindowDpiAwarenessContext($handle),[IntPtr](-4))){
        throw 'Installed process is not PerMonitorV2.'
    }
    "PASS: real installed app PerMonitorV2 context, Windows DPI $([MdlNative]::GetDpiForWindow($handle))."
    Stop-Process -Id $process.Id -Force;$process.WaitForExit();$process=$null
    Call $installer $installArgs
    if ((Get-FileHash $state).Hash -ne $profileHash -or (RunValue)) { throw 'In-place reinstall lost preferences or enabled startup.' }

    & $smoke --installed-startup on $app
    if($LASTEXITCODE -ne 0 -or (RunValue) -ne ('"'+$app+'" --startup')){throw 'Startup registration is not explicit, stable, or correctly quoted.'}
    $process=Start-Process -FilePath $app -ArgumentList '--startup' -PassThru
    Start-Sleep -Seconds 2;$process.Refresh()
    if($process.HasExited -or $process.MainWindowHandle -ne 0){throw 'Simulated login did not keep the real installed app quiet.'}
    $dup=Start-Process -FilePath $app -ArgumentList '--startup' -PassThru
    if(!$dup.WaitForExit(3000) -or $dup.ExitCode -ne 0){throw 'Duplicate startup instance did not exit quietly.'}
    Stop-Process -Id $process.Id -Force;$process.WaitForExit();$process=$null
    & $smoke --installed-startup off $app
    if($LASTEXITCODE -ne 0 -or (RunValue)){throw 'Disabling startup left our Run entry.'}
    & $smoke --installed-startup on $app
    if($LASTEXITCODE -ne 0){throw 'Startup fixture could not be enabled for uninstall.'}
    Call (Join-Path $appDir 'unins000.exe') $uninstallArgs
    if ((Test-Path $app) -or (RunValue) -or (Get-ItemProperty -LiteralPath $marker -Name InstalledExe -ErrorAction SilentlyContinue) -or
        (Get-FileHash $state).Hash -ne $profileHash) { throw 'Uninstall left app/startup registration or removed preferences.' }
    'PASS: current-user install, byte-identical payload, same-version reinstall, explicit Run enable/disable, simulated quiet login/duplicate, and uninstall preserving DPAPI preferences.'
} finally {
    if($process -and !$process.HasExited){Stop-Process -Id $process.Id -Force}
    if(Test-Path $temp){Remove-Item -LiteralPath $temp -Recurse -Force}
}
