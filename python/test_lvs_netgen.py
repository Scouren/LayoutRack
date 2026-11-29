"""Check the written sky130A Netgen setup against the PDK setup on Magic extractions."""
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import layoutrack as lr
from layoutrack import runs
from test_runs import HD, INV, MAGIC_TECH, NEEDS, TECH, TOOLS

SETUP = Path(TECH, "netgen", "sky130A_setup.tcl")
GDS = Path(HD, "gds", "sky130_fd_sc_hd.gds")
SPICE = Path(HD, "spice", "sky130_fd_sc_hd.spice")


@unittest.skipUnless(SETUP.is_file(), "needs the sky130A Netgen setup")
class Setup(unittest.TestCase):
    def test_round_trip(self):
        first, report = lr.read("netgen", SETUP.read_text())
        self.assertTrue(report.ok, report.errors)
        written, report = lr.write("netgen", first)
        self.assertTrue(report.ok, report.errors)
        second, report = lr.read("netgen", written)
        self.assertTrue(report.ok, report.errors)

        def without_lines(rules):
            return rules._replace(compare=tuple({k: v for k, v in row.items() if k != "line"}
                                                for row in rules.compare))

        self.assertEqual(len(first.compare), 576)
        self.assertEqual(without_lines(first), without_lines(second))
        lvs, _ = lr.read_file("netgen", SETUP, stage="lvs")
        self.assertEqual(lvs, first)

    @unittest.skipUnless(Path(MAGIC_TECH).is_file(), "needs the sky130A Magic tech")
    def test_lvs_stage(self):
        full, _ = lr.read_file("magic", MAGIC_TECH)
        from_file, _ = lr.read_file("magic", MAGIC_TECH, stage="lvs")
        from_text, _ = lr.read("magic", Path(MAGIC_TECH).read_text(), stage="lvs")
        self.assertTrue(full.checks)
        for rules in (from_file, from_text):
            self.assertEqual(rules.checks, ())
            self.assertEqual(rules.devices, full.devices)
            self.assertEqual(rules.connects, full.connects)
            self.assertEqual([c.b for c in rules.connects if c.kind == "global"], ["well"])
            self.assertNotIn("drc_variant", [s["name"] for s in rules.switches])


@unittest.skipUnless(all(TOOLS.values()) and all(p.is_file() for p in (SETUP, GDS, SPICE)),
                     NEEDS.format("magic, netgen, klayout and the sky130_fd_sc_hd library"))
class Verdicts(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.root = Path(cls.enterClassContext(tempfile.TemporaryDirectory(prefix="lr-netgen-")))
        cls.written = cls.root / "written.tcl"
        original, report = lr.read_file("netgen", SETUP)
        if report.errors:
            raise AssertionError(report.errors)
        setup, report = lr.write("netgen", original)
        if report.errors:
            raise AssertionError(report.errors)
        cls.written.write_text(setup)

    def klayout_script(self, name, script, **variables):
        path = self.root / (name + ".py")
        path.write_text(script)
        args = [arg for k, v in variables.items() for arg in ("-rd", f"{k}={v}")]
        subprocess.run(["klayout", "-b", "-r", str(path), *args], check=True)

    def verdicts(self, gds, cell, work):
        ext = runs.job("magic", "lvs", MAGIC_TECH, layout=gds, top=cell, workdir=work / "ext")
        runs.run(ext)
        extracted = runs.results(ext)
        self.assertIsNotNone(extracted.netlist, extracted.log[-2000:])
        verdicts = []
        for name, setup in (("original", SETUP), ("written", self.written)):
            job = runs.job("netgen", "lvs", setup, layout=extracted.netlist, top=cell,
                           netlist=SPICE, workdir=work / name)
            runs.run(job)
            result = runs.results(job)
            if result.clean is None:
                if cell == "sky130_ef_sc_hd__decap_12":
                    self.assertIn(f"Cannot find cell {cell} in file {SPICE}", result.log)
                else:
                    self.assertIn(cell, ("sky130_fd_sc_hd__fill_1", "sky130_fd_sc_hd__fill_2"),
                                  result.log[-2000:])
                    self.assertIn(f"Circuit {cell} contains no devices.", result.log)
                self.assertEqual(result.log.splitlines()[-1], "#exit 0")
            verdicts.append(result.clean)
        print(f"{work.name}: original={verdicts[0]} written={verdicts[1]}", file=sys.stderr)
        return tuple(verdicts)

    def test_library(self):
        listing = self.root / "cells.txt"
        self.klayout_script("top_cells",
                            "import pya\nfrom pathlib import Path\n"
                            "ly = pya.Layout(); ly.read(src)\n"
                            "Path(out).write_text('\\n'.join(sorted(c.name for c in ly.top_cells())))\n",
                            src=GDS, out=listing)
        names = listing.read_text().splitlines()
        # Keep the one-based 11-cell corpus and also cover the literal [::40] slice.
        for cell in dict.fromkeys([*names[::40], *names[39::40], INV]):
            with self.subTest(cell=cell):
                original, written = self.verdicts(GDS, cell, self.root / cell)
                self.assertIs(original, written)
                if cell == INV:
                    self.assertIs(original, True)

    def test_missing_contact(self):
        gds = self.root / "mutant.gds"
        self.klayout_script("mutate",
                            "import pya\n"
                            "ly = pya.Layout(); ly.read(src); c = ly.cell(top)\n"
                            "poly = pya.Region(c.begin_shapes_rec(ly.layer(66, 20)))\n"
                            "cuts = c.shapes(ly.layer(66, 44))\n"
                            "cuts.erase(next(s for s in cuts.each() if not "
                            "poly.interacting(pya.Region(s.polygon)).is_empty()))\n"
                            "opt = pya.SaveLayoutOptions(); opt.select_cell(c.cell_index()); ly.write(out, opt)\n",
                            src=GDS, top=INV, out=gds)
        self.assertEqual(self.verdicts(gds, INV, self.root / "deleted-poly-contact"), (False, False))


if __name__ == "__main__":
    unittest.main()
