"""Antenna checks: the same fixtures through a KLayout deck and (when a licensed host is set up) a
Calibre deck, both written from one canonical rule set; each case is flagged or not as measured.

Run: cd python && nix develop ..#check -c python3 -I -m unittest test_antenna -v
Needs the extension (zig build py) and KLayout; the Calibre part also needs
LAYOUTRACK_CALIBRE_HOST and LAYOUTRACK_CALIBRE_SETUP (docs/verification.md 19).
"""
import json
import os
import shutil
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import layoutrack as lr  # noqa: E402
from layoutrack import runs  # noqa: E402

FIXTURES = Path(__file__).resolve().parents[1] / "tools/measure/antenna_fixtures.py"
HAVE = shutil.which("klayout") is not None
CALIBRE = os.environ.get("LAYOUTRACK_CALIBRE_HOST") and os.environ.get("LAYOUTRACK_CALIBRE_SETUP")

GDS = {"g": (200, 0), "m": (201, 0), "v": (202, 0), "d": (203, 0), "m2": (204, 0), "v2": (205, 0)}
CONNECTS = (lr.Connect("g", "m", "v"), lr.Connect("m", "d", None), lr.Connect("m2", "m", "v2"))


def antenna(id, ratio, **options):
    return lr.Check(id, "antenna", "antenna", (), None, {}, "", ["antenna", "g", "m", {"value": ratio, **options}])


# Rule -> the cases it flags. The metal is a strip of 1 um width; a gate is 0.25 um2, so 25 um2
# of metal over one gate is ratio 100, and a diode of 1 um2 adds its credit to the allowed ratio.
CHECKS = {
    "plain": (antenna("plain", 100), {"above", "far_above", "two_gates_120", "diode_on_metal", "diode_apart"}),
    "d130": (antenna("d130", 100, diode="d", diode_credit=130),
             {"above", "far_above", "two_gates_120", "diode_on_metal", "diode_apart"}),
    "d150": (antenna("d150", 100, diode="d", diode_credit=150),
             {"above", "far_above", "two_gates_120", "diode_apart"}),
}


def rules():
    layers = tuple(lr.Layer(n, ["gds", *v]) for n, v in GDS.items())
    return lr.Rules(1.0, layers, tuple(c for c, _ in CHECKS.values()), CONNECTS, (), None, (), (), (), ())


def flagged(result, cases):
    out = {}
    for m in result.markers:
        x, y = (m.box[0] + m.box[2]) / 2, (m.box[1] + m.box[3]) / 2
        case = next((c for c, (x0, y0, x1, y1) in cases.items() if x0 <= x <= x1 and y0 <= y <= y1), "?")
        out.setdefault(m.rule, set()).add(case)
    return out


class Plan(unittest.TestCase):
    def test_both_decks_state_the_ratio_the_connections_and_the_diode_credit(self):
        text, report = lr.write("klayout", rules(), stages=("antenna",))
        self.assertTrue(report.ok, report.errors)
        self.assertIn("connect(", text)
        self.assertIn("antenna_check(", text)
        self.assertRegex(text, r"antenna_check\(\w+, \w+, 100, \[\w+, 150\]\)")
        svrf, report = lr.write("svrf", rules(), stages=("antenna",))
        self.assertTrue(report.ok, report.errors)
        self.assertIn("CONNECT g m BY v", svrf)
        self.assertIn("NET AREA RATIO m g d > 100\n[AREA(m) / AREA(g) - 150 * AREA(d)]", svrf)

    def test_a_derived_gate_has_no_svrf_form(self):
        r = rules()
        derived = lr.Layer("gate2", ["and", "g", "m"])
        r = r._replace(layers=r.layers + (derived,), checks=(lr.Check(
            "x", "antenna", "antenna", (), None, {}, "", ["antenna", "gate2", "m", {"value": 100}]),))
        _, report = lr.write("svrf", r, stages=("antenna",))
        self.assertEqual([e.code for e in report.errors], ["unsupported"])

    def test_svrf_net_area_ratio_reads_back(self):
        svrf, _ = lr.write("svrf", rules(), stages=("antenna",))
        back, report = lr.read("svrf", svrf)
        got = {c.id: (c.stage, c.expr) for c in back.checks}
        self.assertEqual(got["plain"][0], "antenna")
        self.assertEqual(got["plain"][1][1:3], ["g", "m"])
        self.assertEqual(got["d150"][1][3], {"value": 100, "diode": "d", "diode_credit": 150})
        self.assertEqual(len([c for c in back.connects if c.via]), 2)

    def test_klayout_antenna_check_reads_back(self):
        text, _ = lr.write("klayout", rules(), stages=("antenna",))
        with tempfile.TemporaryDirectory() as d:
            deck = Path(d, "antenna.drc")
            deck.write_text(text)
            back, report = lr.read_file("klayout", str(deck))
        got = {c.id: (c.stage, c.expr[0], c.expr[3].get("value")) for c in back.checks}
        self.assertEqual(got["plain"], ("antenna", "antenna", 100))
        self.assertEqual(len(back.connects), 5)  # a via is two connect() calls


@unittest.skipUnless(HAVE, "needs `nix develop .#check` (KLayout)")
class Fixtures(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.root = Path(tempfile.mkdtemp(prefix="lr-antenna-"))
        subprocess.run(["klayout", "-b", "-r", FIXTURES, "-rd", f"out={cls.root}"], check=True)
        cls.cases = json.loads((cls.root / "antenna_cases.json").read_text())

    def run_deck(self, tool, text, name):
        deck = self.root / name
        deck.write_text(text)
        j = runs.job(tool, "drc", str(deck), layout=str(self.root / "antenna.gds"), top="top",
                     workdir=str(self.root / (name + ".run")))
        if tool == "calibre":
            runs.remote_run(j, os.environ["LAYOUTRACK_CALIBRE_HOST"], setup=os.environ["LAYOUTRACK_CALIBRE_SETUP"],
                            timeout=900)
        else:
            runs.run(j, timeout=600)
        r = runs.results(j)
        self.assertIsNotNone(r.clean, r.log[-600:])
        return flagged(r, self.cases)

    def check(self, tool, ext):
        text, report = lr.write("klayout" if tool == "klayout" else "svrf", rules(), stages=("antenna",))
        self.assertTrue(report.ok, report.errors)
        got = self.run_deck(tool, text, "antenna." + ext)
        for rule, (_, want) in CHECKS.items():
            self.assertEqual(got.get(rule, set()), want, rule)

    def test_klayout(self):
        self.check("klayout", "drc")

    @unittest.skipUnless(CALIBRE, "needs LAYOUTRACK_CALIBRE_HOST and LAYOUTRACK_CALIBRE_SETUP")
    def test_calibre(self):
        self.check("calibre", "svrf")


if __name__ == "__main__":
    unittest.main()
