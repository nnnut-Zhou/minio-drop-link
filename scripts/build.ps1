[CmdletBinding()]
param([switch] $Test)
$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
$pfx = [Environment]::GetEnvironmentVariable('ProgramFiles(x86)')
if (!$pfx) { throw 'A Windows x64 development machine is required.' }
$vswhere = Join-Path $pfx 'Microsoft Visual Studio\Installer\vswhere.exe'
if (!(Test-Path -LiteralPath $vswhere)) { throw 'Install Visual Studio Build Tools (Roslyn and the .NET Framework 4.8 targeting pack) to build; end users do not need this.' }
$install = & $vswhere -latest -products '*' -requires Microsoft.Component.MSBuild -property installationPath | Select-Object -First 1
$csc = Join-Path $install 'MSBuild\Current\Bin\Roslyn\csc.exe'
$reference = Join-Path $pfx 'Reference Assemblies\Microsoft\Framework\.NETFramework\v4.8'
if (!(Test-Path -LiteralPath $csc) -or !(Test-Path -LiteralPath (Join-Path $reference 'mscorlib.dll'))) {
    throw 'Visual Studio Roslyn and the .NET Framework 4.8 targeting pack are required.'
}
$common = @('/nologo','/noconfig','/nostdlib+','/langversion:5','/codepage:65001','/platform:x64','/deterministic+','/optimize+')
$common += 'mscorlib','System','System.Core','System.Drawing','System.Windows.Forms','System.Security','System.Web.Extensions' |
    ForEach-Object { '/reference:' + (Join-Path $reference ($_ + '.dll')) }
$out = Join-Path $root 'out'
New-Item -ItemType Directory -Force -Path $out | Out-Null
$engine = Join-Path $root 'src\Engine.cs'
$templates = Join-Path $root 'src\Templates.cs'
$miniLook = Join-Path $root 'src\MiniLook.cs'
$miniWindow = Join-Path $root 'src\MiniWindow.cs'
$app = Join-Path $out 'MinioDropLink.exe'
$brand = Join-Path $root 'src\BrandArt.cs'
$startup = Join-Path $root 'src\WindowsStartup.cs'
$icon = Join-Path $out 'MinioDropLink.ico'
& (Join-Path $PSScriptRoot 'write-icon.ps1') -Output $icon
$manifest = Join-Path $root 'src\App.manifest'
$windowsResources = @(("/win32manifest:" + $manifest),("/win32icon:" + $icon))
& $csc @common @windowsResources '/target:winexe' ("/out:" + $app) $engine $templates $miniLook $miniWindow $brand $startup (Join-Path $root 'src\MainWindow.cs')
if ($LASTEXITCODE -ne 0) { throw 'Build failed.' }
Copy-Item (Join-Path $root 'src\App.config') ($app + '.config') -Force
if ($Test) {
    $mock = Join-Path $out 'FakeMc.exe'
    $smoke = Join-Path $out 'Smoke.exe'
    & $csc @common '/target:exe' ("/out:" + $mock) (Join-Path $root 'tests\FakeMc.cs')
    if ($LASTEXITCODE -ne 0) { throw 'Fake mc build failed.' }
    & $csc @common @windowsResources '/target:exe' '/define:TEST' '/main:Smoke' ("/out:" + $smoke) $engine $templates $miniLook $miniWindow $brand $startup (Join-Path $root 'src\MainWindow.cs') (Join-Path $root 'tests\Smoke.cs')
    if ($LASTEXITCODE -ne 0) { throw 'Smoke test build failed.' }
    Copy-Item (Join-Path $root 'src\App.config') ($smoke + '.config') -Force
    & $smoke $mock
    if ($LASTEXITCODE -ne 0) { throw 'Smoke test failed.' }
}
