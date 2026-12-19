param([Parameter(Mandatory=$true)][string] $Output)
$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
Add-Type -AssemblyName System.Drawing
if (!('MinioDropLink.BrandArt' -as [type])) {
    Add-Type -Path (Join-Path $root 'src\BrandArt.cs') -ReferencedAssemblies System.Drawing
}
$images = @()
foreach ($n in 16,20,24,32,40,48,64,128,256) {
    $bitmap = [Drawing.Bitmap]::new($n,$n,[Drawing.Imaging.PixelFormat]::Format32bppArgb)
    $graphics = [Drawing.Graphics]::FromImage($bitmap)
    $memory = [IO.MemoryStream]::new()
    try {
        [MinioDropLink.BrandArt]::Draw($graphics,[Drawing.RectangleF]::new(0,0,$n,$n))
        $bitmap.Save($memory,[Drawing.Imaging.ImageFormat]::Png)
        $images += [PSCustomObject]@{ Edge = $n; Bytes = $memory.ToArray() }
    } finally {$graphics.Dispose();$bitmap.Dispose();$memory.Dispose()}
}
$writer = [IO.BinaryWriter]::new([IO.File]::Create($Output))
try {
    $writer.Write([UInt16]0);$writer.Write([UInt16]1);$writer.Write([UInt16]$images.Count)
    $offset = 6 + 16 * $images.Count
    foreach($image in $images) {
        [byte]$size = if($image.Edge -eq 256) {0} else {$image.Edge}
        $writer.Write($size);$writer.Write($size);$writer.Write([byte]0);$writer.Write([byte]0)
        $writer.Write([UInt16]1);$writer.Write([UInt16]32)
        $writer.Write([UInt32]$image.Bytes.Length);$writer.Write([UInt32]$offset)
        $offset += $image.Bytes.Length
    }
    foreach($image in $images) {$writer.Write([byte[]]$image.Bytes)}
} finally {$writer.Dispose()}
