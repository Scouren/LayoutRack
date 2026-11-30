"""ASAP7 (the OpenROAD-flow-scripts platform directory): KLayout DRC deck and technology LEF only.

Run from python/ with ASAP7_ROOT set to .../flow/platforms/asap7, inside `nix develop .#check`
(the deck runs need KLayout). Without the platform the kit tests skip.

Reference values: asap7_drm_201207a.pdf (the DRM), cited as "DRM p.N" by PDF page. The
deck is laurentc2's KLayout port of it; where a deck, the LEF and the DRM differ it is said
in a comment next to the assertion.

Units: the ORFS GDS files are drawn 1x (M1 18 nm wide) with a 0.25 nm database unit and the
"1x" LEF has DATABASE MICRONS 1000, so every value here is true nm.
"""
import os
import re
import shutil
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
import layoutrack as lr  # noqa: E402


def _pdk():
    try:
        return lr.pdk("asap7")
    except FileNotFoundError:
        return None


PDK = _pdk()
CELLS = ("L", "R", "SL", "SRAM")  # the four standard-cell GDS libraries of the platform


def measured(expr, op):
    """Every {value} of `op` nodes inside a check's canonical expression, in nm."""
    out = []
    if isinstance(expr, list):
        if expr and expr[0] == op and isinstance(expr[-1], dict) and "value" in expr[-1]:
            out.append(float(expr[-1]["value"]) * 1000)
        for part in expr:
            out += measured(part, op)
    return out


@unittest.skipUnless(PDK, "ASAP7 platform not found: set ASAP7_ROOT to .../flow/platforms/asap7")
class Kit(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.rules = PDK.rules()
        cls.table = cls.rules.table()
        cls.by_id = {}
        for c in cls.rules.checks:
            cls.by_id.setdefault(c.id, c)

    def test_discovery_and_units(self):
        self.assertEqual(PDK.name, "asap7")
        self.assertEqual(PDK.rules_source[0], "klayout")
        self.assertTrue(PDK.rules_source[1].endswith("drc/asap7.lydrc"))
        self.assertTrue(PDK.deck("drc", "klayout").endswith("drc/asap7.lydrc"))
        with self.assertRaises(KeyError):
            PDK.deck("lvs", "netgen")  # no Netgen setup or open LVS deck exists
        # GDS dbu 0.25 nm (UNITS record, asap7.lyt <dbu>0.00025), LEF 1 nm: 1.dbu in the deck is 0.25 nm
        self.assertEqual(PDK.grid_nm, 1)
        self.assertEqual(self.rules.dbu_nm, 0.25)

    def test_read_rows_are_only_the_formless_constructs(self):
        _, report = lr.read_file("klayout", PDK.rules_source[1], layer_names=PDK.layer_names())
        self.assertFalse([e for e in report if e.code == "unknown_construct"], report.errors)
        # `corners` (the "may not bend" rows) and `extended_out` (ACTIVE.S.2A) select corners or
        # an area along edges: no canonical form. Each is one row for the call, one for its rule.
        calls = [e for e in report.errors if "is not read" not in e.message]
        self.assertTrue(all(re.search(r"'(corners|extended_out)'", e.message) for e in calls), calls)
        ids = {re.search(r"rule '([^']+)'", e.message)[1] for e in report.errors if "is not read" in e.message}
        self.assertEqual(ids, {"FIN.AUX.1", "GATE.AUX.1", "ACTIVE.S.2A",
                               "M4.AUX.3", "M5.AUX.3", "M6.AUX.3", "M7.AUX.3"})

    def test_table_values_are_limits_not_angles(self):
        t = self.table
        # DRM p.23-24: WELL.W.1 108, W.2 54, S.1 108, S.2 54 (with_angle filters in the deck)
        self.assertEqual([t["WELL.W.1"], t["WELL.W.2"], t["WELL.S.1"], t["WELL.S.2"]], [108, 54, 108, 54])
        # DRM p.27: GATE.W.1 == 20 (horizontal), GATE.W.2 >= 40 (vertical)
        self.assertEqual([t["GATE.W.1"], t["GATE.W.2"]], [20, 40])
        # DRM p.25: FIN.W.2 >= 108. FIN.W.1 (exact 7, the bounding box height) and the pitches
        # FIN.S.1 (27) and GATE.S.1 (54) are derived layers in the deck: no single value.
        self.assertEqual(t["FIN.W.2"], 108)
        self.assertEqual(t["FIN.W.1a"], 7)
        for rule in ("FIN.W.1", "FIN.S.1", "GATE.S.1"):
            self.assertIsNone(t[rule], rule)
        self.assertEqual(t["WELL.GATE.EX.1"], 7)

    def test_metal_and_via_values_against_the_deck_and_drm(self):
        t = self.table
        # DRM p.55 (M1.W.1 18, M1.A.1 504 nm2); "the rules for M1 apply to M2 and M3" (DRM p.54)
        for metal in ("M1", "M2", "M3"):
            self.assertEqual(t[f"{metal}.W.1"], 18, metal)
            self.assertEqual(t[f"{metal}.A.1"], 504, metal)
            # M.S.1..S.6: 18, 25, 27, 31 (S.4 and S.5 share the deck's one 31 nm line), 20. The deck
            # names M1.S.2's category "  " (a typo), so rules are found by their message.
            spaces = sorted({v for c in self.rules.checks if c.message.startswith(f"{metal}.S.")
                             for v in measured(c.expr, "space")})
            self.assertEqual(spaces, [18, 20, 25, 27, 31], metal)
        # DRM p.50 V0.W.1 18; p.57 V1-V3 18; p.66 V4, V5 == 24; p.73 V6, V7 == 32
        for rule, nm in (("V0", 18), ("V1", 18), ("V2", 18), ("V3", 18),
                         ("V4", 24), ("V5", 24), ("V6", 32), ("V7", 32)):
            self.assertEqual(t[f"{rule}.W.1"], nm, rule)
        # M4/M5 24, M6/M7 32 (DRM p.61, p.68); the deck states them as with_angle(0|90) widths
        self.assertEqual([t[f"M{i}.W.1"] for i in (4, 5, 6, 7)], [24, 24, 32, 32])

    def test_queries(self):
        q = PDK.query()
        for role, nm, rule in (("metal1", 18, "M1.W.1"), ("metal2", 18, "M2.W.1"), ("metal3", 18, "M3.W.1"),
                               ("via1", 18, "V1.W.1"), ("via2", 18, "V2.W.1"), ("via3", 18, "V3.W.1"),
                               ("via4", 24, "V4.W.1"), ("contact", 18, "V0.W.1")):
            a = q.width(role)
            self.assertEqual((a.nm, a.rule_id, a.source_kind), (nm, rule, "primary"), role)
            self.assertTrue(a.file.endswith("asap7.lydrc") and a.line > 0, role)
        # The deck's directional checks (horizontal/vertical) are no plain width.
        self.assertIsNone(q.width("nwell"))
        # The LEF says M1 AREA 0.000666 um2 (666 nm2): the ORFS router's value; the deck and the
        # DRM (p.55) say 504, and the deck states it as a with_area filter, not an area check,
        # so a role query falls through to the LEF. The table has the deck's number.
        a = q.area("metal1")
        self.assertEqual((a.nm, a.source_kind), (666, "lef"))
        self.assertEqual(self.table["M1.A.1"], 504)

    def test_roles_and_layers(self):
        roles = PDK.roles
        self.assertEqual([roles[f"metal{i}"] for i in range(1, 10)], [f"M{i}" for i in range(1, 10)])
        self.assertEqual([roles[f"via{i}"] for i in range(1, 9)], [f"V{i}" for i in range(1, 9)])
        self.assertEqual(roles["contact"], "V0")
        self.assertNotIn("metal10", roles)  # the pad layer is outside the role vocabulary
        self.assertEqual((roles["diff"], roles["poly"], roles["nwell"], roles["nimplant"], roles["pimplant"]),
                         ("Active", "Gate", "well", "Nselect", "Pselect"))
        want = {"M1": (19, 0), "M2": (20, 0), "M3": (30, 0), "V0": (18, 0), "V1": (21, 0), "Gate": (7, 0),
                "Active": (11, 0), "well": (1, 0), "fin": (2, 0), "LIG": (16, 0), "LISD": (17, 0)}
        for name, pair in want.items():
            self.assertEqual(PDK.layer(name).gds, pair, name)
        self.assertEqual(PDK.layer("nwell").gds, (1, 0))      # the deck's name for the well
        self.assertEqual(PDK.layer("m1").gds, (19, 0))        # and its lower-case metal names
        self.assertEqual(PDK.layer("M1.pin").gds, (19, 251))
        self.assertEqual(PDK.report, ())
        self.assertEqual(set(PDK.role_origins.values()) - {"lef", "manifest", "rules"}, set())

    def test_optional_files_are_none_or_exist(self):
        for name in ("drm", "layermap"):
            path = PDK.optional(name)
            self.assertTrue(path is None or os.path.isfile(path), name)

    def test_round_trip_through_klayout_and_rules(self):
        text, report = lr.write("klayout", self.rules)
        # The KLayout writer says only checks of the measuring kinds (width, space, enclose,
        # area...). The deck's rules built as a filter or selector on top of one (with_angle,
        # interacting, with_area, edge_filter...) come back as `unsupported` rows, not silently.
        written = text.count(".output(")
        unsupported = [e for e in report if e.code == "unsupported"]
        self.assertGreaterEqual(written, 30)
        self.assertGreater(len(unsupported), 200)
        with tempfile.TemporaryDirectory() as d:
            deck = os.path.join(d, "translated.drc")
            Path(deck).write_text(text)
            again, back = lr.read_file("klayout", deck, layer_names=PDK.layer_names())
        self.assertFalse(back.errors, back.errors)
        self.assertEqual(len(again.checks), written)
        t2 = again.table()
        for rule, nm in t2.items():
            self.assertEqual(nm, self.table[rule], rule)
        for rule, nm in (("M1.W.1", 18), ("M3.W.1", 18), ("V0.W.1", 18), ("V4.W.1", 24), ("V7.W.1", 32)):
            self.assertEqual(t2[rule], nm, rule)
        doc, _ = lr.write("rules", self.rules)
        self.assertEqual(lr.write("rules", lr.read("rules", str(doc))[0])[0], doc)


def _wrap(src, dst):
    """A GDS with one top cell holding every top cell of `src`, spaced 1 um apart in rows
    (a standard-cell library has hundreds of top cells; the decks need one)."""
    ruby = Path(dst).with_suffix(".rb")
    ruby.write_text(f"""
l = RBA::Layout.new
l.read({str(src)!r})
tops = l.top_cells
top = l.create_cell("ASAP7_ALL")
x = 0; y = 0; row = 0
tops.each do |c|
  b = c.bbox
  next if b.empty?
  if x > 800_000
    x = 0; y += row + 4_000; row = 0
  end
  top.insert(RBA::CellInstArray.new(c.cell_index, RBA::Trans.new(x - b.left, y - b.bottom)))
  x += b.width + 4_000
  row = [row, b.height].max
end
l.write({str(dst)!r})
""")
    subprocess.run(["klayout", "-b", "-r", str(ruby)], check=True, capture_output=True)


@unittest.skipUnless(PDK and shutil.which("klayout"), "needs the ASAP7 platform and `nix develop .#check`")
class StdCells(unittest.TestCase):
    """Both decks, on the four standard-cell libraries, flag the same things (none)."""

    @classmethod
    def setUpClass(cls):
        cls.dir = tempfile.mkdtemp(prefix="asap7_")
        text, _ = lr.write("klayout", PDK.rules())
        cls.translated = os.path.join(cls.dir, "translated.drc")
        Path(cls.translated).write_text(text)
        cls.runs = {}

    @classmethod
    def tearDownClass(cls):
        shutil.rmtree(cls.dir, ignore_errors=True)

    def run_both(self, lib):
        gds = Path(PDK.root, "gds", f"asap7sc7p5t_28_{lib}_220121a.gds")
        wrapped = os.path.join(self.dir, f"{lib}.gds")
        _wrap(gds, wrapped)
        orig = lr.job("klayout", "drc", PDK.deck("drc", "klayout"), layout=wrapped, top="ASAP7_ALL",
                      workdir=os.path.join(self.dir, lib, "orig"),
                      extra={"in_gds": wrapped, "report_file": os.path.join(self.dir, lib, "orig", "report.lyrdb")})
        new = lr.job("klayout", "drc", self.translated, layout=wrapped, top="ASAP7_ALL",
                     workdir=os.path.join(self.dir, lib, "new"))
        lr.run(orig), lr.run(new)
        return lr.results(orig), lr.results(new)

    def test_libraries(self):
        """The translated deck writes the rules that are one statement of a measuring check in the
        original; on those ids both decks flag the same boxes. The rest (with_angle filters,
        derived layers, interacting selectors) the writer reports as `unsupported` and the
        translated deck does not run them: the original's markers on them are counted apart."""
        per_id = {}
        for c in PDK.rules().checks:
            per_id[c.id] = per_id.get(c.id, 0) + 1
        text = Path(self.translated).read_text()
        written = {i: len(re.findall(r'\.output\("' + re.escape(i) + r'"', text)) for i in per_id}
        whole = {i for i, n in written.items() if n and n == per_id[i]}
        self.assertGreaterEqual(len(whole), 25)
        counts = {}
        for lib in CELLS:
            a, b = self.run_both(lib)
            self.assertIsNotNone(a.clean, a.log[-400:])
            self.assertIsNotNone(b.clean, b.log[-400:])
            keep = lambda r: r._replace(markers=(k := tuple(m for m in r.markers if m.rule in whole)), clean=not k)  # noqa: E731
            diff = lr.compare(keep(a), keep(b), by="rule")
            self.assertTrue(diff.agree, (lib, diff))
            counts[lib] = (len(a.markers), len(keep(a).markers), len(b.markers))
        print("markers (original deck, original on rules the translation writes, translated deck):",
              counts, file=sys.stderr)

    def test_known_violations_are_flagged_by_both(self):
        """An M1 10 nm wide and two V0 12 nm apart (rules: 18 and 18 nm)."""
        ruby = os.path.join(self.dir, "bad.rb")
        gds = os.path.join(self.dir, "bad.gds")
        Path(ruby).write_text(f"""
l = RBA::Layout.new
l.dbu = 0.00025
top = l.create_cell("BAD")
m1 = l.layer(19, 0); v0 = l.layer(18, 0)
n = 4  # dbu per nm
top.shapes(m1).insert(RBA::Box.new(0, 0, 10*n, 200*n))
top.shapes(m1).insert(RBA::Box.new(1000*n, 0, 1100*n, 200*n))
top.shapes(m1).insert(RBA::Box.new(1110*n, 0, 1210*n, 200*n))
top.shapes(v0).insert(RBA::Box.new(2000*n, 0, 2018*n, 18*n))
top.shapes(v0).insert(RBA::Box.new(2030*n, 0, 2048*n, 18*n))
l.write({gds!r})
""")
        subprocess.run(["klayout", "-b", "-r", ruby], check=True, capture_output=True)
        jobs = [lr.job("klayout", "drc", deck, layout=gds, top="BAD", workdir=os.path.join(self.dir, "bad", tag), **kw)
                for tag, deck, kw in (("orig", PDK.deck("drc", "klayout"), {"extra": {"in_gds": gds, "report_file": os.path.join(self.dir, "bad", "orig", "report.lyrdb")}}),
                                      ("new", self.translated, {}))]
        a, b = [lr.results(j) for j in map(lambda j: (lr.run(j), j)[1], jobs)]
        both = {"M1.W.1", "V0.S.1"}  # the M1 spacing rules are chosen by edge length: not written
        keep = lambda r: r._replace(markers=(k := tuple(m for m in r.markers if m.rule in both)), clean=not k)  # noqa: E731
        self.assertEqual({m.rule for m in keep(a).markers}, both)
        diff = lr.compare(keep(a), keep(b), by="rule+region")
        self.assertTrue(diff.agree, diff)


if __name__ == "__main__":
    unittest.main()
