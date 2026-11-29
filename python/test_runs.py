"""layoutrack.runs: plan, run (here or remote), parse, compare.

Run: cd python && python3 -I -m unittest test_runs -v
Tool tests need `nix develop .#check -c ...` (from LayoutRack/) and sky130A under
$PDK_ROOT (~/.volare); the remote test needs LAYOUTRACK_REMOTE_HOST; the Calibre run LAYOUTRACK_CALIBRE_HOST and
LAYOUTRACK_CALIBRE_SETUP; the SVRF read/write the extension (zig build py). Each is
skipped, saying so, when what it needs is absent.
"""
import os
import shlex
import shutil
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import layoutrack as lr  # noqa: E402
from layoutrack import runs  # noqa: E402

PDK = os.path.join(os.path.expanduser(os.environ.get("PDK_ROOT", "~/.volare")), "sky130A")
TECH = os.path.join(PDK, "libs.tech")
KLAYOUT_DRC = os.path.join(TECH, "klayout", "drc", "sky130A_mr.drc")
MAGIC_TECH = os.path.join(TECH, "magic", "sky130A.tech")
HD = os.path.join(PDK, "libs.ref", "sky130_fd_sc_hd")
INV = "sky130_fd_sc_hd__inv_1"
FIXTURES = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "tools", "fixtures.py")
HAVE_PDK = os.path.isfile(MAGIC_TECH)
TOOLS = {t: HAVE_PDK and shutil.which(t) is not None for t in ("klayout", "magic", "netgen")}
NEEDS = "needs sky130A and `nix develop .#check` ({})"


def tmp():
    return tempfile.mkdtemp(prefix="lr-runs-")


class Plan(unittest.TestCase):
    def test_plan_is_data(self):  # copied from test_layoutrack.Jobs
        j = runs.job("klayout", "drc", KLAYOUT_DRC, layout="inv.gds", top="inv", workdir=tmp())
        self.assertEqual(j.argv[0], "klayout")
        self.assertIn("report", j.outputs)
        self.assertTrue(all(isinstance(a, str) for a in j.argv))

    def test_unsupported_pair(self):
        with self.assertRaisesRegex(ValueError, "supported"):
            runs.job("calibre", "erc", "x.svrf", layout="a.gds", top="a", workdir=tmp())

    def test_magic_writes_its_driver(self):
        j = runs.job("magic", "lvs", MAGIC_TECH, layout="a.gds", top="a", workdir=tmp())
        self.assertIn("ext2spice", Path(j.inputs["script"]).read_text())
        self.assertEqual(j.env["LR_NETLIST"], j.outputs["netlist"])

    def test_remote_plan_rewrites_paths(self):
        d = tmp()
        j = runs.job("netgen", "lvs", "/pdk/setup.tcl", layout=os.path.join(d, "x.spice"), top="inv",
                     workdir=d, netlist="/pdk/ref.spice")
        puts, cmd, gets = runs.remote_plan(j, "/r", setup="/site/setup.sh")
        self.assertIn(("/pdk/ref.spice", "/r/in-netlist-ref.spice"), puts)
        self.assertIn((os.path.join(d, "x.spice"), "/r/x.spice"), puts)
        self.assertEqual(sorted(gets), [(j.outputs["json"], "/r/lvs.json"), (j.outputs["report"], "/r/lvs.out")])
        argv = shlex.split(cmd.split(" && ")[-1])
        self.assertEqual(argv[:5], ["env", "netgen", "-batch", "lvs", "/r/x.spice inv"])
        self.assertTrue(cmd.startswith("cd /r && . /site/setup.sh && "))
        self.assertNotIn(d, cmd)


M = runs.Marker("met1.2", "met1", (0, 0, 100, 100))


def res(*markers, tool="klayout"):
    return runs.Results(tool, "drc", not markers, markers, (), None, "")


class Compare(unittest.TestCase):
    def test_compare(self):  # copied from test_layoutrack.Jobs
        a = runs.Results("magic", "drc", False, (M,), (), None, "")
        b = runs.Results("klayout", "drc", False, (M,), (), None, "")
        self.assertTrue(runs.compare(a, b).agree)
        c = runs.Results("klayout", "drc", True, (), (), None, "")
        self.assertEqual(runs.compare(a, c).only_a, (M,))

    def test_tolerance(self):
        near, far = M._replace(box=(102, 0, 200, 100)), M._replace(box=(103, 0, 200, 100))
        self.assertTrue(runs.compare(res(M), res(near)).agree)
        self.assertEqual(runs.compare(res(M), res(far)).only_b, (far,))

    def test_one_to_one(self):
        d = runs.compare(res(M), res(M, M))
        self.assertEqual((d.agree, d.only_b), (False, (M,)))

    def test_rule_map_and_by_rule(self):
        other = runs.Marker("m1.2", "", (5000, 5000, 5100, 5100))
        self.assertFalse(runs.compare(res(M), res(other), rule_map={"m1.2": "met1.2"}).agree)
        self.assertTrue(runs.compare(res(M), res(other), rule_map={"m1.2": "met1.2"}, by="rule").agree)
        self.assertEqual(runs.compare(res(M), res(other), by="rule").only_b, (other,))

    def test_failed_run_agrees_with_nothing(self):
        failed = runs.Results("klayout", "drc", None, (), (), None, "exit status 1")
        self.assertFalse(runs.compare(failed, res()).agree)


class CalibrePlan(unittest.TestCase):
    def test_wrapper_names_layout_results_and_deck(self):
        d = tmp()
        deck, gds = os.path.join(d, "fp.rul"), os.path.join(d, "x.gds")
        Path(deck).write_text("LAYER M1 11\nM1.1 { INT M1 < 0.065 }\n")
        Path(gds).write_bytes(b"\0")
        j = runs.job("calibre", "drc", deck, layout=gds, top="top", workdir=os.path.join(d, "run"))
        self.assertEqual(j.argv, ("calibre", "-drc", "-hier", "rules.svrf"))
        rules = Path(j.inputs["rules"]).read_text()
        for line in ('LAYOUT PATH "layout-x.gds"', 'LAYOUT PRIMARY "top"', "LAYOUT SYSTEM GDSII",
                     'DRC RESULTS DATABASE "report.rdb" ASCII', "DRC MAXIMUM RESULTS ALL", 'INCLUDE "deck-fp.rul"'):
            self.assertIn(line, rules)
        self.assertEqual(Path(j.inputs["deck"]).read_text(), Path(deck).read_text())  # copied beside it
        self.assertTrue(all(os.path.dirname(p) == j.cwd for p in j.inputs.values()))

    def test_csh_setup_runs_in_tcsh(self):
        d = tmp()
        deck, gds = os.path.join(d, "a.rul"), os.path.join(d, "a.gds")
        Path(deck).write_text("")
        Path(gds).write_bytes(b"\0")
        j = runs.job("calibre", "drc", deck, layout=gds, top="a", workdir=os.path.join(d, "run"))
        puts, cmd, gets = runs.remote_plan(j, "/r", setup="/site/cal.csh")
        self.assertIn("tcsh -c", cmd)
        self.assertIn("source /site/cal.csh", cmd)
        self.assertIn(("" + j.outputs["report"], "/r/report.rdb"), gets)
        self.assertEqual(sorted(r for _, r in puts), ["/r/deck-a.rul", "/r/layout-a.gds", "/r/rules.svrf"])


CALIBRE = all(os.environ.get(k) for k in ("LAYOUTRACK_CALIBRE_HOST", "LAYOUTRACK_CALIBRE_SETUP"))


@unittest.skipUnless(CALIBRE and shutil.which("klayout"),
                     "needs LAYOUTRACK_CALIBRE_HOST, LAYOUTRACK_CALIBRE_SETUP and klayout (nix develop .#check)")
class Calibre(unittest.TestCase):
    def test_width_at_and_under_the_limit(self):
        d = tmp()
        subprocess.run(["klayout", "-b", "-r", FIXTURES, "-rd", f"out={d}"], check=True, capture_output=True)
        deck = os.path.join(d, "w.svrf")
        Path(deck).write_text("LAYER MAP 68 DATATYPE 20 1000\nLAYER M1 1000\nW.1 { @ width\nINT M1 < 0.14 }\n")
        j = runs.job("calibre", "drc", deck, layout=os.path.join(d, "fixtures.gds"), top="top",
                     workdir=os.path.join(d, "cal"))
        runs.remote_run(j, os.environ["LAYOUTRACK_CALIBRE_HOST"], setup=os.environ["LAYOUTRACK_CALIBRE_SETUP"])
        r = runs.results(j)
        self.assertIs(r.clean, False, r.log[-2000:])
        cases = __import__("json").load(open(os.path.join(d, "cases.json")))
        inside = lambda m, c: cases[c][0] <= m.box[0] and m.box[2] <= cases[c][2] \
            and cases[c][1] <= m.box[1] and m.box[3] <= cases[c][3]  # noqa: E731
        self.assertTrue(any(inside(m, "w.below") for m in r.markers))
        self.assertFalse(any(inside(m, "w.at") for m in r.markers))


try:
    from layoutrack import _core  # noqa: F401
    import layoutrack as lr
except ImportError:
    lr = None


@unittest.skipUnless(lr, "needs the extension: zig build py")
class Svrf(unittest.TestCase):
    DECK = "LAYER M1 11\nM1.1 {\n@ Minimum width\nINTERNAL M1 < 0.065\n}\n"

    def test_read_and_write_from_python(self):
        rules, report = lr.read("svrf", self.DECK)
        self.assertTrue(report.ok)
        self.assertEqual(rules.table()["M1.1"], 65)
        text, wreport = lr.write("svrf", rules)
        self.assertIn("INTERNAL M1 < 0.065", text)
        again, _ = lr.read("svrf", text)
        self.assertEqual(again.without_sources(), rules.without_sources())


class Parse(unittest.TestCase):
    def test_klayout_lvsdb(self):
        with tempfile.TemporaryDirectory() as d:
            j = runs.job("klayout", "lvs", "demo.lvs", layout="demo.gds",
                         top="inv", workdir=d, netlist="demo.cdl")
            self.assertIn("schematic=" + j.inputs["netlist"], j.argv)
            report = Path(j.outputs["report"])
            report.write_text("#%lvsdb-klayout\nZ( X('inv (a)' INV 1 Z(P(() 1 1))) )\n")
            self.assertIs(runs.results(j).clean, True)
            report.write_text("#%lvsdb-klayout\nZ( X(inv INV 5 Z(N(1 () 2))) )\n")
            r = runs.results(j)
            self.assertIs(r.clean, False)
            self.assertIn("inv N 1 () 2", r.mismatches)
            report.write_text("#%lvsdb-klayout\nZ(X(inv INV 1)")
            self.assertIsNone(runs.results(j).clean)
            report.unlink()
            for message, clean in [("Netlists match.", True), ("Netlists don't match", False)]:
                Path(j.outputs["log"]).write_text(message + "\n#exit 0\n")
                self.assertIs(runs.results(j).clean, clean)

    @unittest.skipUnless(TOOLS["klayout"], NEEDS.format("klayout"))
    def test_klayout_generated_lvsdb(self):
        with tempfile.TemporaryDirectory() as d:
            deck = Path(d, "pins.lvs")
            deck.write_text("deep\nsource($input, $top_cell)\nreport_lvs($report)\n"
                            "m = input(68, 20)\nconnect(m, labels(68, 5))\n"
                            "netlist.make_top_level_pins\nschematic($schematic)\ncompare\n")
            ref = Path(d, "pins.cir")
            ref.write_text(f".subckt {INV} a b\nR1 a b 10k\n.ends\n")
            j = runs.job("klayout", "lvs", deck, layout=Path(HD, "gds/sky130_fd_sc_hd.gds"),
                         top=INV, netlist=ref, workdir=d)
            runs.run(j)
            r = runs.results(j)
            self.assertIs(r.clean, False, r.log)
            self.assertTrue(r.mismatches)

    def test_calibre_rdb(self):  # no Calibre here: the ASCII format, precision 1000 dbu/um
        d = tmp()
        rdb = os.path.join(d, "x.rdb")
        Path(rdb).write_text("top 1000\nM1.S.1\n1 1 1\nspace < 0.14\np 1 4\n0 0\n130 0\n130 1000\n0 1000\n")
        r = runs.results(runs.Job("calibre", "drc", (), d, {}, {}, {"report": rdb}))
        self.assertEqual((r.clean, r.markers), (False, (runs.Marker("M1.S.1", "", (0, 0, 130, 1000)),)))

    def test_unreadable_is_none(self):
        j = runs.job("klayout", "drc", KLAYOUT_DRC, layout="a.gds", top="a", workdir=tmp())
        r = runs.results(j)
        self.assertIsNone(r.clean)
        self.assertIn("unreadable", r.log)


@unittest.skipUnless(TOOLS["klayout"] and TOOLS["magic"], NEEDS.format("klayout, magic"))
class Drc(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.d = tmp()
        subprocess.run(["klayout", "-b", "-r", FIXTURES, "-rd", f"out={cls.d}"], check=True, capture_output=True)
        gds = os.path.join(cls.d, "fixtures.gds")
        cls.kl = runs.job("klayout", "drc", KLAYOUT_DRC, layout=gds, top="top", workdir=os.path.join(cls.d, "kl"),
                          extra={"feol": 0, "beol": 1})
        cls.mg = runs.job("magic", "drc", MAGIC_TECH, layout=gds, top="top", workdir=os.path.join(cls.d, "mg"),
                          extra={"euclidean": True})
        runs.run(cls.kl), runs.run(cls.mg)

    def test_markers_in_nm(self):
        for j in (self.kl, self.mg):
            r = runs.results(j)
            self.assertIs(r.clean, False, r.log[:500])
            self.assertTrue(all(isinstance(v, int) for m in r.markers for v in m.box))
            # w.below (fixtures.py): a 130 nm met1 bar at x 10000..10130
            self.assertTrue(any(m.box[0] >= 9000 and m.box[2] <= 15000 and m.rule in ("m1.1", "met1.1")
                                for m in r.markers), r.markers)


@unittest.skipUnless(TOOLS["klayout"] and TOOLS["magic"], NEEDS.format("klayout, magic"))
class MagicStyle(unittest.TestCase):
    """Magic's default style is the tech's first, sky130's drc(fast): it skips the cif* rules."""

    def test_full_style_checks_cif_rules(self):
        d = tmp()
        gen = os.path.join(os.path.dirname(FIXTURES), "measure", "recipe_fixtures.py")
        subprocess.run(["klayout", "-b", "-r", gen, "-rd", f"out={d}"], check=True, capture_output=True)
        gds = os.path.join(d, "recipes.gds")
        rules = {}
        for style in ("", "drc(full)"):
            j = runs.job("magic", "drc", MAGIC_TECH, layout=gds, top="top", workdir=os.path.join(d, style or "default"),
                         extra={"euclidean": True, "style": style})
            runs.run(j)
            rules[style] = {m.rule for m in runs.results(j).markers}
        self.assertIn("met1.3a", rules["drc(full)"])  # cifspacing, under variants (full)
        self.assertNotIn("met1.3a", rules[""])


@unittest.skipUnless(TOOLS["klayout"] and TOOLS["magic"], NEEDS.format("klayout, magic"))
class MagicListing(unittest.TestCase):
    """Magic's `drc listall why` from a hierarchy leaves out subcell errors; the driver checks a flat copy."""

    def test_every_instance_reported(self):
        # every 20th hd cell, 25 um apart in rows of 12: each, standing alone, fails LU.2/LU.3/nwell.4
        d = tmp()
        gds, script = os.path.join(d, "grid.gds"), os.path.join(d, "grid.py")
        Path(script).write_text(
            "import pya\n"
            "src = pya.Layout(); src.read(lib)\n"
            "ly = pya.Layout(); ly.dbu = 0.001; top = ly.create_cell('top')\n"
            "names = sorted(c.name for c in src.top_cells() if c.name.startswith('sky130_fd_sc_hd__'))[::20]\n"
            "for i, n in enumerate(names):\n"
            "    c = ly.create_cell(n); c.copy_tree(src.cell(n))\n"
            "    top.insert(pya.CellInstArray(c.cell_index(), pya.Trans((i % 12) * 25000, (i // 12) * 25000)))\n"
            "ly.write(out)\n")
        subprocess.run(["klayout", "-b", "-r", script, "-rd", "lib=" + os.path.join(HD, "gds", "sky130_fd_sc_hd.gds"),
                        "-rd", f"out={gds}"], check=True, capture_output=True)
        j = runs.job("magic", "drc", MAGIC_TECH, layout=gds, top="top", workdir=os.path.join(d, "mg"),
                     extra={"euclidean": True, "style": "drc(full)"})  # nwell.4 is a full-style rule
        runs.run(j)
        at = {(m.box[0] // 25000, m.box[1] // 25000) for m in runs.results(j).markers if m.rule == "nwell.4"}
        self.assertGreaterEqual(len(at), 20, sorted(at))  # 22 cells; hierarchical listing gave 15

    def test_violation_on_the_layout_edge(self):
        d = tmp()
        gds, script = os.path.join(d, "edge.gds"), os.path.join(d, "edge.py")
        Path(script).write_text(  # li 160 wide (li.1: 170), the rightmost shape of the layout
            "import pya\nly = pya.Layout(); ly.dbu = 0.001; t = ly.create_cell('top')\n"
            "for x in (0, 5000): t.shapes(ly.layer(67, 20)).insert(pya.Box(x, 0, x + 160, 2000))\nly.write(out)\n")
        subprocess.run(["klayout", "-b", "-r", script, "-rd", f"out={gds}"], check=True, capture_output=True)
        j = runs.job("magic", "drc", MAGIC_TECH, layout=gds, top="top", workdir=os.path.join(d, "mg"))
        runs.run(j)
        self.assertEqual(sorted(m.box[0] // 1000 for m in runs.results(j).markers if m.rule == "li.1"), [0, 5])


@unittest.skipUnless(TOOLS["klayout"], NEEDS.format("klayout"))
class DeepReport(unittest.TestCase):
    """A deep-mode .lyrdb reports a marker in the subcell it was found in; results() places it in the top."""

    def test_subcell_marker_in_top_frame(self):
        d = tmp()
        gds, script, deck = (os.path.join(d, n) for n in ("h.gds", "h.py", "w.drc"))
        Path(script).write_text(  # a thin bar in `sub`, placed R90 in `mid`, `mid` placed M45 in `top`
            "import pya\n"
            "ly = pya.Layout(); ly.dbu = 0.001\n"
            "top, mid, sub = (ly.create_cell(n) for n in ('top', 'mid', 'sub'))\n"
            "sub.shapes(ly.layer(68, 20)).insert(pya.Box(0, 0, 100, 1000))\n"
            "mid.insert(pya.CellInstArray(sub.cell_index(), pya.Trans(pya.Trans.R90, 5000, 0)))\n"
            "top.insert(pya.CellInstArray(mid.cell_index(), pya.Trans(pya.Trans.M45, 20000, 3000)))\n"
            "ly.write(out)\n")
        subprocess.run(["klayout", "-b", "-r", script, "-rd", f"out={gds}"], check=True, capture_output=True)
        boxes = {}
        for mode in ("deep", "flat"):
            Path(deck).write_text(f"source($input, $top_cell)\nreport('w', $report)\n{mode}\n"
                                  "input(68, 20).width(0.14).output('w', 'width')\n")
            j = runs.job("klayout", "drc", deck, layout=gds, top="top", workdir=os.path.join(d, mode))
            runs.run(j)
            boxes[mode] = [m.box for m in runs.results(j).markers]
        self.assertEqual(boxes["deep"], [(20000, 7000, 20100, 8000)])
        self.assertEqual(boxes["deep"], boxes["flat"])


@unittest.skipUnless(TOOLS["klayout"] and TOOLS["magic"] and TOOLS["netgen"], NEEDS.format("klayout, magic, netgen"))
class Lvs(unittest.TestCase):
    """Magic extracts inv_1, Netgen compares it with the PDK's reference netlist."""

    def lvs(self, gds):
        d = tmp()
        ext = runs.job("magic", "lvs", MAGIC_TECH, layout=gds, top=INV, workdir=os.path.join(d, "ext"))
        runs.run(ext)
        netlist = runs.results(ext).netlist
        self.assertIsNotNone(netlist, runs.results(ext).log[:500])
        cmp = runs.job("netgen", "lvs", os.path.join(TECH, "netgen", "sky130A_setup.tcl"), layout=netlist, top=INV,
                       workdir=os.path.join(d, "lvs"), netlist=os.path.join(HD, "spice", "sky130_fd_sc_hd.spice"))
        runs.run(cmp)
        return runs.results(cmp)

    def test_clean(self):
        r = self.lvs(os.path.join(HD, "gds", "sky130_fd_sc_hd.gds"))
        self.assertIs(r.clean, True, r.log[-2000:])
        self.assertEqual(r.mismatches, ())

    def test_missing_contact(self):
        # Delete inv_1's poly contact (the licon on poly): input A no longer reaches the gates.
        d = tmp()
        gds, script = os.path.join(d, "mutant.gds"), os.path.join(d, "mutate.py")
        Path(script).write_text(
            "import pya\n"
            "ly = pya.Layout(); ly.read(src); c = ly.cell(top)\n"
            "poly = pya.Region(c.begin_shapes_rec(ly.layer(66, 20)))\n"
            "cuts = c.shapes(ly.layer(66, 44))\n"
            "cuts.erase(next(s for s in cuts.each() if not poly.interacting(pya.Region(s.polygon)).is_empty()))\n"
            "opt = pya.SaveLayoutOptions(); opt.select_cell(c.cell_index()); ly.write(out, opt)\n")
        subprocess.run(["klayout", "-b", "-r", script, "-rd", "src=" + os.path.join(HD, "gds", "sky130_fd_sc_hd.gds"),
                        "-rd", f"top={INV}", "-rd", f"out={gds}"], check=True, capture_output=True)
        r = self.lvs(gds)
        self.assertIs(r.clean, False, r.log[-2000:])
        self.assertTrue(r.mismatches)
        print("\n  mismatches:", *r.mismatches, sep="\n    ", file=sys.stderr)

def _real(x):  # GDS excess-64 real
    e = 0
    while x >= 1:
        x, e = x / 16, e + 1
    while x < 1 / 16:
        x, e = x * 16, e - 1
    return bytes([64 + e]) + int(x * 2 ** 56).to_bytes(7, "big")


def write_gds(path, cells):
    """cells: [(name, srefs [(cell, x, y)], boxes [(layer, datatype, x0, y0, x1, y1)])], 1 nm units.
    A referenced name with no entry stays undefined, which KLayout will not write."""
    rec = lambda t, d, p=b"": (4 + len(p)).to_bytes(2, "big") + bytes([t, d]) + p  # noqa: E731
    nm = lambda n: n.encode() + b"\0" * (len(n) % 2)  # noqa: E731
    i4 = lambda *v: b"".join(x.to_bytes(4, "big", signed=True) for x in v)  # noqa: E731
    out = rec(0, 2, b"\0\7") + rec(1, 2, bytes(24)) + rec(2, 6, nm("lib")) + rec(3, 5, _real(1e-3) + _real(1e-9))
    for name, srefs, boxes in cells:
        out += rec(5, 2, bytes(24)) + rec(6, 6, nm(name))
        for l, d, x0, y0, x1, y1 in boxes:
            out += (rec(8, 0) + rec(0x0d, 2, l.to_bytes(2, "big")) + rec(0x0e, 2, d.to_bytes(2, "big"))
                    + rec(0x10, 3, i4(x0, y0, x1, y0, x1, y1, x0, y1, x0, y0)) + rec(0x11, 0))
        for n, x, y in srefs:
            out += rec(0x0a, 0) + rec(0x12, 6, nm(n)) + rec(0x10, 3, i4(x, y)) + rec(0x11, 0)
        out += rec(7, 0)
    Path(path).write_bytes(out + rec(4, 0))
    return path


SKY = lr.pdk("sky130A", os.path.dirname(PDK)) if HAVE_PDK else None


@unittest.skipUnless(TOOLS["magic"], NEEDS.format("magic"))
class CellPaths(unittest.TestCase):
    """PDK cells with a Magic view: the rc's addpath lines, as `extra["cell_paths"]`."""
    PNP = "sky130_fd_pr__rf_pnp_05v5_W0p68L0p68"

    def devices(self, gds, **extra):
        j = runs.job("magic", "lvs", MAGIC_TECH, layout=gds, top="top", workdir=tmp(), extra=extra)
        runs.run(j)
        r = runs.results(j)
        if not extra:  # without the library Magic may leave no netlist at all for the missing cell
            return 0 if r.netlist is None else Path(r.netlist).read_text().count("sky130_fd_pr__pnp_05v5_W0p68L0p68")
        self.assertIsNotNone(r.netlist, r.log[:500])
        return Path(r.netlist).read_text().count("sky130_fd_pr__pnp_05v5_W0p68L0p68")

    def test_manifest_paths_exist(self):
        paths = SKY.magic_cell_paths
        self.assertIn(os.path.join(PDK, "libs.ref", "sky130_fd_pr", "mag"), paths)
        self.assertTrue(all(os.path.isdir(p) for p in paths))

    def test_undefined_cell_found_on_the_path(self):
        gds = write_gds(os.path.join(tmp(), "pnp.gds"), [("top", [(self.PNP, 0, 0)], [])])
        self.assertEqual(self.devices(gds), 0)  # a bare GDS reader has no such cell
        self.assertGreaterEqual(self.devices(gds, cell_paths=SKY.magic_cell_paths), 1)

    def test_library_view_wins_over_a_gds_copy(self):
        # The GDS defines the cell too (here: one met1 box, no device). Measured: addpath alone keeps the GDS copy.
        gds = write_gds(os.path.join(tmp(), "shadow.gds"),
                        [(self.PNP, [], [(68, 20, 0, 0, 3000, 3000)]), ("top", [(self.PNP, 0, 0)], [])])
        self.assertEqual(self.devices(gds), 0)
        self.assertGreaterEqual(self.devices(gds, cell_paths=SKY.magic_cell_paths), 1)

    def test_library_cells_are_the_gds_cells_with_a_view(self):
        gds = write_gds(os.path.join(tmp(), "s.gds"), [(self.PNP, [], []), ("other", [], []), ("top", [(self.PNP, 0, 0)], [])])
        self.assertEqual(runs._library_cells(gds, SKY.magic_cell_paths, "top"), [self.PNP])


ANTENNA_LAYOUT = """
import pya, os
ly = pya.Layout(); ly.read(os.path.expanduser("~/.volare/sky130A/libs.ref/sky130_fd_sc_hd/gds/sky130_fd_sc_hd.gds"))
inv = ly.cell("sky130_fd_sc_hd__inv_1")
top = ly.create_cell("lr_antenna")
top.insert(pya.CellInstArray(inv.cell_index(), pya.Trans()))
# input A is a li1 pin at (320,1075)-(650,1315): an mcon and a met1 pad on it, then a wire of $LEN nm to the left
top.shapes(ly.layer(67, 44)).insert(pya.Box(360, 1115, 530, 1285))
top.shapes(ly.layer(68, 20)).insert(pya.Box(300, 1080, 590, 1320))
if $LEN: top.shapes(ly.layer(68, 20)).insert(pya.Box(-$LEN, 1130, 590, 1270))
o = pya.SaveLayoutOptions(); o.format = "GDS2"; o.add_cell(top.cell_index())
ly.write(r"$OUT", o)
"""


def antenna_gds(length_nm):
    d = tmp()
    script = os.path.join(d, "mk.py")
    Path(script).write_text(ANTENNA_LAYOUT.replace("$LEN", str(length_nm)).replace("$OUT", os.path.join(d, "ant.gds")))
    subprocess.run(["klayout", "-b", "-r", script], check=True, capture_output=True)
    return os.path.join(d, "ant.gds")


@unittest.skipUnless(TOOLS["klayout"] and TOOLS["magic"], NEEDS.format("klayout, magic"))
class MagicAntenna(unittest.TestCase):
    def check(self, length):
        j = runs.job("magic", "antenna", MAGIC_TECH, layout=antenna_gds(length), top="lr_antenna", workdir=tmp())
        runs.run(j)
        return runs.results(j)

    def test_long_met1_wire_on_a_gate_flags(self):
        r = self.check(200000)  # 200 um of met1 on inv_1's input: ratio 584 against sky130's 400
        self.assertIs(r.clean, False, r.log[:500])
        self.assertEqual({m.rule for m in r.markers}, {"antenna.metal1"})
        self.assertTrue(all(isinstance(v, int) for m in r.markers for v in m.box))
        self.assertTrue(any(m.box[0] == -200000 for m in r.markers), r.markers)  # the wire's left end, nm

    def test_short_wire_is_clean(self):
        r = self.check(0)
        self.assertIs(r.clean, True, r.log[:500])


@unittest.skipUnless(TOOLS["magic"], NEEDS.format("magic"))
class MagicDensity(unittest.TestCase):
    def check(self, cells, top):
        gds = write_gds(os.path.join(tmp(), "d.gds"), cells)
        j = runs.job("magic", "density", MAGIC_TECH, layout=gds, top=top, workdir=tmp(), extra={"density": SKY.magic_density})
        runs.run(j)
        return runs.results(j)

    def test_empty_layers_flag_min(self):
        r = self.check([("top", [], [(68, 20, 0, 0, 20000, 20000), (68, 20, 0, 0, 1000, 1000)])], "top")
        rules = {m.rule for m in r.markers}
        self.assertIn("MET2.density.min", rules)  # nothing on met2
        self.assertNotIn("MET1.density.min", rules)  # fully covered
        self.assertIn("MET1.density.max", rules)  # and over the 60 % limit
        m = next(m for m in r.markers if m.rule == "MET1.density.max")
        self.assertEqual(m.box, (0, 0, 20000, 20000))
        self.assertIn("density 1.0000", m.message)

    def test_in_range_is_clean(self):
        # 50 % met1 stripes (inside 35-60 %) and nothing else asked of: restrict to the met1 limit
        stripes = [(68, 20, x, 0, x + 1000, 20000) for x in range(0, 20000, 2000)]
        gds = write_gds(os.path.join(tmp(), "s.gds"), [("top", [], stripes)])
        density = {**SKY.magic_density, "layers": {"MET1": SKY.magic_density["layers"]["MET1"]}}
        j = runs.job("magic", "density", MAGIC_TECH, layout=gds, top="top", workdir=tmp(), extra={"density": density})
        runs.run(j)
        r = runs.results(j)
        self.assertIs(r.clean, True, r.log[:500] + str(r.markers))

    def test_standard_cell_parses(self):
        gds = os.path.join(HD, "gds", "sky130_fd_sc_hd.gds")
        j = runs.job("magic", "density", MAGIC_TECH, layout=gds, top=INV, workdir=tmp(), extra={"density": SKY.magic_density})
        runs.run(j)
        r = runs.results(j)
        self.assertIsNotNone(r.clean, r.log[:500])
        self.assertIn("MET5.density.min", {m.rule for m in r.markers})  # inv_1 has no met5
        self.assertNotIn("MET1.density.max", {m.rule for m in r.markers})


GF = os.path.join(os.path.dirname(PDK), "gf180mcuD")


@unittest.skipUnless(TOOLS["klayout"] and os.path.isdir(GF), NEEDS.format("klayout") + " and gf180mcuD")
class KlayoutAntennaDensity(unittest.TestCase):
    """gf180's decks (sky130 ships none for KLayout); the layout is one gate with a contact on its poly and a met1 wire."""

    def check(self, stage, wire):
        gf = lr.pdk("gf180mcuD", os.path.dirname(PDK))
        d = tmp()
        gds = write_gds(os.path.join(d, "gf.gds"), [("top", [], [(22, 0, 0, 0, 2000, 1000), (30, 0, 900, -300, 1100, 1300),
                                                                  (33, 0, 890, 1080, 1110, 1300), (34, 0, -wire, 1050, 1200, 1330)])])
        j = runs.job("klayout", stage, gf.deck(stage, "klayout"), layout=gds, top="top", workdir=os.path.join(d, "kl"))
        runs.run(j)
        return runs.results(j)

    def test_antenna(self):
        r = self.check("antenna", 400000)
        self.assertEqual({m.rule for m in r.markers}, {"ANT.16_i_ANT.2"}, r.log[-500:])
        self.assertIs(self.check("antenna", 1000).clean, True)

    def test_density(self):
        r = self.check("density", 1000)  # a 2 um layout is nowhere near the minimum densities
        self.assertIs(r.clean, False, r.log[-500:])
        self.assertTrue({"M1.4", "PL.8"} <= {m.rule for m in r.markers}, r.markers)


@unittest.skipUnless(TOOLS["klayout"] and TOOLS["magic"], NEEDS.format("klayout, magic"))
class Pex(unittest.TestCase):
    """Two 200 nm met1 wires 140 nm apart, 20 um long, labelled a and b."""

    @classmethod
    def setUpClass(cls):
        cls.d = tmp()
        ruby = os.path.join(cls.d, "pair.rb")
        cls.gds = os.path.join(cls.d, "pair.gds")
        Path(ruby).write_text(f"""
l = RBA::Layout.new
l.dbu = 0.001
top = l.create_cell("pair")
m1 = l.layer(68, 20); lbl = l.layer(68, 5)
top.shapes(m1).insert(RBA::Box.new(0, 0, 20000, 200))
top.shapes(m1).insert(RBA::Box.new(0, 340, 20000, 540))
top.shapes(lbl).insert(RBA::Text.new("a", RBA::Trans.new(100, 100)))
top.shapes(lbl).insert(RBA::Text.new("b", RBA::Trans.new(100, 440)))
l.write({cls.gds!r})
""")
        subprocess.run(["klayout", "-b", "-r", ruby], check=True, capture_output=True)

    def caps(self, conly):
        from layoutrack import extract
        j = runs.job("magic", "pex", MAGIC_TECH, layout=self.gds, top="pair", workdir=os.path.join(self.d, str(conly)),
                     extra={"conly": conly})
        runs.run(j)
        r = runs.results(j)
        self.assertTrue(r.netlist, r.log[-500:])
        return extract.caps(Path(r.netlist).read_text())

    def test_coupling_is_extracted_and_conly_has_none(self):
        rc, ground = self.caps(False), self.caps(True)
        self.assertGreaterEqual(rc["coupling"], 1)
        self.assertEqual(ground["coupling"], 0)
        self.assertGreaterEqual(ground["ground"], 2)  # each wire's coupling lumped onto the substrate
        self.assertGreater(rc["coupling_f"], 1e-15)   # 20 um at 140 nm: about 2 fF


@unittest.skipUnless(os.environ.get("LAYOUTRACK_REMOTE_HOST"), "needs LAYOUTRACK_REMOTE_HOST (an ssh host)")
class Remote(unittest.TestCase):
    """A shell-script tool planned as a Job, run on the host (a csh login shell is fine);
    LAYOUTRACK_CALIBRE_SETUP, when set, is the remote setup script sourced first."""

    def remote_dirs(self, host):
        p = subprocess.run(["ssh", "-o", "BatchMode=yes", host, "bash -c 'ls -d /tmp/layoutrack.* 2>/dev/null; true'"],
                           capture_output=True, text=True, check=True)
        return set(p.stdout.split())

    def test_round_trip(self):
        host, d = os.environ["LAYOUTRACK_REMOTE_HOST"], tmp()
        src, dst, tool = (os.path.join(d, n) for n in ("in.txt", "sub/out.txt", "tool.sh"))
        Path(src).write_text("hello\n")
        Path(tool).write_text('read line < "$1"; echo "$line from $(uname -s)" > "$2"\n')
        os.makedirs(os.path.dirname(dst))
        j = runs.Job("sh", "drc", ("sh", tool, src, dst), d, {}, {"script": tool, "layout": src},
                     {"report": dst, "log": os.path.join(d, "log")})
        before = self.remote_dirs(host)
        p = runs.remote_run(j, host, setup=os.environ.get("LAYOUTRACK_CALIBRE_SETUP"))
        self.assertEqual(p.returncode, 0, p.stderr)
        self.assertEqual(Path(dst).read_text(), "hello from Linux\n")
        self.assertIn("#exit 0", Path(j.outputs["log"]).read_text())
        self.assertEqual(self.remote_dirs(host) - before, set())  # the remote dir is deleted


if __name__ == "__main__":
    unittest.main()
