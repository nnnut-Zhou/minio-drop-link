[CmdletBinding()]
param(
    [Parameter(Mandatory=$true)][string] $PortableZip,
    [Parameter(Mandatory=$true)][string] $OutputDirectory
)
$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
$zip = (Resolve-Path -LiteralPath $PortableZip).Path
$original = (Get-FileHash -LiteralPath $zip -Algorithm SHA256).Hash.ToLowerInvariant()
$expected = (Get-Content -LiteralPath ($zip+'.sha256') -Raw).Trim()
if ($expected -ne "$original  $([IO.Path]::GetFileName($zip))") { throw 'Portable source checksum mismatch.' }
$out = (New-Item -Path $OutputDirectory -ItemType Directory -Force).FullName
$temp = Join-Path ([IO.Path]::GetTempPath()) ('mdl-inno-' + [Guid]::NewGuid().ToString('N'))
$null = New-Item -Path $temp -ItemType Directory
try {
    $payload = Join-Path $temp 'payload'
    Expand-Archive -LiteralPath $zip -DestinationPath $payload
    $pinnedClientHash = 'c8db13ebeda31497f354c0e950809db0ae9b2a2a69b8afee68c128c37300c157'
    if ((Get-FileHash (Join-Path $payload 'mc.exe') -Algorithm SHA256).Hash.ToLowerInvariant() -ne $pinnedClientHash) {
        throw 'The packaged official MinIO client SHA-256 did not match.'
    }
    $app = Join-Path $payload 'MinioDropLink.exe'
    $exeVersion = [Version]([Diagnostics.FileVersionInfo]::GetVersionInfo($app).FileVersion)
    $version = '{0}.{1}.{2}' -f $exeVersion.Major,$exeVersion.Minor,$exeVersion.Build
    $asset = Join-Path $out "MinioDropLink-v$version-windows-x64-setup.exe"
    if ((Test-Path $asset) -or (Test-Path ($asset+'.sha256'))) { throw 'Installer output already exists.' }
    $compilerSetup = Join-Path $temp 'innosetup.exe'
    Invoke-WebRequest -UseBasicParsing -Uri 'https://github.com/jrsoftware/issrc/releases/download/is-6_5_4/innosetup-6.5.4.exe' -OutFile $compilerSetup
    if ((Get-FileHash $compilerSetup -Algorithm SHA256).Hash.ToLowerInvariant() -ne 'fa73bf47a4da250d185d07561c2bfda387e5e20db77e4570004cf6a133cc10b1') {
        throw 'Pinned Inno Setup tool checksum mismatch.'
    }
    $compilerHome = Join-Path $temp 'compiler'
    $unpack = Start-Process -FilePath $compilerSetup -ArgumentList "/VERYSILENT /SUPPRESSMSGBOXES /SP- /NORESTART /DIR=`"$compilerHome`"" -PassThru -Wait
    if ($unpack.ExitCode -ne 0) { throw "Inno compiler installer failed: $($unpack.ExitCode)" }
    $iscc = Join-Path $compilerHome 'ISCC.exe'
    if (!(Test-Path $iscc)) { throw 'Inno compiler not found at the pinned installation path.' }
    $icon = Join-Path $temp 'MinioDropLink.ico'
    & (Join-Path $PSScriptRoot 'write-icon.ps1') -Output $icon
    & $iscc "/DPayload=$payload" "/DReleaseVersion=$version" "/DOutDir=$out" "/DAppIcon=$icon" (Join-Path $root 'installer\MinioDropLink.iss')
    if ($LASTEXITCODE -ne 0 -or !(Test-Path $asset)) { throw 'Windows installer build failed.' }
    $hash = (Get-FileHash $asset -Algorithm SHA256).Hash.ToLowerInvariant()
    "$hash  $([IO.Path]::GetFileName($asset))" | Set-Content -LiteralPath ($asset+'.sha256') -Encoding Ascii
    Write-Output "$hash  $asset"
} finally {
    if (Test-Path -LiteralPath $temp) {Remove-Item -LiteralPath $temp -Recurse -Force}
}
