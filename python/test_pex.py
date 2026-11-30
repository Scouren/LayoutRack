"""layoutrack.pex: Magic's extract numbers <-> an ITF stack.

Run: cd python && python3 -B -m unittest test_pex -v. The Magic test needs `nix develop .#check` and sky130A.
"""
import os
import shutil
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from layoutrack import pex, runs  # noqa: E402
from test_runs import MAGIC_TECH, TOOLS  # noqa: E402

TECH = """# a tech
extract
 style ngspice variants (),(hrhc)
 lambda 1.0
 variants (),(orig)
 height allm1 1.3761 0.36   # metal1
 resist (allm1)/metal1	125
 resist (pwell,isosub)/well 4400000 0.5
 contact mcon  23000
 defaultareacap allm1 metal1 25.78
 variants (hrhc)
 resist (allm1)/metal1	145
end
"""


class Magic(unittest.TestCase):
    def test_rows_and_their_lines(self):
        rows = pex.read_magic(TECH)
        self.assertEqual([(r.kind, r.words, r.nums, r.line) for r in rows], [
            ("lambda", (), ("1.0",), 4), ("height", ("allm1",), ("1.3761", "0.36"), 6),
            ("resist", ("(allm1)/metal1",), ("125",), 7), ("resist", ("(pwell,isosub)/well",), ("4400000", "0.5"), 8),
            ("contact", ("mcon",), ("23000",), 9), ("defaultareacap", ("allm1", "metal1"), ("25.78",), 10),
            ("resist", ("(allm1)/metal1",), ("145",), 12)])
        self.assertEqual(rows[2].variants, "(),(orig)")
        self.assertEqual(rows[-1].variants, "(hrhc)")

    def test_write_is_identity_and_changes_only_what_changed(self):
        rows = pex.read_magic(TECH)
        self.assertEqual(pex.write_magic(TECH, rows), TECH)
        edited = rows[:2] + (rows[2]._replace(nums=("200",)),) + rows[3:]
        out = pex.write_magic(TECH, edited)
        self.assertEqual(out.replace("200", "125"), TECH)
        self.assertEqual(out.count("200"), 1)

    def test_a_row_whose_line_moved_is_refused(self):
        rows = pex.read_magic(TECH)
        with self.assertRaises(ValueError):
            pex.write_magic("\n" + TECH, rows)


class Itf(unittest.TestCase):
    def test_default_variant_to_itf_and_back(self):
        rows = pex.read_magic(TECH)
        itf = pex.to_itf(rows, technology="t")
        self.assertIn("CONDUCTOR allm1 { THICKNESS=0.36 RPSQ=0.125 }", itf)
        self.assertIn("VIA mcon { RPV=23 }", itf)
        self.assertNotIn("0.145", itf)  # the (hrhc) variant's row is not the default
        self.assertEqual(pex.from_itf(rows, itf), rows)

    def test_itf_numbers_reach_the_rows(self):
        rows = pex.read_magic(TECH)
        itf = "CONDUCTOR allm1 { THICKNESS=0.4 RPSQ=0.2 } $ comment\nVIA mcon { RPV=30 }\n"
        got = {(r.kind, r.line): r.nums for r in pex.from_itf(rows, itf)}
        self.assertEqual(got[("height", 6)], ("1.3761", "0.4"))
        self.assertEqual(got[("resist", 7)], ("200",))
        self.assertEqual(got[("contact", 9)], ("30000",))
        self.assertEqual(got[("resist", 12)], ("145",))  # not a default-variant row
        self.assertEqual(got[("defaultareacap", 10)], ("25.78",))  # capacitance has no ITF form

    def test_read_itf_skips_what_it_does_not_know(self):
        got = pex.read_itf("TECHNOLOGY = x\nDIELECTRIC d { THICKNESS=1 ER=3.9 }\nCONDUCTOR m { THICKNESS=0.3 }\n")
        self.assertEqual(got, {"CONDUCTOR m": {"THICKNESS": 0.3}})


@unittest.skipUnless(TOOLS["klayout"] and TOOLS["magic"], "needs sky130A and `nix develop .#check`")
class Sky130(unittest.TestCase):
    def test_the_roundtripped_tech_is_the_tech_and_magic_reads_a_translated_value(self):
        text = Path(MAGIC_TECH).read_text()
        rows = pex.read_magic(text)
        self.assertGreater(len(rows), 400)
        itf = pex.to_itf(rows, technology="sky130A")
        self.assertEqual(pex.write_magic(text, pex.from_itf(rows, itf)), text)  # unchanged by the round trip
        d = tempfile.mkdtemp(prefix="lr-pex-")
        gds = os.path.join(d, "w.gds")
        Path(d, "w.rb").write_text(f"""
l = RBA::Layout.new
l.dbu = 0.001
top = l.create_cell("w")
top.shapes(l.layer(68, 20)).insert(RBA::Box.new(0, 0, 5000, 140))
top.shapes(l.layer(68, 5)).insert(RBA::Text.new("a", RBA::Trans.new(100, 70)))
l.write({gds!r})
""")
        subprocess.run(["klayout", "-b", "-r", os.path.join(d, "w.rb")], check=True, capture_output=True)
        classes = {}
        for tag, itf_text in (("same", itf), ("slow", itf.replace("RPSQ=0.125", "RPSQ=0.5"))):
            tech_dir = os.path.join(d, tag, "magic")
            os.makedirs(tech_dir)
            shutil.copy(os.path.splitext(MAGIC_TECH)[0] + ".magicrc", tech_dir)
            tech = os.path.join(tech_dir, "sky130A.tech")
            Path(tech).write_text(pex.write_magic(text, pex.from_itf(rows, itf_text)))
            j = runs.job("magic", "pex", tech, layout=gds, top="w", workdir=os.path.join(d, tag, "run"))
            runs.run(j)
            self.assertTrue(runs.results(j).netlist, runs.results(j).log[-400:])
            ext = Path(j.cwd, "w.ext").read_text()
            classes[tag] = next(ln for ln in ext.splitlines() if ln.startswith("resistclasses")).split()[1:]
        self.assertEqual(len(classes["same"]), len(classes["slow"]))
        changed = [(a, b) for a, b in zip(classes["same"], classes["slow"]) if a != b]
        self.assertEqual(changed, [("125", "500")] * 2)  # metal1 and metal2's sheet resistance, mohm/sq: nothing else


if __name__ == "__main__":
    unittest.main()
