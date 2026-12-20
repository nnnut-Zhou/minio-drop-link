#!/usr/bin/env python3
"""Verify only the disposable HostBackdrop synthetic fixture; Pillow, no network."""
from __future__ import annotations
import argparse
import json
import math
import statistics
import tempfile
import unittest
from pathlib import Path
from PIL import Image

MODES = ("opaque", "raw", "blur")
MAX_CHANNEL_DELTA = 2  # compare every channel, do not average purple/gray leakage away


def require(ok, reason):
    if not ok:
        raise ValueError(reason)


def rgb(path, dimensions):
    with Image.open(path) as frame:
        require(frame.size == dimensions, f"{path.name}: unexpected crop dimensions")
        require(frame.mode in ("RGB", "RGBA"), f"{path.name}: unsupported pixel format")
        converted = frame.convert("RGB")
        return list(converted.get_flattened_data() if hasattr(converted, "get_flattened_data") else converted.getdata())


def delta(a, b):
    return max(abs(x-y) for x, y in zip(a, b))


def luma(pixel):
    r, g, b = pixel
    return (r + 2*g + b) / 4


def form(x, y, width, height, radius):
    u = max(0, 1-min(x+.5, width-x-.5)/radius)
    v = max(0, 1-min(y+.5, height-y-.5)/radius)
    return u**4 + v**4


def region(x, y, width, height, radius):
    # Every excluded pixel is counted once; corners include their margin.
    a = "left" if x < radius else "right" if x >= width-radius else ""
    b = "top" if y < radius else "bottom" if y >= height-radius else ""
    return f"{b}-{a}" if a and b else b or a or "interior-hole"


def dimensions(metadata):
    require(metadata.get("schema") == 1, "unknown capture schema")
    width, height, dpi, margin = (metadata.get(k) for k in ("width", "height", "dpi", "margin"))
    require(all(type(v) is int for v in (width, height, dpi, margin)), "non-integer capture dimensions")
    require(200 <= width <= 1000 and 90 <= height <= 500 and 96 <= dpi <= 480 and margin == 6,
            "capture outside disposable fixture dimension range")
    return width, height, dpi, margin


def mask_regions(mask, width, height, dpi, margin):
    stride = width+2*margin
    radius = min(24 * dpi/96, width/2, height/2)
    require(len(mask) == stride*(height+2*margin) and set(mask) == {0, 1}, "invalid binary native window mask")
    excluded = {}
    for index, inside in enumerate(mask):
        y, x = divmod(index, stride)
        x -= margin
        y -= margin
        in_bounds = 0 <= x < width and 0 <= y < height
        if not in_bounds:
            require(not inside, "region claims a pixel outside its own HWND rectangle")
        else:
            curve = form(x, y, width, height, radius)
            # Ignore the narrow curve boundary for shape-model testing only.
            # Actual exterior reference comparisons use EVERY excluded pixel.
            require(not (curve < .77 and not inside or curve > 1.23 and inside),
                    "native mask is not the expected continuous radius-24 shape")
        if not inside:
            zone = region(x, y, width, height, radius)
            require(zone != "interior-hole", "unexpected hole in the rectangular center of the native mask")
            excluded.setdefault(zone, []).append(index)
    required = {"top-left", "top-right", "bottom-left", "bottom-right", "left", "right", "top", "bottom"}
    require(set(excluded) == required, "one or more exterior contours have no pixel coverage")
    return excluded


def compare_clip(frames, bare, excluded):
    leaks = {}
    for mode, pairs in frames.items():
        for phase, scene in enumerate(pairs):
            for zone, indices in excluded.items():
                observed = [delta(scene[index], bare[phase][index]) for index in indices]
                offenders = sum(diff > MAX_CHANNEL_DELTA for diff in observed)
                if offenders:
                    leaks[f"{mode}:{phase}:{zone}"] = {"pixels": offenders, "maxChannelDelta": max(observed)}
    return leaks


def edge_metrics(frames, refs, width, height, margin):
    stride = width+2*margin
    edges = (width*3//8, width*5//8)

    def get(pixels, x, y):
        return luma(pixels[(y+margin)*stride+x+margin])

    sample_rows = sorted({round(height*f) for f in (.18, .27, .36, .46, .56, .67, .78, .84)})
    half_band = min(27, (edges[1]-edges[0])//3)
    require(half_band >= 15, "moving split too narrow to distinguish a blurred edge")
    for phase, edge in enumerate(edges):
        for y in sample_rows:
            require(get(refs[phase], edge-1, y) < 30 and get(refs[phase], edge, y) > 225,
                    "bare reference did not contain the expected sharp black/white split")

    per_mode = {}
    for mode, (first, second) in frames.items():
        observations = []
        for y in sample_rows:
            shifted = [get(first, x, y)-get(second, x, y) for x in range(width)]
            center = statistics.median(shifted[edges[0]+half_band:edges[1]-half_band+1])
            baseline = max(abs(statistics.median(shifted[edges[0]-half_band-8:edges[0]-half_band])),
                           abs(statistics.median(shifted[edges[1]+half_band+1:edges[1]+half_band+9])))
            widths = []
            for x in edges:
                points = [u for u in range(x-half_band, x+half_band+1) if .2*center < shifted[u] < .8*center]
                widths.append(len(points))
            follows = center >= 15 and baseline <= max(4, .22*center)
            observations.append({"y": y, "difference": round(center, 2), "widths": widths, "follows": follows})
        per_mode[mode] = observations
    opaque_static = all(abs(row["difference"]) <= 5 for row in per_mode["opaque"])
    raw_sharp = sum(row["follows"] and max(row["widths"]) <= 2 for row in per_mode["raw"])
    blur_soft = sum(row["follows"] and min(row["widths"]) >= 5 for row in per_mode["blur"])
    return opaque_static, raw_sharp, blur_soft, len(sample_rows), per_mode


def analyze(folder):
    metadata = json.loads((folder/"proof.json").read_text(encoding="utf-8-sig"))
    w, h, dpi, margin = dimensions(metadata)
    shape = (w+2*margin, h+2*margin)
    mask = (folder/"clip-mask.bin").read_bytes()
    excluded = mask_regions(mask, w, h, dpi, margin)
    ref = [rgb(folder/f"reference-{p}.png", shape) for p in range(2)]
    recheck = [rgb(folder/f"reference-check-{p}.png", shape) for p in range(2)]
    for phase in range(2):
        require(all(delta(a, b) <= MAX_CHANNEL_DELTA for a, b in zip(ref[phase], recheck[phase])),
                f"phase {phase}: uncovered before/after reference changed; result is inconclusive")
    frames = {mode: [rgb(folder/f"{mode}-{p}.png", shape) for p in range(2)] for mode in MODES}
    leaks = compare_clip(frames, ref, excluded)
    opaque_ok, raw_n, blur_n, n, measurements = edge_metrics(frames, ref, w, h, margin)
    conditions = {"allExteriorExactlyWithinTolerance": not leaks,
                  "opaqueControlDoesNotFollowBackground": opaque_ok,
                  "rawControlFollowsSharpEdge": raw_n >= n-1,
                  "gaussianFollowsBothSoftMovingEdges": blur_n >= n-1}
    return {"pass": all(conditions.values()), "conditions": conditions, "width": w, "height": h, "dpi": dpi,
            "comparedExteriorPixelsPerFrame": sum(map(len, excluded.values())),
            "comparedExteriorPixelsAllFrames": sum(map(len, excluded.values()))*len(MODES)*2,
            "coverageByContour": {k: len(v) for k, v in sorted(excluded.items())},
            "exteriorBleed": leaks, "softRows": blur_n, "sharpRows": raw_n, "rows": n, "measurements": measurements}


def generate_control(folder, fault=""):
    w, h, m = 224, 124, 6
    shape = w+2*m, h+2*m
    points = [(x, y) for y in range(-m, h+m) for x in range(-m, w+m)]
    mask = bytes(0 <= x < w and 0 <= y < h and form(x, y, w, h, 24) <= 1 for x, y in points)
    (folder/"proof.json").write_text(json.dumps(dict(schema=1, width=w, height=h, margin=m, dpi=96)))
    (folder/"clip-mask.bin").write_bytes(mask)

    def save(name, pixels):
        frame = Image.new("RGB", shape)
        frame.putdata(pixels)
        frame.save(folder/f"{name}.png")

    for p, edge in enumerate((w*3//8, w*5//8)):
        ref = [(12,)*3 if x < edge else (244,)*3 for x, _ in points]
        for name in ("reference", "reference-check"):
            copy = list(ref)
            if fault == "drift" and name.endswith("check"): copy[-1] = (91, 91, 91)
            save(f"{name}-{p}", copy)
        for mode in MODES:
            pixels = []
            for (x, y), inside, bare in zip(points, mask, ref):
                changed = inside or (mode == "blur" and (
                    fault == "rectangle" and 0 <= x < w and 0 <= y < h or
                    fault == "corner-only" and x == w-2 and y == h-2 or
                    fault == "edge-only" and x == w//2 and y == h+2))
                if not changed:
                    pixels.append(bare); continue
                phase = mode
                if mode == "blur" and fault == "opaque": phase = "opaque"
                if mode == "blur" and fault == "tint": phase = "raw"
                channel = 104 if phase == "opaque" else (90 if x < edge else 150) if phase == "raw" else (
                    round(90 + 60*(.5+.5*math.erf((x-edge+.5)/8))))
                pixels.append((channel,)*3)
            save(f"{mode}-{p}", pixels)


class Controls(unittest.TestCase):
    def fixture(self, fault):
        with tempfile.TemporaryDirectory(prefix="mdl-glass-proof-") as folder:
            folder = Path(folder)
            generate_control(folder, fault)
            return analyze(folder)

    def test_01_soft_edge_and_full_clip_pass(self):
        r = self.fixture("")
        self.assertTrue(r["pass"], r)
        print("positive: blur + clip; compared", r["comparedExteriorPixelsAllFrames"], "exterior pixels",
              "with", r["coverageByContour"], flush=True)

    def test_02_full_rectangle_bleed_fails(self):
        r = self.fixture("rectangle")
        self.assertFalse(r["pass"])
        self.assertEqual({k.split(":")[-1] for k in r["exteriorBleed"]},
                         {"top-left","top-right","bottom-left","bottom-right"})
        print("negative: rectangular bleed found in all four corners", flush=True)

    def test_03_single_bottom_corner_pixel_fails(self):
        r = self.fixture("corner-only")
        self.assertFalse(r["pass"])
        self.assertEqual(r["exteriorBleed"]["blur:0:bottom-right"]["pixels"], 1)
        print("negative: one bottom-right leakage pixel rejected", flush=True)

    def test_04_straight_exterior_edge_leak_fails(self):
        r = self.fixture("edge-only")
        self.assertFalse(r["pass"])
        self.assertIn("blur:0:bottom", r["exteriorBleed"])
        print("negative: isolated straight-edge leakage rejected", flush=True)

    def test_05_tint_is_not_blur(self):
        r = self.fixture("tint")
        self.assertFalse(r["pass"])
        self.assertFalse(r["conditions"]["gaussianFollowsBothSoftMovingEdges"])
        self.assertFalse(r["exteriorBleed"])
        print("negative: clipped hard tinted edge rejected as non-blur", flush=True)

    def test_06_opaque_is_not_blur(self):
        r = self.fixture("opaque")
        self.assertFalse(r["pass"])
        self.assertFalse(r["conditions"]["gaussianFollowsBothSoftMovingEdges"])
        print("negative: clipped opaque overlay rejected as non-blur", flush=True)

    def test_07_unstable_reference_is_inconclusive(self):
        with self.assertRaisesRegex(ValueError, "uncovered before/after reference changed"):
            self.fixture("drift")
        print("negative: changed no-window reference is inconclusive", flush=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("directory", type=Path, nargs="?")
    parser.add_argument("--self-test", action="store_true")
    arguments = parser.parse_args()
    if arguments.self_test:
        return 0 if unittest.TextTestRunner(verbosity=2).run(unittest.defaultTestLoader.loadTestsFromTestCase(Controls)).wasSuccessful() else 1
    if arguments.directory is None:
        parser.error("provide a fresh synthetic capture directory, or --self-test")
    try:
        report = analyze(arguments.directory)
    except (ValueError, OSError) as problem:
        print(f"INCONCLUSIVE: {problem}")
        return 2
    print(json.dumps(report, indent=2))
    return 0 if report["pass"] else 1


if __name__ == "__main__":
    raise SystemExit(main())
