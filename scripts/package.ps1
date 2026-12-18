[CmdletBinding()]
param([string] $OutputDirectory)
$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
if (!$OutputDirectory) { $OutputDirectory = Join-Path $root 'dist' }
$null = New-Item -ItemType Directory -Force -Path $OutputDirectory
$OutputDirectory = (Get-Item -LiteralPath $OutputDirectory).FullName
$portableArchive = Join-Path $OutputDirectory 'MinioDropLink-v0.2.0-windows-x64.zip'
$sourceArchive = Join-Path $OutputDirectory 'mc-RELEASE.2025-08-13T08-35-41Z-corresponding-source.zip'
foreach ($file in @($portableArchive,$sourceArchive)) {
    if ((Test-Path -LiteralPath $file) -or (Test-Path -LiteralPath ($file + '.sha256'))) {
        throw "Refusing to overwrite $file or its checksum. Use a fresh output directory."
    }
}
$release = 'RELEASE.2025-08-13T08-35-41Z'
$commit = '7394ce0dd2a80935aded936b09fa12cbb3cb8096'
$mcHash = 'c8db13ebeda31497f354c0e950809db0ae9b2a2a69b8afee68c128c37300c157'
$binaryUrl = "https://github.com/minio/mc/releases/download/$release/mc.windows-amd64.$release.exe"
$sourceUrl = "https://codeload.github.com/minio/mc/zip/$commit"
$go = Get-Command go.exe -ErrorAction Stop
Add-Type -AssemblyName System.IO.Compression
Add-Type -AssemblyName System.IO.Compression.FileSystem

function New-StableZip([string] $InputPath, [string] $Destination, [string] $EntryRoot = '') {
    $rootPath = (Get-Item -LiteralPath $InputPath).FullName.TrimEnd('\') + '\'
    [string[]] $paths = @([IO.Directory]::EnumerateFiles($rootPath, '*', [IO.SearchOption]::AllDirectories))
    [Array]::Sort($paths,[StringComparer]::Ordinal)
    $time = [DateTimeOffset]::new(2025,8,13,0,0,0,[TimeSpan]::Zero)
    $stream = [IO.File]::Create($Destination)
    try {
        $zip = [IO.Compression.ZipArchive]::new($stream,[IO.Compression.ZipArchiveMode]::Create,$false)
        try {
            foreach ($path in $paths) {
                $name = $EntryRoot + $path.Substring($rootPath.Length).Replace('\','/')
                $entry = $zip.CreateEntry($name,[IO.Compression.CompressionLevel]::Optimal)
                $entry.LastWriteTime = $time
                $sourceStream = [IO.File]::OpenRead($path)
                try {
                    $output = $entry.Open()
                    try { $sourceStream.CopyTo($output) } finally { $output.Dispose() }
                } finally { $sourceStream.Dispose() }
            }
        } finally { $zip.Dispose() }
    } finally { $stream.Dispose() }
}

$stage = Join-Path ([IO.Path]::GetTempPath()) ('minio-drop-package-' + [Guid]::NewGuid().ToString('N'))
try {
    $null = New-Item -ItemType Directory -Path $stage
    $appStage = Join-Path $stage 'portable'
    $null = New-Item -ItemType Directory -Path $appStage
    $env:GIT_TERMINAL_PROMPT = '0'
    & (Join-Path $PSScriptRoot 'build.ps1') -Test
    $exe = Join-Path $appStage 'mc.exe'
    Invoke-WebRequest -UseBasicParsing -Uri $binaryUrl -OutFile $exe
    if ((Get-FileHash -Algorithm SHA256 -LiteralPath $exe).Hash.ToLowerInvariant() -ne $mcHash) {
        throw 'The MinIO client SHA-256 did not match; no bundle will be built.'
    }
    $downloadedSource = Join-Path $stage 'mc-upstream.zip'
    $sourceStage = Join-Path $stage 'upstream'
    Invoke-WebRequest -UseBasicParsing -Uri $sourceUrl -OutFile $downloadedSource
    Expand-Archive -LiteralPath $downloadedSource -DestinationPath $sourceStage
    $sourceRoot = Join-Path $sourceStage "mc-$commit"
    if (!(Test-Path -LiteralPath (Join-Path $sourceRoot 'LICENSE')) -or
        !(Test-Path -LiteralPath (Join-Path $sourceRoot 'go.sum'))) { throw 'Unexpected pinned mc source layout.' }

    # Provide the matching upstream source, its build scripts, and Go dependency sources with the binary.
    Push-Location -LiteralPath $sourceRoot
    try {
        $env:GOTOOLCHAIN = 'local'
        $env:GOPROXY = 'https://proxy.golang.org'
        $env:GOSUMDB = 'sum.golang.org'
        & $go.Source mod vendor
        if ($LASTEXITCODE -ne 0 -or !(Test-Path -LiteralPath 'vendor\modules.txt')) {
            throw 'Unable to stage corresponding dependency source.'
        }
    } finally {
        Pop-Location
    }

    Copy-Item (Join-Path $root 'out\MinioDropLink.exe') -Destination $appStage
    Copy-Item (Join-Path $root 'out\MinioDropLink.exe.config') -Destination $appStage
    Copy-Item (Join-Path $root 'LICENSE') -Destination (Join-Path $appStage 'MINIODROPLINK-LICENSE.txt')
    Copy-Item (Join-Path $root 'README.md') -Destination $appStage
    Copy-Item (Join-Path $root 'THIRD-PARTY-NOTICES.md') -Destination $appStage
    Copy-Item (Join-Path $sourceRoot 'LICENSE') -Destination (Join-Path $appStage 'MC-LICENSE.txt')
    $stagedApp = Join-Path $stage 'app.zip'
    $stagedSource = Join-Path $stage 'source.zip'
    New-StableZip $appStage $stagedApp
    New-StableZip $sourceRoot $stagedSource ("mc-$commit/")
    # Do not leave a binary bundle as the only output if source packaging failed.
    Copy-Item -LiteralPath $stagedSource -Destination $sourceArchive
    Copy-Item -LiteralPath $stagedApp -Destination $portableArchive
    foreach ($file in @($portableArchive,$sourceArchive)) {
        $hash = (Get-FileHash -LiteralPath $file -Algorithm SHA256).Hash.ToLowerInvariant()
        "$hash  $([IO.Path]::GetFileName($file))" | Set-Content -LiteralPath ($file + '.sha256') -Encoding Ascii
        Write-Output "$hash  $file"
    }
} finally {
    if (Test-Path -LiteralPath $stage) {Remove-Item -LiteralPath $stage -Recurse -Force}
}
