"""Phase 2b: the Magic writer, proved by reading back and by running Magic.

Run: cd python && python3 -m unittest test_magic_write -v
The round trip needs sky130A under $PDK_ROOT (~/.volare) and the built core; the
Magic runs need `nix develop .#check` (magic, klayout). Each is skipped, saying
so, when what it needs is absent. docs/verification.md section 9 quotes the counts
these tests print.
"""
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
import unittest
from collections import Counter
from pathlib import Path

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import layoutrack as lr  # noqa: E402
from layoutrack import runs  # noqa: E402

ROOT = os.path.join(HERE, "..")
PDK = os.path.join(os.path.expanduser(os.environ.get("PDK_ROOT", "~/.volare")), "sky130A")
TECH = os.path.join(PDK, "libs.tech", "magic", "sky130A.tech")
HD_GDS = os.path.join(PDK, "libs.ref", "sky130_fd_sc_hd", "gds", "sky130_fd_sc_hd.gds")
FOREIGN = os.path.join(HERE, "fixtures", "foreign_sky130.rules.json")
FIXTURES = os.path.join(ROOT, "tools", "fixtures.py")
RECIPES = os.path.join(ROOT, "tools", "measure", "recipe_fixtures.py")
HAVE_PDK = os.path.isfile(TECH)
TOOLS = HAVE_PDK and shutil.which("magic") is not None and shutil.which("klayout") is not None
NEEDS = "needs sky130A and `nix develop .#check` (magic, klayout)"
NOT_EXACT = ("conservative", "permissive", "approximated")
GRID = 5  # nm: sky130's Magic grid (cifinput gridlimit 5); Magic snaps finer input

# Every 20th standard cell (the first 20 of them), in a row 20 um apart
# (docs/verification.md 2 used every 10th).
CELLS_PY = r"""
import pya
src = pya.Layout(); src.read(lib)
names = sorted(c.name for c in src.each_cell() if c.is_top())[::20][:20]
ly = pya.Layout(); ly.dbu = src.dbu
top = ly.create_cell("top")
x = 0
for n in names:
    c = ly.create_cell(n); c.copy_tree(src.cell(n))
    top.insert(pya.CellInstArray(c.cell_index(), pya.Trans(int(x - c.bbox().left), 0)))
    x += c.bbox().width() + int(20 / ly.dbu)
ly.write(out)
print(len(names))
"""

# Cases for the derived rule (met1 & met2 width) that tools/fixtures.py has no
# met2 for: overlap 130 wide (flagged), 140 (not), and met1 130 wide alone.
EXTRA_PY = r"""
import json, pya
ly = pya.Layout(); ly.dbu = 0.001
top = ly.create_cell("top")
m1, m2 = ly.layer(68, 20), ly.layer(69, 20)
cases = {"x.and.below": 870, "x.and.at": 860, "x.met1only": None}
regions = {}
for i, (name, x) in enumerate(cases.items()):
    ox = i * 10000
    if x is None:
        top.shapes(m1).insert(pya.Box(ox, 0, ox + 130, 1000))
    else:
        top.shapes(m1).insert(pya.Box(ox, 0, ox + 1000, 1000))
        top.shapes(m2).insert(pya.Box(ox + x, 0, ox + 2000, 1000))
    regions[name] = [ox - 1000, -1000, ox + 5000, 5000]
ly.write(out + "/extra.gds")
json.dump(regions, open(out + "/extra.json", "w"))
"""

# The geometry's truth per foreign rule (tools/fixtures.py comments,
# docs/verification.md 1), on the cases that lie on Magic's grid.
KNOWN = {
    # width < 140, Euclidean, 45-degree edges measured normally, acute tips and corner touch measured
    "m1.w": {"w.below", "w.diag45.pass", "w.diag45.fail", "w.rot45.fail", "w.acute",
             "s.touch_point", "s.shield", "x.met1only"},
    # space < 140, Euclidean, notches and corner touch measured; shielding changes pairs, not cases
    "m1.s": {"s.below", "s.diag.90", "s.touch_point", "s.notch.below", "s.shield", "s.runlen0",
             "s.runlen-50", "s.hier.below", "s.rot45.fail"},
    "m1.a": {"a.below", "s.shield"},  # area < 0.083 um2 (s.shield's middle bar is 0.01)
    "m1.ang": {"w.acute"},  # the only edge off 0/45/90 degrees
    "m12.w": {"x.and.below"},
}
KNOWN["m1.s.sh"] = KNOWN["m1.s"]


def klayout(script, **rd):
    argv = ["klayout", "-b", "-r", script] + [a for k, v in rd.items() for a in ("-rd", f"{k}={v}")]
    return subprocess.run(argv, capture_output=True, text=True, check=True).stdout


def script(d, name, text):
    p = os.path.join(d, name)
    with open(p, "w") as f:
        f.write(text)
    return p


def off_grid():
    """Cases of tools/fixtures.py with a coordinate off Magic's grid: Magic snaps them."""
    src = Path(FIXTURES).read_text()
    ns = {"pya": None}
    exec(src[:src.index("def build")].replace("import pya", ""), ns)
    out = set()
    for name, shapes in ns["CASES"].items():
        if isinstance(shapes, str):
            continue
        pts = [c for _, pts in shapes if pts != "ring" for p in pts for c in p]
        if any(c % GRID for c in pts):
            out.add(name)
    return out


def write_tech(rules, d, name="sky130A"):
    """The tech written on sky130A.tech into `d`, with its rc beside it; and the report."""
    text, report = lr.write("magic", rules, base=TECH)
    tech = os.path.join(d, name + ".tech")
    with open(tech, "w") as f:
        f.write(text)
    rc = next(e.message.rsplit(": ", 1)[1] for e in report if "drc euclidean" in e.message)
    with open(os.path.join(d, name + ".magicrc"), "w") as f:
        f.write(rc + "\n")
    return tech, report


def magic(tech, gds, workdir, style):
    j = runs.job("magic", "drc", tech, layout=gds, top="top", workdir=workdir,
                 extra={"style": style, "euclidean": True})
    runs.run(j, timeout=1200)
    r = runs.results(j)
    if r.clean is None:
        raise AssertionError(f"Magic failed on {tech}: {r.log[:2000]}")
    return r


def case_of(marker, cases):
    x, y = (marker.box[0] + marker.box[2]) / 2, (marker.box[1] + marker.box[3]) / 2
    return next((c for c, (x0, y0, x1, y1) in cases.items() if x0 <= x <= x1 and y0 <= y <= y1), "?")


@unittest.skipUnless(HAVE_PDK, "sky130A not installed under $PDK_ROOT")
class RoundTrip(unittest.TestCase):
    """GOAL 2: read(write(read(sky130A.tech))) is read(sky130A.tech), or a row says why."""

    def test_structural(self):
        rules, _ = lr.read_file("magic", TECH)
        d = tempfile.mkdtemp(prefix="lr-mw-")
        tech, report = write_tech(rules, d)
        self.assertEqual([e for e in report if e.severity != "info"], [])
        again, _ = lr.read_file("magic", tech)
        self.assertEqual(again.layers, rules.layers)
        unlined = lambda cs: tuple(c._replace(line=0) for c in cs)  # noqa: E731  (a written deck has its own lines)
        self.assertEqual((unlined(again.connects), again.devices, again.switches),
                         (unlined(rules.connects), rules.devices, rules.switches))
        self.assertEqual(len(again.checks), len(rules.checks))
        said = {e.rule for e in report}
        changed = 0
        for a, b in zip(rules.without_sources().checks, again.without_sources().checks):
            if a.id.startswith("magic."):  # an id that is a line number (exact_overlap)
                self.assertTrue(b.id.startswith("magic.") and a.id in said, a.id)
            else:
                self.assertEqual(a.id, b.id)
            self.assertEqual((a.stage, a.kind, a.layers, a.value, a.options, a.expr, a.condition),
                             (b.stage, b.kind, b.layers, b.value, b.options, b.expr, b.condition))
            if a.message != b.message:
                changed += 1
                self.assertIn(a.id, said)
        print(f"\nround trip: {len(rules.checks)} checks, {len(rules.layers)} layers equal; "
              f"{changed} messages changed, each with a row", file=sys.stderr)

    def test_bytes(self):
        rules, _ = lr.read_file("magic", TECH)
        text, _ = lr.write("magic", rules, base=TECH)
        self.assertEqual(text, lr.write("magic", rules, base=TECH)[0])
        d = tempfile.mkdtemp(prefix="lr-mw-")
        tech, _ = write_tech(rules, d)
        again, _ = lr.read_file("magic", tech)
        self.assertEqual(lr.write("magic", again, base=TECH)[0], text)  # a fixed point
        # Every section but drc is the base's own bytes.
        base = Path(TECH).read_text()
        at = base.index("\ndrc\n")
        self.assertEqual(text[:at], base[:at])
        self.assertEqual(text[text.index("\nend", at + 4):][:200], base[base.index("\nend", at + 4):][:200])

    def test_no_base(self):
        rules, _ = lr.read_file("magic", TECH)
        text, report = lr.write("magic", rules)
        self.assertEqual(text, "")
        self.assertTrue(any(e.code == "unsupported" and "--base" in e.message for e in report))


@unittest.skipUnless(TOOLS, NEEDS)
class Behaviour(unittest.TestCase):
    """GOAL 3: Magic flags the same markers with the written tech as with the original."""

    @classmethod
    def setUpClass(cls):
        cls.d = tempfile.mkdtemp(prefix="lr-mw-run-")
        rules, _ = lr.read_file("magic", TECH)
        cls.tech, _ = write_tech(rules, cls.d)
        klayout(FIXTURES, out=cls.d)
        klayout(RECIPES, out=cls.d)
        cls.cells = int(klayout(script(cls.d, "cells.py", CELLS_PY), lib=HD_GDS,
                                out=os.path.join(cls.d, "cells.gds")))
        cls.layouts = {"fixtures": "fixtures.gds", "recipes": "recipes.gds", "cells": "cells.gds"}

    def check(self, layout, style):
        gds = os.path.join(self.d, self.layouts[layout])
        w = os.path.join(self.d, f"{layout}-{style or 'default'}")
        a = magic(TECH, gds, w + "-orig", style)
        b = magic(self.tech, gds, w + "-written", style)
        diff = runs.compare(a, b)
        print(f"\n{layout} ({style or 'default style'}): {len(a.markers)} markers, "
              f"{len({m.rule for m in a.markers})} rules; agree={diff.agree}", file=sys.stderr)
        self.assertTrue(diff.agree, f"only original: {Counter(m.rule for m in diff.only_a)}\n"
                                    f"only written: {Counter(m.rule for m in diff.only_b)}")

    def test_fixtures_full(self):
        self.check("fixtures", "drc(full)")

    def test_fixtures_default(self):
        self.check("fixtures", "")

    def test_recipes_full(self):
        self.check("recipes", "drc(full)")

    def test_recipes_default(self):
        self.check("recipes", "")

    def test_cells_full(self):
        self.assertEqual(self.cells, 20)
        self.check("cells", "drc(full)")

    def test_cells_default(self):
        self.check("cells", "")


@unittest.skipUnless(TOOLS, NEEDS)
class Foreign(unittest.TestCase):
    """GOAL 4: GDS-level rules written for Magic flag each case's known answer, except
    where the writer said the rule is not exact (each such case is listed)."""

    def test_known_answers(self):
        d = tempfile.mkdtemp(prefix="lr-mw-foreign-")
        rules, rj = lr.read_file("rules", FOREIGN)
        self.assertTrue(rj.ok, rj)
        tech, report = write_tech(rules, d, "foreign")
        rows = {}
        for e in report:
            rows.setdefault(e.rule, []).append(e)
        unsupported = {e.rule for e in report if e.code == "unsupported"}
        self.assertEqual(unsupported, {"via.enc"})  # the via cut is no Magic type (cifinput grows it)
        klayout(FIXTURES, out=d)
        klayout(script(d, "extra.py", EXTRA_PY), out=d)
        layouts = {gds: json.loads(Path(d, name).read_text())
                   for gds, name in (("fixtures.gds", "cases.json"), ("extra.gds", "extra.json"))}
        cases = [c for per in layouts.values() for c in per]
        skipped = off_grid()
        flagged = {}
        for gds, per in layouts.items():  # case regions are per layout: they overlap across them
            r = magic(tech, os.path.join(d, gds), os.path.join(d, gds + ".run"), "")
            for m in r.markers:  # one Magic rule may name several ids: "(m1.s, m1.s.sh)"
                for rule in m.rule.split(", "):
                    flagged.setdefault(rule, set()).add(case_of(m, per))
        listed = []
        for rule, known in KNOWN.items():
            got = flagged.get(rule, set())
            for case in sorted(set(cases) - skipped):
                if (case in got) == (case in known):
                    continue
                why = [e for e in rows.get(rule, []) if e.code in NOT_EXACT]
                self.assertTrue(why, f"{rule} on {case}: Magic {'flags' if case in got else 'misses'} it, "
                                     "and no row says the rule is not exact")
                listed.append(f"{rule} {case}: Magic {'flags' if case in got else 'misses'} "
                              f"({', '.join(sorted({e.code for e in why}))})")
        self.assertNotIn("?", set().union(*flagged.values()))
        print(f"\nforeign: {len(KNOWN)} rules written, {len(cases) - len(skipped)} cases "
              f"(off grid, not compared: {', '.join(sorted(skipped))}); differences, each with its row:\n  "
              + "\n  ".join(listed), file=sys.stderr)


if __name__ == "__main__":
    unittest.main()
