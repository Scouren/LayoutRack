"""SVRF LVS: FreePDK45's calibreLVS.rul read into the canonical vocabulary and written back
(offline), and run on Calibre (LAYOUTRACK_CALIBRE_HOST, LAYOUTRACK_CALIBRE_SETUP, klayout)."""
import os
import re
import shutil
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import layoutrack as lr
from layoutrack import runs
from test_runs import HD, INV, MAGIC_TECH, TECH

HERE = Path(__file__).resolve().parent
MEASURE = HERE.parent / "tools" / "measure"
FP45 = Path(os.path.expanduser("~/pdks/FreePDK45/FreePDK45/ncsu_basekit/techfile/calibre"))
DECK = FP45 / "calibreLVS.rul"
HOST, CALIBRE_SETUP = os.environ.get("LAYOUTRACK_CALIBRE_HOST"), os.environ.get("LAYOUTRACK_CALIBRE_SETUP")
CALIBRE = bool(HOST and CALIBRE_SETUP and shutil.which("klayout"))

SMALL = """\
LAYER a 1
LAYER b 2
LAYER c 3
CONNECT a b BY c
SCONNECT a b
TEXT LAYER a
ATTACH a b
LVS POWER NAME VDD V?
LVS GROUND NAME GND
LVS REDUCE PARALLEL MOS YES
LVS REDUCE SERIES MOS NO
LVS IGNORE PORTS NO
DEVICE R (rpoly) a a (P) b (N) [ 120 ]
TRACE PROPERTY R(rpoly) r r 5
"""


def without_lines(rules):
    rows = tuple({k: v for k, v in row.items() if k != "line"} for row in rules.compare)
    return rules._replace(
        checks=tuple(c._replace(source=()) for c in rules.checks), compare=rows,
        connects=tuple(c._replace(line=0) for c in rules.connects))


class Offline(unittest.TestCase):
    def test_small_deck_maps_to_the_vocabulary(self):
        rules, report = lr.read("svrf", SMALL, stage="lvs")
        self.assertTrue(report.ok, report.errors)
        self.assertEqual([(c.kind, c.a, c.b, c.via) for c in rules.connects], [
            ("hard", "a", "b", "c"), ("soft", "a", "b", None), ("label", "a", "a", None),
            ("label", "b", "a", None), ("supply", "VDD", "power", None), ("supply", "V*", "power", None),
            ("supply", "GND", "ground", None)])
        dev = rules.devices[0]
        self.assertEqual((dev.name, dev.cls, dev.seed, dev.params), ("rpoly", "res", "a", {"R": "squares * 120"}))
        self.assertEqual(dev.terminals, {"A": "a", "B": "b"})
        self.assertEqual([(s["kind"], s["class"], s["args"]) for s in rules.compare], [
            ("parallel", "mos", ["enable"]), ("series", "mos", ["disable"]), ("require_pins", "", []),
            ("tolerance", "rpoly", ["R", "0.05"])])

    def test_small_deck_round_trip(self):
        first, _ = lr.read("svrf", SMALL, stage="lvs")
        text, report = lr.write("svrf", first, stages=("lvs",))
        self.assertTrue(report.ok, report.errors)
        second, report = lr.read("svrf", text, stage="lvs")
        self.assertTrue(report.ok, report.errors)
        self.assertEqual(without_lines(first), without_lines(second))
        self.assertEqual(text, lr.write("svrf", second, stages=("lvs",))[0])

    def test_unwritable_settings_are_rows_naming_who_can(self):
        rules, _ = lr.read("svrf", SMALL, stage="lvs")
        rules = rules._replace(compare=rules.compare + ({
            "kind": "max_depth", "class": "", "args": ["4"], "pattern": False, "circuit": 0, "line": 0,
            "condition": []},))
        _, report = lr.write("svrf", rules, stages=("lvs",))
        rows = [e for e in report if e.code == "unsupported"]
        self.assertEqual(len(rows), 1)
        self.assertIn("Dialects that can:", rows[0].message)

    def test_job_plan_writes_the_wrapper(self):
        with tempfile.TemporaryDirectory() as d:
            (Path(d) / "deck").write_text("// deck\n")
            (Path(d) / "inv.gds").write_bytes(b"")
            (Path(d) / "inv.sp").write_text(".subckt inv a\n.ends\n")
            j = runs.job("calibre", "lvs", str(Path(d) / "deck"), layout=str(Path(d) / "inv.gds"), top="inv",
                         netlist=str(Path(d) / "inv.sp"), workdir=str(Path(d) / "w"))
            self.assertEqual(j.argv, ("calibre", "-lvs", "-hier", "rules.svrf"))
            rules = Path(j.inputs["rules"]).read_text()
            for want in ('LAYOUT PRIMARY "inv"', 'SOURCE PATH "source-inv.sp"', "SOURCE SYSTEM SPICE",
                         'LVS REPORT "lvs.rep"', 'INCLUDE "deck-deck"'):
                self.assertIn(want, rules)
            with self.assertRaises(ValueError):
                runs.job("calibre", "lvs", str(Path(d) / "deck"), layout=str(Path(d) / "inv.gds"), top="inv",
                         workdir=str(Path(d) / "w2"))

    @unittest.skipUnless(DECK.is_file(), "needs FreePDK45 (~/pdks)")
    def test_freepdk45_read_and_round_trip(self):
        rules, report = lr.read_file("svrf", DECK, stage="lvs")
        self.assertTrue(report.ok, report.errors)
        self.assertEqual([e for e in report if e.code == "deferred"], [])
        for e in report:
            self.assertTrue(e.line > 0 or e.rule, e)
        kinds = [c.kind for c in rules.connects]
        self.assertEqual((kinds.count("hard"), kinds.count("label"), kinds.count("supply")), (18, 10, 3))
        self.assertEqual(len(rules.devices), 8)
        self.assertEqual({d.cls for d in rules.devices}, {"mos4"})
        mp = next(d for d in rules.devices if d.name == "PMOS_VTL")
        self.assertEqual(mp.terminals, {"S": "psrcdrn", "G": "poly", "D": "psrcdrn", "B": "nsub"})
        self.assertEqual(mp.params, {"W": "gate_width", "L": "gate_length", "AS": "source_area",
                                     "AD": "drain_area", "PS": "source_perimeter", "PD": "drain_perimeter"})
        self.assertEqual(mp.options, {"element": "mp"})
        text, report = lr.write("svrf", rules, stages=("lvs",))
        self.assertTrue(report.ok, report.errors)
        again, report = lr.read("svrf", text, stage="lvs")
        self.assertTrue(report.ok, report.errors)
        self.assertEqual(without_lines(rules), without_lines(again))


def flat_deck(dest: Path) -> Path:
    """The original deck as one file Calibre can read: layer.inc inlined, its own LVS REPORT out
    (the run's wrapper names the report)."""
    text = DECK.read_text()
    text = re.sub(r"(?im)^include .*layer\.inc\s*$", lambda m: (FP45 / "layer.inc").read_text(), text)
    text = re.sub(r"(?im)^LVS REPORT [^\n]*\.rep\s*$", "", text)
    dest.write_text(text)
    return dest


def verdict(tmp: Path, name: str, deck: Path, gds: Path, sp: Path, top: str = "inv"):
    j = runs.job("calibre", "lvs", str(deck), layout=str(gds), top=top, netlist=str(sp),
                 workdir=str(tmp / name))
    runs.remote_run(j, HOST, setup=CALIBRE_SETUP)
    return runs.results(j)


@unittest.skipUnless(CALIBRE and DECK.is_file(), "needs LAYOUTRACK_CALIBRE_HOST, LAYOUTRACK_CALIBRE_SETUP, klayout")
class OnCalibre(unittest.TestCase):
    def test_inverter_original_rewritten_and_mutant(self):
        with tempfile.TemporaryDirectory() as d:
            tmp = Path(d)
            gds = {}
            for name, rd in (("good", []), ("mutant", ["-rd", "mutant=1"])):
                (tmp / name).mkdir()
                subprocess.run(["klayout", "-b", "-r", str(MEASURE / "fp45_inv.py"),
                                "-rd", f"out={tmp / name}", *rd], check=True, capture_output=True)
                gds[name] = tmp / name / "inv.gds"
            sp = MEASURE / "fp45_inv.sp"
            original = flat_deck(tmp / "original.rul")
            rules, _ = lr.read_file("svrf", DECK, stage="lvs")
            text, _ = lr.write("svrf", rules, stages=("lvs",))
            rewritten = tmp / "rewritten.rul"
            rewritten.write_text(text)
            for label, deck in (("original", original), ("rewritten", rewritten)):
                good = verdict(tmp, label + "-good", deck, gds["good"], sp)
                self.assertTrue(good.clean, (label, good.mismatches, good.log[-400:]))
                bad = verdict(tmp, label + "-mutant", deck, gds["mutant"], sp)
                self.assertIs(bad.clean, False, (label, bad.log[-400:]))
                self.assertTrue(bad.mismatches, label)


SETUP = Path(TECH, "netgen", "sky130A_setup.tcl")
GDS, SPICE = Path(HD, "gds", "sky130_fd_sc_hd.gds"), Path(HD, "spice", "sky130_fd_sc_hd.spice")


def calibre_source(text: str) -> str:
    """The library's SPICE as Calibre reads it: a PDK device is a call of a subcircuit the
    library does not define, so each becomes an M element; lengths are written in micrometres
    scaled by `.option scale=1e-6` (w=650000u), so they are divided by a million."""
    text = re.sub(r"(?m)^X(\S+)((?:\s+\S+){4})\s+(sky130_fd_pr__\w*fet\w*)\b", r"M\1\2 \3", text)
    return re.sub(r"(?<=\s)([wl])=([0-9.]+(?:e[+-]?[0-9]+)?)u\b", lambda m: f"{m[1]}={float(m[2]) / 1e6:g}u", text)


@unittest.skipUnless(CALIBRE and all(Path(p).is_file() for p in (MAGIC_TECH, SETUP, GDS, SPICE)),
                     "needs LAYOUTRACK_CALIBRE_HOST, LAYOUTRACK_CALIBRE_SETUP, klayout and sky130A")
class Sky130OnCalibre(unittest.TestCase):
    """Magic's connects and devices with Netgen's compare settings, as an SVRF LVS deck, on a cell."""

    def test_inv_1_and_a_missing_contact(self):
        rules, report = lr.read_file("magic", MAGIC_TECH, layer_names=lr.pdk("sky130A").layer_names(),
                                      stage="lvs")
        compare, _ = lr.read_file("netgen", SETUP)
        text, written = lr.write("svrf", rules._replace(compare=compare.compare), stages=("lvs",))
        unsupported = [e for e in written if e.code == "unsupported"]
        self.assertTrue(unsupported)
        self.assertTrue(all("Dialects that can:" in e.message for e in unsupported))
        with tempfile.TemporaryDirectory() as d:
            tmp = Path(d)
            deck, source, mutant = tmp / "sky130.rul", tmp / "source.sp", tmp / "mutant.gds"
            deck.write_text(text)
            source.write_text(calibre_source(SPICE.read_text()))
            script = tmp / "mutate.py"
            script.write_text("import pya\nly = pya.Layout(); ly.read(src); c = ly.cell(top)\n"
                              "poly = pya.Region(c.begin_shapes_rec(ly.layer(66, 20)))\n"
                              "cuts = c.shapes(ly.layer(66, 44))\n"
                              "cuts.erase(next(s for s in cuts.each() if not "
                              "poly.interacting(pya.Region(s.polygon)).is_empty()))\n"
                              "opt = pya.SaveLayoutOptions(); opt.select_cell(c.cell_index()); ly.write(out, opt)\n")
            subprocess.run(["klayout", "-b", "-r", str(script), "-rd", f"src={GDS}", "-rd", f"top={INV}",
                            "-rd", f"out={mutant}"], check=True, capture_output=True)
            good = verdict(tmp, "good", deck, GDS, source, INV)
            bad = verdict(tmp, "mutant", deck, mutant, source, INV)
        self.assertTrue(good.clean, (good.mismatches, good.log[-600:]))   # as native Netgen
        self.assertIs(bad.clean, False, bad.log[-600:])                     # as native Netgen
        self.assertTrue(bad.mismatches)


if __name__ == "__main__":
    unittest.main()
