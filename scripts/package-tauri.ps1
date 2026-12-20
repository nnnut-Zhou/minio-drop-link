[CmdletBinding()]
param(
    [string] $OutputDirectory,
    [string] $Application,
    [string] $GateProbeDirectory
)
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
if ($env:OS -ne 'Windows_NT' -or ![Environment]::Is64BitOperatingSystem) {
    throw 'Build the MinioDropLink package on 64-bit Windows.'
}
$root = Split-Path -Parent $PSScriptRoot
if (!$OutputDirectory) { $OutputDirectory = Join-Path $root 'dist-tauri' }
$out = (New-Item -ItemType Directory -Force -Path $OutputDirectory).FullName
$gateProbe = $null
if ($GateProbeDirectory) {
    if ($env:GITHUB_ACTIONS -ne 'true' -or !$env:RUNNER_TEMP) {
        throw 'The missing-WebView2 negative-test installer is permitted only on a disposable CI runner.'
    }
    $gateFull = [IO.Path]::GetFullPath($GateProbeDirectory)
    $relativeTo = $out.TrimEnd('\')
    if ($gateFull.TrimEnd('\').Equals($relativeTo,[StringComparison]::OrdinalIgnoreCase) -or
        $gateFull.StartsWith(($relativeTo + '\'),[StringComparison]::OrdinalIgnoreCase)) {
        throw 'Never put the negative-test installer in the release asset directory.'
    }
    $gateProbe = (New-Item -ItemType Directory -Force -Path $gateFull).FullName
}
$target = 'x86_64-pc-windows-msvc'
$release = 'RELEASE.2025-08-13T08-35-41Z'
$commit = '7394ce0dd2a80935aded936b09fa12cbb3cb8096'
$mcHash = 'c8db13ebeda31497f354c0e950809db0ae9b2a2a69b8afee68c128c37300c157'
$innoHash = 'fa73bf47a4da250d185d07561c2bfda387e5e20db77e4570004cf6a133cc10b1'
$tauri = Get-Content -LiteralPath (Join-Path $root 'src-tauri\tauri.conf.json') -Raw | ConvertFrom-Json
$version = [string] $tauri.version
if ($version -notmatch '^\d+\.\d+\.\d+$' -or [Version]$version -le [Version]'0.4.0') { throw 'tauri.conf.json must contain a numeric X.Y.Z version newer than 0.4.0.' }
$prefix = "MinioDropLink-v$version-windows-x64"
$portable = Join-Path $out "$prefix.zip"
$installer = Join-Path $out "$prefix-setup.exe"
$source = Join-Path $out "mc-$release-corresponding-source.zip"
foreach ($f in @($portable,$installer,$source)) {
    if ((Test-Path -LiteralPath $f) -or (Test-Path -LiteralPath ($f+'.sha256'))) {
        throw "Refusing to overwrite an existing asset: $f. Use a fresh directory."
    }
}
if ($gateProbe -and (Test-Path -LiteralPath (Join-Path $gateProbe 'MinioDropLink-WebView2Gate-QA-DO-NOT-DISTRIBUTE.exe'))) {
    throw 'The isolated QA installer already exists. Use a fresh directory.'
}

if (!$Application) {
    $npm = (Get-Command npm.cmd -ErrorAction Stop).Source
    $cargo = (Get-Command cargo.exe -ErrorAction Stop).Source
    $manifest = Join-Path $root 'src-tauri\Cargo.toml'
    $targetDir = Join-Path $root 'src-tauri\target'
    Push-Location -LiteralPath $root
    try {
        & $npm ci
        if ($LASTEXITCODE -ne 0) { throw 'npm ci failed; a locked frontend is required.' }
        & $npm run build
        if ($LASTEXITCODE -ne 0) { throw 'Frontend build failed.' }
        # Build the native Tauri host with embedded assets, not a second NSIS/MSI installer.
        & $cargo build --manifest-path $manifest --target-dir $targetDir --target $target --release --locked --features custom-protocol
        if ($LASTEXITCODE -ne 0) { throw 'Locked Tauri Windows build failed.' }
    } finally { Pop-Location }
    $Application = Join-Path $targetDir "$target\release\MinioDropLink.exe"
}
$app = (Resolve-Path -LiteralPath $Application).Path
$ve = [Diagnostics.FileVersionInfo]::GetVersionInfo($app)
$fileVersion = '{0}.{1}.{2}' -f $ve.FileMajorPart,$ve.FileMinorPart,$ve.FileBuildPart
if ($fileVersion -ne $version) { throw "PE version '$fileVersion' differs from Tauri version '$version'." }
$peStream = [IO.File]::OpenRead($app)
$peReader = [IO.BinaryReader]::new($peStream)
try {
    if ($peReader.ReadUInt16() -ne 0x5A4D) { throw 'Application does not have a Windows MZ header.' }
    $peStream.Position = 0x3c
    $peStream.Position = $peReader.ReadUInt32()
    if ($peReader.ReadUInt32() -ne 0x00004550 -or $peReader.ReadUInt16() -ne 0x8664) {
        throw 'Application is not a Windows AMD64 PE.'
    }
} finally { $peReader.Dispose() }
$go = (Get-Command go.exe -ErrorAction Stop).Source
Add-Type -AssemblyName System.IO.Compression
Add-Type -AssemblyName System.IO.Compression.FileSystem

function Assert-Hash([string]$File, [string]$Expected) {
    if ((Get-FileHash -LiteralPath $File -Algorithm SHA256).Hash.ToLowerInvariant() -ne $Expected) {
        throw "Pinned SHA-256 mismatch: $([IO.Path]::GetFileName($File))."
    }
}

function New-StableZip([string]$InputPath, [string]$Destination, [string]$EntryRoot = '') {
    $rootPath = (Get-Item -LiteralPath $InputPath).FullName.TrimEnd('\') + '\'
    [string[]]$paths = @([IO.Directory]::EnumerateFiles($rootPath,'*',[IO.SearchOption]::AllDirectories))
    [Array]::Sort($paths,[StringComparer]::Ordinal)
    $time = [DateTimeOffset]::new(2025,8,13,0,0,0,[TimeSpan]::Zero)
    $stream = [IO.File]::Open($Destination,[IO.FileMode]::CreateNew)
    try {
        $archive = [IO.Compression.ZipArchive]::new($stream,[IO.Compression.ZipArchiveMode]::Create,$true)
        try {
            foreach ($path in $paths) {
                $item = $archive.CreateEntry($EntryRoot + $path.Substring($rootPath.Length).Replace('\','/'),[IO.Compression.CompressionLevel]::Optimal)
                $item.LastWriteTime = $time
                $data = $item.Open()
                try {
                    $fileStream = [IO.File]::OpenRead($path)
                    try { $fileStream.CopyTo($data) } finally { $fileStream.Dispose() }
                } finally { $data.Dispose() }
            }
        } finally { $archive.Dispose() }
    } finally { $stream.Dispose() }
}

function Compile-Setup([string]$Folder, [switch]$Probe) {
    $definitions = @("/DPayload=$payload","/DReleaseVersion=$version","/DOutDir=$Folder","/DAppIcon=$icon")
    if ($Probe) { $definitions += '/DCiVerifyRuntimeGate=1' }
    & $iscc @definitions (Join-Path $root 'installer\MinioDropLinkTauri.iss')
    if ($LASTEXITCODE -ne 0) { throw 'Inno Setup build failed.' }
}

$stage = Join-Path ([IO.Path]::GetTempPath()) ('mdl-tauri-package-' + [Guid]::NewGuid().ToString('N'))
$priorPrompt = $env:GIT_TERMINAL_PROMPT
$priorToolchain = $env:GOTOOLCHAIN
$priorProxy = $env:GOPROXY
$priorSumDb = $env:GOSUMDB
try {
    $null = New-Item -ItemType Directory -Path $stage
    $payload = (New-Item -ItemType Directory -Path (Join-Path $stage 'portable')).FullName
    $env:GIT_TERMINAL_PROMPT = '0'
    $mc = Join-Path $payload 'mc.exe'
    Invoke-WebRequest -UseBasicParsing -Uri "https://github.com/minio/mc/releases/download/$release/mc.windows-amd64.$release.exe" -OutFile $mc
    Assert-Hash $mc $mcHash
    $upstream = Join-Path $stage 'mc-upstream.zip'
    Invoke-WebRequest -UseBasicParsing -Uri "https://codeload.github.com/minio/mc/zip/$commit" -OutFile $upstream
    Expand-Archive -LiteralPath $upstream -DestinationPath (Join-Path $stage 'upstream')
    $sourceRoot = Join-Path $stage "upstream\mc-$commit"
    foreach ($name in @('LICENSE','go.mod','go.sum')) {
        if (!(Test-Path -LiteralPath (Join-Path $sourceRoot $name) -PathType Leaf)) { throw "Unexpected mc source layout: $name." }
    }
    Push-Location -LiteralPath $sourceRoot
    try {
        $env:GOTOOLCHAIN = 'local'
        $env:GOPROXY = 'https://proxy.golang.org'
        $env:GOSUMDB = 'sum.golang.org'
        & $go mod vendor
        if ($LASTEXITCODE -ne 0 -or !(Test-Path -LiteralPath 'vendor\modules.txt')) { throw 'Unable to stage matching dependencies for mc source.' }
    } finally { Pop-Location }
    Copy-Item -LiteralPath $app -Destination (Join-Path $payload 'MinioDropLink.exe')
    Copy-Item -LiteralPath (Join-Path $root 'LICENSE') -Destination (Join-Path $payload 'MINIODROPLINK-LICENSE.txt')
    Copy-Item -LiteralPath (Join-Path $root 'THIRD-PARTY-NOTICES.md') -Destination $payload
    Copy-Item -LiteralPath (Join-Path $sourceRoot 'LICENSE') -Destination (Join-Path $payload 'MC-LICENSE.txt')
    # Bundle the licenses from the locally installed frontend runtime packages where npm ships them.
    $packageJson = Get-Content -LiteralPath (Join-Path $root 'package.json') -Raw | ConvertFrom-Json
    $front = @($packageJson.dependencies.PSObject.Properties.Name) + 'scheduler'
    $notices = foreach ($name in ($front | Sort-Object -Unique)) {
        $dir = Join-Path $root ("node_modules\" + $name.Replace('/','\'))
        foreach ($f in @(Get-ChildItem -LiteralPath $dir -File -ErrorAction SilentlyContinue | Where-Object Name -Match '^(LICENSE|LICENCE|NOTICE)(\.|$)')) {
            "===== $name / $($f.Name) ====="
            Get-Content -LiteralPath $f.FullName -Raw
        }
    }
    if ($notices) { $notices | Set-Content -LiteralPath (Join-Path $payload 'FRONTEND-LICENSES.txt') -Encoding UTF8 }
    @(
        'MinioDropLink: portable Windows x64'
        ''
        '1. Install/update the Microsoft Edge WebView2 Evergreen Runtime if missing.'
        '   Official offline package: Evergreen Standalone Installer (x64).'
        '   https://developer.microsoft.com/microsoft-edge/webview2/#download-section'
        '2. Extract the entire ZIP to a folder, including mc.exe next to MinioDropLink.exe.'
        '3. Open MinioDropLink.exe. Portable mode does not register sign-in startup.'
        ''
        'A portable ZIP does not include or silently install WebView2.'
        'Official updates: https://github.com/nnnut-Zhou/minio-drop-link/releases'
    ) | Set-Content -LiteralPath (Join-Path $payload 'PORTABLE.txt') -Encoding UTF8
    $portableStage = Join-Path $stage "$prefix.zip"
    $sourceStage = Join-Path $stage "mc-$release-corresponding-source.zip"
    New-StableZip $payload $portableStage
    New-StableZip $sourceRoot $sourceStage "mc-$commit/"
    $compilerSetup = Join-Path $stage 'inno.exe'
    Invoke-WebRequest -UseBasicParsing -Uri 'https://github.com/jrsoftware/issrc/releases/download/is-6_5_4/innosetup-6.5.4.exe' -OutFile $compilerSetup
    Assert-Hash $compilerSetup $innoHash
    $compilerHome = Join-Path $stage 'compiler'
    $argument = '/VERYSILENT /SUPPRESSMSGBOXES /SP- /NORESTART /DIR="' + $compilerHome + '"'
    $unpack = Start-Process -FilePath $compilerSetup -ArgumentList $argument -PassThru -Wait
    if ($unpack.ExitCode -ne 0) { throw "Pinned compiler install failed (exit $($unpack.ExitCode))." }
    $iscc = Join-Path $compilerHome 'ISCC.exe'
    $icon = Join-Path $stage 'MinioDropLink.ico'
    $nativeIcon = Join-Path $root 'src-tauri\icons\icon.ico'
    if (Test-Path -LiteralPath $nativeIcon -PathType Leaf) {
        Copy-Item -LiteralPath $nativeIcon -Destination $icon
    } else {
        & (Join-Path $PSScriptRoot 'write-icon.ps1') -Output $icon
    }
    Compile-Setup $stage
    if ($gateProbe) { Compile-Setup $gateProbe -Probe }
    $installerStage = Join-Path $stage "$prefix-setup.exe"
    foreach ($f in @($sourceStage,$portableStage,$installerStage)) {
        if (!(Test-Path -LiteralPath $f -PathType Leaf)) { throw "Expected packaging output is missing: $f." }
        $asset = [IO.Path]::GetFileName($f)
        $hash = (Get-FileHash -LiteralPath $f -Algorithm SHA256).Hash.ToLowerInvariant()
        "$hash  $asset" | Set-Content -LiteralPath ($f + '.sha256') -Encoding Ascii
    }
    foreach ($f in @($sourceStage,$portableStage,$installerStage)) {
        Copy-Item -LiteralPath $f -Destination $out
        Copy-Item -LiteralPath ($f + '.sha256') -Destination $out
        Get-Content -LiteralPath ($f + '.sha256')
    }
} finally {
    if (Test-Path -LiteralPath $stage) { Remove-Item -LiteralPath $stage -Recurse -Force }
    $env:GIT_TERMINAL_PROMPT = $priorPrompt
    $env:GOTOOLCHAIN = $priorToolchain
    $env:GOPROXY = $priorProxy
    $env:GOSUMDB = $priorSumDb
}
