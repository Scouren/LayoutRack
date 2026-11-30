"""ERC through KLayout: each fixture fault is flagged by exactly its checks, each clean twin by none;
then real sky130 standard cells.

Run: cd python && nix develop ..#check -c python3 -I -m unittest test_erc -v
Needs the extension (zig build py), KLayout and sky130A under $PDK_ROOT; skipped, saying so, otherwise.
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
from test_runs import HD, HAVE_PDK  # noqa: E402

REPO = Path(__file__).resolve().parents[1]
FIXTURES = REPO / "tools/measure/erc_fixtures.py"
HAVE = HAVE_PDK and shutil.which("klayout") is not None
NEEDS = "needs sky130A and `nix develop .#check` (KLayout)"

NFET, PFET = "sky130_fd_pr__nfet_01v8", "sky130_fd_pr__pfet_01v8"
GDS = {"diff": (65, 20), "tap": (65, 44), "poly": (66, 20), "nwell": (64, 20), "nsdm": (93, 44),
       "psdm": (94, 20), "licon1": (66, 44), "li1": (67, 20), "mcon": (67, 44), "met1": (68, 20)}
LABELS = {"li1_label": (67, 5), "met1_label": (68, 5)}


def layers():
    out = [lr.Layer(n, ["gds", *v]) for n, v in GDS.items()]
    out += [lr.Layer(n, ["gds", *v], "label") for n, v in LABELS.items()]
    out += [lr.Layer("ntap", ["and", "tap", "nsdm"]), lr.Layer("ptap", ["and", "tap", "psdm"]),
            lr.Layer("gate", ["and", "diff", "poly"]),
            lr.Layer("nsd", ["and", ["not", "diff", "poly"], "nsdm"]),
            lr.Layer("psd", ["and", ["not", "diff", "poly"], "psdm"]),
            lr.Layer("ngate", ["and", "gate", "nsdm"]), lr.Layer("pgate", ["and", "gate", "psdm"]),
            lr.Layer("psub", ["not", ["extent"], "nwell"])]
    return tuple(out)


def check(id, op, *args):
    return lr.Check(id, "erc", op, (), None, {}, "", [op, *args])


# Every ERC check of the phase, as one rule set (the options are the defaults of PLAN 4.4).
CHECKS = (
    check("label_short", "label_short"), check("label_open", "label_open"),
    check("label_off_shape", "label_off_shape"), check("floating", "floating", "li1"),
    check("floating_gate", "floating_gate"), check("floating_well", "floating_well", "nwell", "ntap"),
    check("well_tie", "well_tie", "nwell", "ntap", {"net_kind": "power"}),
    check("bulk.p", "bulk", {"net_kind": "power", "device": PFET}),
    check("bulk.n", "bulk", {"net_kind": "ground", "device": NFET}),
    check("soft_connect", "soft_connect", "nwell", "ntap"), check("path_to", "path_to"),
    check("supply_short", "supply_short"), check("overvoltage", "overvoltage"),
    check("tap_distance", "tap_distance", "diff", "tap", {"value": "5"}),
    check("esd_path", "esd_path", "met1", {"net_kind": "ground", "device": NFET}),
    check("domain_crossing", "domain_crossing"),
)


def rules(soft=False, latch=True):
    pdk = lr.pdk("sky130A")
    nets = [*pdk.nets(), {"pattern": "VDD33", "kind": "power", "voltage": "3.3"},
            {"pattern": "VDD18", "kind": "power", "voltage": "1.8"}]
    well = lr.Connect("ntap", "nwell", None, "soft" if soft else "hard")
    connects = (lr.Connect("poly", "licon1", None), lr.Connect("nsd", "licon1", None),
                lr.Connect("psd", "licon1", None), lr.Connect("ntap", "licon1", None),
                lr.Connect("ptap", "licon1", None), lr.Connect("licon1", "li1", None),
                lr.Connect("li1", "mcon", None), lr.Connect("mcon", "met1", None), well,
                lr.Connect("ptap", "psub", None), lr.Connect("li1", "li1_label", None, "label"),
                lr.Connect("met1", "met1_label", None, "label"))
    mos = dict(params={"W": "gate_width", "L": "gate_length"}, cls="mos4")
    devices = (lr.DeviceRule(NFET, "ngate", {"S": "nsd", "G": "poly", "D": "nsd", "B": "psub"}, **mos),
               lr.DeviceRule(PFET, "pgate", {"S": "psd", "G": "poly", "D": "psd", "B": "nwell"}, **mos))
    checks = CHECKS if latch else tuple(c for c in CHECKS if c.id not in ("tap_distance", "esd_path", "domain_crossing"))
    return lr.Rules(1.0, layers(), checks, connects, devices, None, (), (), tuple(nets),
                    tuple(pdk.device_ratings()))


def run_erc(root, deck, layout, top, name):
    j = runs.job("klayout", "erc", deck, layout=layout, top=top, workdir=str(root / name))
    p = runs.run(j, timeout=600)
    return j, runs.results(j), p


def flagged(result):
    """The checks with a marker, `.unknown` and `.n` suffixes folded in."""
    return sorted({m.rule.split(".")[0] for m in result.markers})


class Plan(unittest.TestCase):
    """What needs no tool: the job, the anchors, the comparison."""

    def test_erc_job_has_no_reference_and_two_reports(self):
        with tempfile.TemporaryDirectory() as d:
            j = runs.job("klayout", "erc", "deck.lvs", layout="a.gds", top="t", workdir=d)
        self.assertEqual(j.stage, "erc")
        self.assertNotIn("schematic", " ".join(j.argv))
        self.assertTrue(j.outputs["report"].endswith("report.lyrdb"))
        self.assertIn("erc_report=" + j.outputs["report"], j.argv)
        self.assertIn("report=" + j.outputs["report"].replace(".lyrdb", ".lvsdb"), j.argv)

    def test_anchors_parse(self):
        self.assertEqual(runs._anchor("text: 'anchor:labels=B|A'"), ("labels", ("A", "B")))
        self.assertEqual(runs._anchor("anchor:point=-5,20"), ("point", (-5, 20)))
        self.assertEqual(runs._anchor("anchor:region=0,1,2,3"), ("region", (0, 1, 2, 3)))

    def test_compare_matches_rule_and_anchor_not_names(self):
        def res(*ms):
            return runs.Results("klayout", "erc", not ms, tuple(ms), (), None, "")
        mk = lambda rule, anchor, box=(0, 0, 10, 10): runs.Marker(rule, "", box, "", anchor)  # noqa: E731
        a = res(mk("label_short", ("labels", ("A", "B"))), mk("floating", ("point", (5, 5))))
        b = res(mk("floating", ("point", (6, 4)), (0, 0, 10, 10)), mk("label_short", ("labels", ("A", "B"))))
        self.assertTrue(runs.compare(a, b).agree)
        c = res(mk("label_short", ("labels", ("A", "C"))), mk("floating", ("point", (500, 5)), (490, 0, 510, 10)))
        d = runs.compare(a, c)
        self.assertFalse(d.agree)
        self.assertEqual(len(d.only_a), 2)
        self.assertFalse(runs.compare(res(mk("bulk", ("region", (0, 0, 1, 1)))),
                                      res(mk("floating_gate", ("region", (0, 0, 1, 1))))).agree)


class Facts(unittest.TestCase):
    """Net classes and device ratings of the PDK manifests, read from the PDKs' own files."""

    def facts(self, name):
        try:
            p = lr.pdk(name)
        except FileNotFoundError:
            self.skipTest(f"{name} not installed")
        nets = {r["pattern"]: (r["kind"], r["voltage"]) for r in p.nets()}
        return nets, {r["spice_name"]: (r["v_gate_max"], r["v_ds_max"]) for r in p.device_ratings()}

    def test_sky130(self):
        nets, rates = self.facts("sky130A")
        self.assertEqual({k: nets[k] for k in ("VPWR", "VPB", "VGND", "VNB")},
                         {"VPWR": ("power", "1.8"), "VPB": ("power", "1.8"),
                          "VGND": ("ground", "0"), "VNB": ("ground", "0")})
        self.assertEqual(rates["sky130_fd_pr__nfet_01v8"], ("1.8", "1.8"))
        self.assertEqual(rates["sky130_fd_pr__nfet_g5v0d10v5"], ("5", "10.5"))
        self.assertEqual(rates["sky130_fd_pr__pfet_20v0"], (None, "20"))
        self.assertEqual({r["pattern"]: r["voltage"] for r in lr.pdk("sky130A").nets("sky130_fd_sc_hvl")}["VPWR"], "3.3")

    def test_gf180_and_ihp(self):
        nets, rates = self.facts("gf180mcuD")
        self.assertEqual((nets["VDD"], nets["VSS"]), (("power", "5"), ("ground", "0")))
        self.assertEqual(rates["nfet_06v0"], ("6", "6"))
        nets, rates = self.facts("ihp-sg13g2")
        self.assertEqual((nets["VDD"], nets["VSS"]), (("power", None), ("ground", None)))
        self.assertEqual(rates["sg13_hv_nmos"], (None, "3.3"))

    def test_rules_carry_the_facts_both_ways(self):
        r = rules()
        back, _ = lr.read("rules", lr.write("rules", r)[0])
        self.assertEqual(back.net_classes, r.net_classes)
        self.assertEqual(back.device_ratings, r.device_ratings)
        self.assertEqual([c.id for c in back.checks if c.stage == "erc"], [c.id for c in CHECKS])

    def test_every_erc_check_reads_back(self):
        doc = json.loads(lr.write("rules", rules())[0])
        back, report = lr.read("rules", json.dumps(doc))
        self.assertEqual([c.id for c in back.checks if c.stage == "erc"], [c.id for c in CHECKS])
        self.assertEqual(list(report), [])

@unittest.skipUnless(HAVE, NEEDS)
class Fixtures(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.root = Path(tempfile.mkdtemp(prefix="lr-erc-"))
        subprocess.run(["klayout", "-b", "-r", FIXTURES, "-rd", f"out={cls.root}"], check=True)
        cls.index = json.loads((cls.root / "index.json").read_text())
        cls.decks = {}
        for kind in ("hard", "soft"):
            text, report = lr.write("klayout", rules(kind == "soft"), stages=("erc",))
            assert report.ok, report.errors
            cls.decks[kind] = cls.root / f"{kind}.lvs"
            cls.decks[kind].write_text(text)

    def test_each_fixture(self):
        for name, want in sorted(self.index.items()):
            with self.subTest(name):
                j, r, _ = run_erc(self.root, self.decks[want["deck"]], self.root / f"{name}.gds",
                                  "top", name)
                self.assertIsNotNone(r.clean, r.log)
                self.assertEqual(flagged(r), want["flags"], [(m.rule, m.anchor) for m in r.markers])

    def test_anchors_name_what_is_flagged(self):
        _, r, _ = run_erc(self.root, self.decks["hard"], self.root / "label_short.gds", "top", "anchor")
        self.assertEqual([m.anchor for m in r.markers], [("labels", ("A", "B"))])
        _, r, _ = run_erc(self.root, self.decks["hard"], self.root / "floating.gds", "top", "anchor2")
        (m,) = r.markers
        self.assertEqual(m.anchor[0], "point")
        x, y = m.anchor[1]
        x0, y0, x1, y1 = m.box
        self.assertTrue(x0 <= x <= x1 and y0 <= y <= y1)
        _, r, _ = run_erc(self.root, self.decks["hard"], self.root / "overvoltage.gds", "top", "anchor3")
        self.assertEqual({m.anchor[0] for m in r.markers}, {"region"})
        self.assertEqual(len(r.markers), 2)  # the nMOS and the pMOS gate

    def test_compare_by_rule_and_anchor(self):
        _, a, _ = run_erc(self.root, self.decks["hard"], self.root / "label_open.gds", "top", "ca")
        _, b, _ = run_erc(self.root, self.decks["hard"], self.root / "label_open.gds", "top", "cb")
        _, c, _ = run_erc(self.root, self.decks["hard"], self.root / "label_short.gds", "top", "cc")
        self.assertTrue(runs.compare(a, b).agree)
        self.assertFalse(runs.compare(a, c).agree)


# The cause of each standard-cell finding, by rule. A rule not listed here fails the test.
CAUSES = {
    "floating_well": "a standalone sky130_fd_sc_hd cell has an n-well and no n-tap: the library "
                     "puts the taps in separate tapvpwrvgnd_1 cells placed along each row",
}

NAMES = """
import pya
ly = pya.Layout(); ly.read(src)
L = lambda a, b: ly.layer(a, b)
out = []
for c in ly.each_cell():
    r = lambda spec: pya.Region(c.begin_shapes_rec(L(*spec)))
    ntap = r((65, 44)) & r((93, 44)) & r((64, 20))
    out.append(c.name + " " + str(int(not r((64, 20)).is_empty())) + " " + str(int(not ntap.is_empty())))
open(dst, "w").write("\\n".join(sorted(out)))
"""


@unittest.skipUnless(HAVE and (Path(HD) / "gds/sky130_fd_sc_hd.gds").is_file(), NEEDS)
class StandardCells(unittest.TestCase):
    def test_every_tenth_cell(self):
        root = Path(tempfile.mkdtemp(prefix="lr-erc-hd-"))
        gds = Path(HD) / "gds/sky130_fd_sc_hd.gds"
        script = root / "names.py"
        script.write_text(NAMES)
        subprocess.run(["klayout", "-b", "-r", script, "-rd", f"src={gds}", "-rd", f"dst={root}/names"],
                       check=True)
        rows = [r.split() for r in (root / "names").read_text().splitlines()]
        cells = rows[::10][:40]
        self.assertEqual(len(cells), 40)
        # no tap_distance: the library keeps its taps in separate cells (see CAUSES)
        text, report = lr.write("klayout", rules(latch=False), stages=("erc",))
        deck = root / "erc.lvs"
        deck.write_text(text)
        found = {}
        for cell, has_well, has_ntap in cells:
            _, r, _ = run_erc(root, deck, gds, cell, cell)
            self.assertIsNotNone(r.clean, f"{cell}: {r.log[-400:]}")
            found[cell] = flagged(r)
            unexplained = [rule for rule in found[cell] if rule not in CAUSES]
            self.assertEqual(unexplained, [], f"{cell}: findings without a cause")
            # the cause, checked on the layout itself: flagged exactly when it has a well and no n-tap
            self.assertEqual("floating_well" in found[cell], has_well == "1" and has_ntap == "0", cell)
        print("standard cells flagged:", {c: f for c, f in found.items() if f})
        print("standard cells clean:", [c for c, f in found.items() if not f])


if __name__ == "__main__":
    unittest.main()
