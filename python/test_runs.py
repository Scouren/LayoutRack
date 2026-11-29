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
