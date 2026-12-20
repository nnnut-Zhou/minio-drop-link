#!/usr/bin/env python3
"""Verify the moving distal stroke in actual Windows dropdown PNG frames.

Usage: python tests/verify_tauri_drawer_motion.py ARTIFACT_FOLDER_OR_ZIP
       python tests/verify_tauri_drawer_motion.py OLD_ARTIFACT.zip --prefix motion-open --prefix motion-close
Lower-level pixel check for the downward, opaque theme dropdown in the native QA.
It deliberately does not turn a stationary clip, GIF, or DOM animation into a pass.
"""
import argparse
import csv
import io
from pathlib import Path
import struct
import sys
import zipfile
import zlib


SIGNATURE = b"\x89PNG\r\n\x1a\n"
# This native capture never points into a row: its opaque body can only be
# the popup surface or the selected row. The hover tone is not body evidence:
# in dark mode it can coincide with the popup's shadow on underlying UI.
PALETTES = {
    "light": ((138, 108, 176), ((253, 251, 249), (238, 230, 248))),
    "dark": ((167, 138, 203), ((48, 45, 55), (68, 53, 83))),
}
PREFIXES = ("motion-open", "motion-close", "motion-dark-open", "motion-dark-close")


def paeth(a, b, c):
    p = a + b - c
    da, db, dc = abs(p-a), abs(p-b), abs(p-c)
    return a if da <= db and da <= dc else b if db <= dc else c


def png(data):
    """Read only 8-bit, noninterlaced RGB/RGBA, the Windows capture format."""
    if not data.startswith(SIGNATURE):
        raise ValueError("not a native PNG")
    cursor, dims, compressed = 8, None, []
    while cursor + 12 <= len(data):
        count, kind = struct.unpack_from(">I4s", data, cursor)
        end = cursor + 8 + count
        if end + 4 > len(data):
            raise ValueError("truncated PNG chunk")
        payload = data[cursor+8:end]
        if zlib.crc32(data[cursor+4:end]) != struct.unpack_from(">I", data, end)[0]:
            raise ValueError("PNG CRC mismatch")
        if kind == b"IHDR":
            if cursor != 8 or count != 13:
                raise ValueError("invalid PNG header")
            w, h, depth, color, method, filt, interlace = struct.unpack(">IIBBBBB", payload)
            if not (1 <= w <= 2400 and 1 <= h <= 2400 and depth == 8 and color in (2, 6)
                    and method == filt == interlace == 0):
                raise ValueError("unsupported Windows PNG pixel format")
            dims = (w, h, 3 if color == 2 else 4)
        elif kind == b"IDAT":
            compressed.append(payload)
        elif kind == b"IEND":
            break
        cursor = end + 4
    else:
        raise ValueError("missing PNG end marker")
    if dims is None or not compressed:
        raise ValueError("missing PNG image")
    w, h, channels = dims
    stride = w * channels
    expected = h * (stride + 1)
    inflater = zlib.decompressobj()
    raw = inflater.decompress(b"".join(compressed), expected + 1)
    if len(raw) != expected or not inflater.eof or inflater.unused_data:
        raise ValueError("bad PNG raster length")
    previous, rows = bytearray(stride), []
    for start in range(0, len(raw), stride+1):
        filter_type = raw[start]
        row = bytearray(raw[start+1:start+1+stride])
        if filter_type == 1:
            for i in range(channels, stride):
                row[i] = (row[i] + row[i-channels]) & 255
        elif filter_type == 2:
            row = bytearray((a+b) & 255 for a, b in zip(row, previous))
        elif filter_type in (3, 4):
            for i in range(stride):
                left = row[i-channels] if i >= channels else 0
                above_left = previous[i-channels] if i >= channels else 0
                predict = (left + previous[i])//2 if filter_type == 3 else paeth(left, previous[i], above_left)
                row[i] = (row[i] + predict) & 255
        elif filter_type != 0:
            raise ValueError("unknown PNG row filter")
        rows.append(row)
        previous = row
    return w, h, channels, rows


class Capture:
    def __init__(self, folder):
        self.folder = Path(folder)
        self.archive = None if self.folder.is_dir() else zipfile.ZipFile(self.folder)

    def __enter__(self):
        return self

    def __exit__(self, *_):
        if self.archive is not None:
            self.archive.close()

    def read(self, name):
        if self.archive is not None:
            member = self.archive.getinfo(name)
            if not 0 < member.file_size <= 20_000_000:
                raise ValueError("artifact member is too large or empty")
            return self.archive.read(member)
        target = self.folder / name
        if not target.is_file() or not 0 < target.stat().st_size <= 20_000_000:
            raise ValueError(f"missing or oversized native capture: {name}")
        return target.read_bytes()

    def times(self, prefix):
        raw = self.read(prefix + ".csv")
        if len(raw) > 4096:
            raise ValueError("oversized native timing record")
        rows = list(csv.reader(io.StringIO(raw.decode("utf-8-sig"))))
        if not 8 <= len(rows) <= 120 or any(len(row) != 1 for row in rows):
            raise ValueError("unexpected timestamp CSV shape")
        out = [int(row[0]) for row in rows]
        if out[0] != -1 or any(a > b for a, b in zip(out, out[1:])) or out[-1] < 270:
            raise ValueError("no recorded pre-action frame or insufficient post-action sampling")
        return out

    def frame(self, prefix, i):
        return png(self.read(f"{prefix}-{i:02}.png"))


def pixel(image, x, y):
    p = image[2] * x
    return image[3][y][p:p+3]


def delta(a, b):
    return max(abs(a[0]-b[0]), abs(a[1]-b[1]), abs(a[2]-b[2]))


def longest(bits):
    best = length = start = loc = 0
    for i, bit in enumerate(bits):
        if bit:
            if not length:
                start = i
            length += 1
            if length > best:
                best, loc = length, start
        else:
            length = 0
    return loc, best


def stable_stroke(closed, stable, accent, fills):
    w, h = stable[:2]
    found = []
    # Find the distal edge by the settled panel, not by its position in the
    # window. General settings can place the entire menu in the upper half.
    # A local transition from opaque panel fill to outside excludes trigger
    # lines, selected-option strokes and other new ink inside the menu.
    for y in range(6, h-5):
        start, n = longest(delta(pixel(stable,x,y),accent) <= 9 and delta(pixel(closed,x,y),accent) > 14
                           for x in range(w))
        if n < max(48, int(w*.34)):
            continue
        inset = max(6,n//20)
        columns = range(start+inset,start+n-inset)
        above = [body_ratio(closed,stable,row,columns,fills) for row in range(y-5,y)]
        below = [body_ratio(closed,stable,row,columns,fills) for row in range(y+1,y+4)]
        if sum(value >= .58 for value in above) >= 3 and sum(value < .28 for value in below) >= 2:
            found.append((y, start, n))
    if not found:
        raise ValueError("settled native frame has no new stroke separating the expected panel from its exterior")
    max_run = max(n for _,_,n in found)
    return max((item for item in found if item[2] >= max_run*.82), key=lambda item: item[0])

def body_ratio(closed, image, y, columns, fills):
    hit = 0
    for x in columns:
        color = pixel(image,x,y)
        base = pixel(closed,x,y)
        # The real fill is opaque. Shadow may differ slightly from the closed
        # frame and must not drive the search below the actual moving border.
        # AA is instead allowed when evaluating the two neighboring ink rows.
        if delta(color,base) >= 3 and any(delta(color,fill) <= 3 for fill in fills):
            hit += 1
    return hit/len(columns)


def blend_weight(color, body, accent):
    """Estimate stroke contribution versus interior color at compositor AA edges."""
    v = tuple(a-b for a,b in zip(accent,body))
    den = sum(k*k for k in v)
    if den < 600:
        return 1.0 if delta(color,accent) <= 13 else 0.0
    portion = sum(d*(c-b) for d,c,b in zip(v,color,body))/den
    portion = min(1.0,max(0.0,portion))
    if max(abs(c-(b+portion*d)) for c,b,d in zip(color,body,v)) > 19:
        return 0.0
    return portion


def edge_run(closed, image, y, columns, accent, fills):
    """Accept physical one-row ink or ink split between adjacent subpixel rows."""
    def is_ink(x):
        outside = pixel(closed,x,y)
        a,b = pixel(image,x,y),pixel(image,x,y+1)
        if min(delta(a,outside),delta(b,outside))<4 and max(delta(a,outside),delta(b,outside))<18:
            return False
        body = pixel(image,x,y-2)
        if not any(delta(body,fill) <= 21 for fill in fills):
            return delta(a,accent)<=14 or delta(b,accent)<=14
        return blend_weight(a,body,accent)+blend_weight(b,body,accent) >= .72
    _, n = longest(is_ink(x) for x in columns)
    return n/len(columns)


def verify(capture, prefix):
    phase = "open" if prefix.endswith("-open") else "close"
    accent, fills = PALETTES["dark" if "-dark-" in prefix else "light"]
    times = capture.times(prefix)
    first, last = capture.frame(prefix,0), capture.frame(prefix,len(times)-1)
    if first[:3] != last[:3]:
        raise ValueError("window dimensions or pixel format changed during motion")
    closed, stable = (first,last) if phase=="open" else (last,first)
    distal, x, width = stable_stroke(closed,stable,accent,fills)
    inset = max(6,width//20)
    columns = range(x+inset, x+width-inset)
    # Start of the contiguous settled panel: tolerate text and the selected
    # row's one-pixel border, but do not join across the gap to the trigger.
    anchor, gap = distal, 0
    for y in range(distal-1,max(3,distal-260),-1):
        if body_ratio(closed,stable,y,columns,fills) >= .58:
            anchor, gap = y, 0
        else:
            gap += 1
            if gap >= 3:
                break
    if distal-anchor < 35:
        raise ValueError(f"could not isolate contiguous settled panel (rows {anchor}..{distal})")
    # The settled selected option can have a horizontal stroke of its own.
    # A coincident moving edge still needs to pass visually, but never counts
    # as independent evidence of three genuinely traversed heights.
    static_lines = [y for y in range(anchor+3,distal-4)
                    if longest(delta(pixel(stable,x,y),accent) <= 9 for x in columns)[1] >= len(columns)*.85]
    moving, missing = [], []
    for i, t in enumerate(times[1:-1],1):
        if t > 330:
            break
        im = capture.frame(prefix,i)
        if im[:3] != stable[:3]:
            raise ValueError(f"frame {i} changed native dimensions/pixel format")
        # Find the last materially visible body row independent of the outline.
        body = next((y for y in range(distal+1,anchor+9,-1)
                     if body_ratio(closed,im,y,columns,fills) >= .58),None)
        if body is None or body >= distal-3:
            continue  # before appearing / settled; neither can prove a moving stroke
        best, stroke_y = max((edge_run(closed,im,y,columns,accent,fills),y) for y in range(body,body+3))
        moving.append((i,t,body,best,stroke_y))
        if best < .85:
            missing.append((i,t,body,best,stroke_y))
    grouped = []
    for height in sorted(item[2]-anchor for item in moving if not any(abs(y-item[4])<=1 for y in static_lines)):
        if not grouped or height-grouped[-1] >= 4:
            grouped.append(height)
    trace = ", ".join(f"{i}@{t}ms:h{y-anchor}/stroke-y{stroke}/ink{cover:.0%}"
                      for i,t,y,cover,stroke in moving) or "none"
    print(f"{prefix}: settled stroke y={distal}, panel y~{anchor}..{distal}, motion [{trace}]")
    if missing:
        raise ValueError(f"{len(missing)} materially visible frame(s) lack continuous distal stroke")
    if len(grouped) < 3 or grouped[-1]-grouped[0] < 12:
        raise ValueError("insufficient distinct moving heights; stationary/undersampled frames do not prove the animation")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("artifact",help="root folder or ZIP with raw Windows captures")
    parser.add_argument("--prefix",action="append",choices=PREFIXES,
                        help="check selected sequence(s); default checks light and dark open and close")
    args = parser.parse_args()
    failed = False
    try:
        with Capture(args.artifact) as capture:
            for prefix in args.prefix or PREFIXES:
                try:
                    verify(capture,prefix)
                    print(f"PASS {prefix}")
                except (ValueError, OSError, KeyError, zlib.error) as error:
                    print(f"FAIL {prefix}: {error}",file=sys.stderr)
                    failed = True
    except (OSError, zipfile.BadZipFile) as error:
        print(f"Cannot open capture: {error}",file=sys.stderr)
        failed = True
    return int(failed)


if __name__ == "__main__":
    sys.exit(main())
