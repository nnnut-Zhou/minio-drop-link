#!/usr/bin/env python3
"""Generate desktop and browser icon assets from one vector source.

Requires Inkscape on PATH (or --inkscape) and Pillow. The WebView should use
the SVG directly; native Windows application and setup use icon.ico.
"""
import argparse
import io
import shutil
import struct
import subprocess
import tempfile
from pathlib import Path

from PIL import Image, ImageDraw, ImageFont

SIZES = (16, 20, 24, 32, 40, 48, 64, 128, 256)
SAMPLE_SIZES = (16, 20, 24, 32)
MARK = Path(__file__).resolve().parent.parent / "web" / "brand.svg"


def png_bytes(im):
    out = io.BytesIO()
    im.save(out, format="PNG", optimize=False, compress_level=9)
    return out.getvalue()


def windows_dib(im):
    """Straight BGRA XOR surface and 1-bit, DWORD-aligned AND mask."""
    width, height = im.size
    stride = ((width + 31) // 32) * 4
    rows = list(im.getdata())
    xor = bytearray()
    mask = bytearray()
    for y in range(height - 1, -1, -1):
        scan_mask = bytearray(stride)
        for x in range(width):
            r, g, b, a = rows[y * width + x]
            xor.extend((b, g, r, a) if a else (0, 0, 0, 0))
            if not a:
                scan_mask[x // 8] |= 0x80 >> (x % 8)
        mask.extend(scan_mask)
    # The reported DIB height includes both pixel and mask surfaces.
    header = struct.pack("<IiiHHIIiiII", 40, width, height * 2, 1, 32,
                         0, len(xor), 0, 0, 0, 0)
    return header + xor + mask


def windows_ico(frames):
    directory = bytearray(struct.pack("<HHH", 0, 1, len(frames)))
    offset = 6 + 16 * len(frames)
    payloads = []
    for size, im in frames.items():
        payload = windows_dib(im) if size <= 64 else png_bytes(im)
        units = 0 if size == 256 else size
        directory.extend(struct.pack("<BBBBHHII", units, units, 0, 0,
                                     1, 32, len(payload), offset))
        payloads.append(payload)
        offset += len(payload)
    return directory + b"".join(payloads)


def render(svg, inkscape):
    # Render a single 1024px canonical surface, then consistently antialias each
    # native size, rather than asking a shell installer to resize its only icon.
    with tempfile.TemporaryDirectory(prefix="mdl-brand-") as temp:
        raster = Path(temp) / "master.png"
        subprocess.run([inkscape, str(svg), "--export-area-page",
                        "--export-width=1024", "--export-height=1024",
                        f"--export-filename={raster}"], check=True)
        with Image.open(raster) as im:
            # Trim only the Windows icon canvas. Keep the vector and all of its
            # art intact for the app and About. At 16 px the square still has
            # its transparent corners and a visible gap at each cardinal edge.
            source = im.convert("RGBA").crop((40, 40, 984, 984))
    return {size: source.resize((size, size), Image.Resampling.LANCZOS)
            for size in SIZES}


def validate(out):
    with (out / "icon.ico").open("rb") as ico, Image.open(ico) as art:
        assert art.ico.sizes() == {(n, n) for n in SIZES}, art.ico.sizes()
        for size in SIZES:
            frame = art.ico.getimage((size, size)).convert("RGBA")
            alpha = frame.getchannel("A")
            assert alpha.getpixel((0, 0)) == 0 and alpha.getpixel((size - 1, 0)) == 0
            assert alpha.getpixel((0, size - 1)) == 0 and alpha.getpixel((size - 1, size - 1)) == 0
            assert alpha.getextrema() == (0, 255)
            assert 0.34 < sum(a > 200 for a in alpha.getdata()) / (size * size) < 0.72
        for size in SAMPLE_SIZES:
            with Image.open(out / f"mark-{size}.png") as standalone:
                frame = art.ico.getimage((size, size)).convert("RGBA")
                # In the DIB representation all fully transparent pixels are
                # normalized; compare visible pixels including fractional alpha.
                assert standalone.size == frame.size
                assert all(f == g for f, g in zip(frame.getdata(), standalone.getdata())
                           if g[3] > 0), size


def preview(frames):
    sheet = Image.new("RGB", (624, 256), "#F5F1FC")
    paint = ImageDraw.Draw(sheet)
    font = ImageFont.load_default()
    paint.text((26, 15), "MINIODROPLINK   /   MARK SCALE CHECK", fill="#2A1B47", font=font)
    for row, (fill, text, caption) in enumerate((
        ("#FFFCFF", "#36234E", "LIGHT"), ("#201733", "#E7D9FA", "DARK")
    )):
        y = 43 + row * 92
        paint.rounded_rectangle((24, y, 600, y + 79), 12, fill=fill)
        paint.text((45, y + 34), caption, fill=text, font=font)
        for i, size in enumerate(SAMPLE_SIZES):
            x = 153 + 112 * i
            native = frames[size]
            sheet.paste(native, (x - size // 2, y + 15 + (32 - size) // 2), native)
            paint.text((x - 16, y + 57), f"{size} px", fill=text, font=font)
    paint.text((26, 232), "Actual native sizes; transparent outer contour.", fill="#5C4A72", font=font)
    return sheet


def main():
    args = argparse.ArgumentParser(description=__doc__)
    args.add_argument("--svg", type=Path, default=MARK)
    args.add_argument("--out-dir", type=Path, required=True)
    args.add_argument("--inkscape", default=shutil.which("inkscape"))
    opts = args.parse_args()
    if not opts.inkscape:
        args.error("Install Inkscape or pass --inkscape.")
    opts.out_dir.mkdir(parents=True, exist_ok=True)
    frames = render(opts.svg, opts.inkscape)
    (opts.out_dir / "icon.ico").write_bytes(windows_ico(frames))
    for size in SAMPLE_SIZES:
        (opts.out_dir / f"mark-{size}.png").write_bytes(png_bytes(frames[size]))
    (opts.out_dir / "tray-icon.png").write_bytes(png_bytes(frames[32]))
    (opts.out_dir / "scale-preview.png").write_bytes(png_bytes(preview(frames)))
    validate(opts.out_dir)
    print("Validated Windows ICO:", " / ".join(str(n) for n in SIZES))


if __name__ == "__main__":
    main()
