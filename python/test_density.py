"""Density checks through KLayout and, when a licensed host is set up, Calibre, from one rule set.

Run: cd python && nix develop ..#check -c python3 -I -m unittest test_density -v
The Calibre part needs LAYOUTRACK_CALIBRE_HOST and LAYOUTRACK_CALIBRE_SETUP (verification.md 19).
"""
import os
import re
import shutil
import subprocess
import sys
import tempfile
import unittest
import xml.etree.ElementTree as ET
from pathlib import Path

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import layoutrack as lr  # noqa: E402
from layoutrack import runs  # noqa: E402

FIXTURES = Path(__file__).resolve().parents[1] / "tools/measure/density_fixtures.py"
HAVE = shutil.which("klayout") is not None
CALIBRE = os.environ.get("LAYOUTRACK_CALIBRE_HOST") and os.environ.get("LAYOUTRACK_CALIBRE_SETUP")
ORIGIN = (-30_000, -20_000)  # nm, the lower left of the layout's extent


def density(id, cmp, value, window="50", step="50"):
    return lr.Check(id, "density", "density", (), None, {}, "",
                    ["density", "m", {"value": value, "cmp": cmp, "window": window, "step": step}])


# Rule -> windows (column, row) of the 50 um grid it flags. Window (0, 0) is exactly 20%.
CHECKS = {
    "lt": (density("lt", "lt", 2000), {(0, 1)}),
    "le": (density("le", "le", 2000), {(0, 0), (0, 1)}),
    "gt": (density("gt", "gt", 2000), {(i, j) for i in range(4) for j in range(4)} - {(0, 0), (0, 1)}),
    "ge": (density("ge", "ge", 2000), {(i, j) for i in range(4) for j in range(4)} - {(0, 1)}),
}
FINER = density("lt_s25", "lt", 3000, "50", "25")  # the same two tools must agree on a finer grid


def rules(extra=()):
    layers = (lr.Layer("m", ["gds", 201, 0]), lr.Layer("e", ["gds", 250, 0]))
    return lr.Rules(1.0, layers, tuple(c for c, _ in CHECKS.values()) + tuple(extra), (), (), None, (), (), (), ())


def inside(poly, x, y):
    """Even-odd test of a point against one polygon (a list of (x, y) in nm)."""
    n, hit = len(poly), False
    for i in range(n):
        (x0, y0), (x1, y1) = poly[i], poly[(i + 1) % n]
        if (y0 > y) != (y1 > y) and x < x0 + (y - y0) * (x1 - x0) / (y1 - y0):
            hit = not hit
    return hit


def klayout_polygons(path):
    out = {}
    for it in ET.parse(path).getroot().iter("item"):
        rule = it.find("category").text.strip("'")
        text = next(v.text for v in it.iter("value") if v.text.startswith("polygon"))
        pts = [tuple(round(float(c) * 1000) for c in p.split(",")) for p in re.search(r"\((.*)\)", text).group(1).split(";")]
        out.setdefault(rule, []).append(pts)
    return out


def calibre_polygons(path):
    lines, i, out = Path(path).read_text().splitlines(), 1, {}
    while i < len(lines):
        rule, counts = lines[i].strip(), lines[i + 1].split()
        i += 2 + int(counts[2])
        for _ in range(int(counts[0])):
            n = int(lines[i].split()[2])
            out.setdefault(rule, []).append([tuple(round(float(v)) for v in ln.split()) for ln in lines[i + 1:i + 1 + n]])
            i += 1 + n
    return out


def samples(polys):
    """Which 5 um sample points of the 200 um extent lie in the markers."""
    return {(a, b) for a in range(40) for b in range(40)
            if any(inside(p, ORIGIN[0] + 5000 * a + 2500, ORIGIN[1] + 5000 * b + 2500) for p in polys)}


def windows(points, step=50):
    """Windows of 50 um at `step` whose four corner samples are all marked (a flagged window)."""
    k = step // 5
    return {(i, j) for i in range(0, 40, k) for j in range(0, 40, k)
            if i + 10 <= 40 and j + 10 <= 40 and (i, j) in points and (i + 9, j + 9) in points}


class Plan(unittest.TestCase):
    def test_decks_state_window_step_and_bounds(self):
        text, report = lr.write("klayout", rules(), stages=("density",))
        self.assertTrue(report.ok, report.errors)
        self.assertIn("def lr_density(", text)
        self.assertIn("lr_density(l0, 50.0, 50.0, 0.0, 0.2000 - 1e-6)", text)
        svrf, report = lr.write("svrf", rules(), stages=("density",))
        self.assertTrue(report.ok, report.errors)
        self.assertIn("DENSITY m < 0.2000 WINDOW 50 STEP 50", svrf)
        self.assertIn("DENSITY m >= 0.2000 WINDOW 50 STEP 50", svrf)

    def test_svrf_reads_back_what_it_writes(self):
        svrf, _ = lr.write("svrf", rules((density("g", "gt", 1234, "60", "20"),)), stages=("density",))
        back, report = lr.read("svrf", svrf)
        got = {c.id: (c.stage, c.expr) for c in back.checks}
        self.assertEqual(got["lt"][0], "density")
        self.assertEqual(got["lt"][1][0], "density")
        self.assertEqual(got["g"][1][-1]["value"], 1234)
        self.assertEqual(got["g"][1][-1]["window"], "60")

    def test_step_must_divide_window_for_calibre(self):
        _, report = lr.write("svrf", rules((density("bad", "lt", 2000, "50", "30"),)), stages=("density",))
        self.assertTrue(any(e.rule == "bad" and e.code == "unsupported" for e in report.errors))


@unittest.skipUnless(HAVE, "needs `nix develop .#check` (KLayout)")
class Fixtures(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.root = Path(tempfile.mkdtemp(prefix="lr-density-"))
        subprocess.run(["klayout", "-b", "-r", FIXTURES, "-rd", f"out={cls.root}"], check=True)

    def run_tool(self, tool, ext):
        text, report = lr.write("klayout" if tool == "klayout" else "svrf", rules((FINER,)), stages=("density",))
        self.assertTrue(report.ok, report.errors)
        deck = self.root / ("density." + ext)
        deck.write_text(text)
        j = runs.job(tool, "drc", str(deck), layout=str(self.root / "density.gds"), top="top",
                     workdir=str(self.root / (ext + ".run")))
        if tool == "calibre":
            runs.remote_run(j, os.environ["LAYOUTRACK_CALIBRE_HOST"], setup=os.environ["LAYOUTRACK_CALIBRE_SETUP"],
                            timeout=900)
            return calibre_polygons(j.outputs["report"])
        runs.run(j, timeout=600)
        return klayout_polygons(j.outputs["report"])

    def flagged(self, polys):
        return {rule: windows(samples(ps)) for rule, ps in polys.items()}

    def check(self, tool, ext):
        got = self.flagged(self.run_tool(tool, ext))
        for rule, (_, want) in CHECKS.items():
            cells = {(i // 10, j // 10) for i, j in got.get(rule, set())}
            self.assertEqual(cells, want, rule)
        return self.run_tool_cache(got)

    def run_tool_cache(self, got):
        return got

    def test_klayout(self):
        self.check("klayout", "drc")

    @unittest.skipUnless(CALIBRE, "needs LAYOUTRACK_CALIBRE_HOST and LAYOUTRACK_CALIBRE_SETUP")
    def test_calibre_and_klayout_flag_the_same_windows(self):
        k = self.flagged(self.run_tool("klayout", "drc"))
        c = self.check("calibre", "svrf")
        self.assertEqual(k.get("lt_s25"), c.get("lt_s25"))
        self.assertTrue(k["lt_s25"])


if __name__ == "__main__":
    unittest.main()
