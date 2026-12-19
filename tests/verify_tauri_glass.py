"""Classify the synthetic compositor probe, not the operating system API result."""
import csv
import statistics
import sys
import unittest
from collections import defaultdict
from pathlib import Path


def analyze(rows, edges):
    def luminance(rgb):
        r, g, b = rgb
        return (r + 2 * g + b) / 4

    a, b = edges
    references = (rows[0, -6], rows[1, -6])
    for edge, ref in zip(edges, references):
        if (not all(x in ref for x in (edge - 2, edge - 1, edge, edge + 1))
                or luminance(ref[edge - 1]) >= 30
                or luminance(ref[edge]) <= 225):
            return ("inconclusive: no sharp bare split", [])
    common = set.intersection(*(set(ref) for ref in references))
    width = max(common) - 5
    edge_samples = [(x, y) for y in (0, 1)
                    for x in (0, 1, width-2, width-1)]
    safe = all(rows[phase, y].get(x) == references[phase].get(x)
               for phase in range(2) for x, y in edge_samples)
    qualifying = []
    for y in (7, 12, 18, 24, 30, 36, 48, 60):
        f0, f1 = rows[0, y], rows[1, y]

        def diff(x):
            return luminance(f0[x]) - luminance(f1[x])

        if not all(x in f0 and x in f1 for x in range(a-30, b+30)):
            continue
        plateau = statistics.median(diff(x) for x in range(a+25, b-24))
        if plateau < 4:
            continue
        outside = max(abs(statistics.median(diff(x) for x in range(a-30,a-21))),
                      abs(statistics.median(diff(x) for x in range(b+21,b+30))))
        if outside > max(2, plateau * .24):
            continue
        widths = [sum(plateau*.2 < diff(x) < plateau*.8
                      for x in range(edge-14,edge+15)) for edge in edges]
        if min(widths) >= 4:
            qualifying.append((y, round(plateau,2), widths))
    if not safe:
        return ("excluded corners changed: not a valid combination", qualifying)
    if len(qualifying) < 2:
        return ("no sufficient moving blurred edge detected", qualifying)
    return ("moving soft edge and exterior corners verified on synthetic compositor", qualifying)


def read(path):
    rows = defaultdict(dict)
    edges = [-1, -1]
    with path.open(newline="", encoding="utf-8-sig") as file:
        for r in csv.DictReader(file):
            phase, x, y = (int(r[k]) for k in ("phase", "x_app", "y_app"))
            edges[phase] = int(r["split_screen_x"]) - int(r["x_screen"]) + x
            rows[phase, y][x] = tuple(int(r[k]) for k in ("r", "g", "b"))
    return analyze(rows, edges)


class DetectorTest(unittest.TestCase):
    def fixture(self, mode):
        rows = defaultdict(dict)
        edges = [120, 250]
        for i, edge in enumerate(edges):
            for y in (-6,0,1,7,12,18,24,30,36,48,60):
                for x in range(-6,406):
                    sharp = 237 if x >= edge else 16
                    if y <= 1:
                        color = 88 if mode == "bad-corners" and y >= 0 else sharp
                    elif mode == "opaque":
                        color = 101
                    elif mode == "alpha":
                        color = 101 + (16 if x >= edge else 0)
                    else:
                        color = 101+round(16*min(1,max(0,(x-edge+9)/18)))
                    rows[i,y][x] = (color,)*3
        return analyze(rows, edges)

    def test_controls(self):
        for mode in ("opaque","alpha"):
            self.assertIn("no sufficient", self.fixture(mode)[0])
        self.assertIn("verified", self.fixture("blur")[0])
        self.assertIn("corners changed", self.fixture("bad-corners")[0])


if __name__ == "__main__":
    if sys.argv[1:] == ["--self-test"]:
        unittest.main(argv=[sys.argv[0]])
    else:
        for p in (Path(arg) for arg in sys.argv[1:]):
            if p.is_file():
                label, measurements = read(p)
                print(p.parent.name, label, measurements)
            else:
                print(p.parent.name, "inconclusive: no verified native reference frames")
