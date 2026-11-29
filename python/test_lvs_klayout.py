"""Real-cell LVS comparisons. Run inside the check shell after zig build py."""
import json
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

REPO = Path(__file__).resolve().parents[1]
IHP = Path(os.environ.get("IHP_PDK", "~/pdks/IHP-Open-PDK/ihp-sg13g2")).expanduser()
GF = Path(os.environ.get("PDK_ROOT", "~/.volare")).expanduser() / "gf180mcuD"
SETUP = Path(TECH, "netgen/sky130A_setup.tcl")
SKY_GDS = Path(HD, "gds/sky130_fd_sc_hd.gds")
SKY_REF = Path(HD, "spice/sky130_fd_sc_hd.spice")
CELLS = ("inv_1", "buf_1", "and2_1", "nand2_1", "nor2_1")

# Save just the tested cell and its dependencies. A mutant loses exactly one
# cut overlapping the gate material, as in test_runs.Lvs.test_missing_contact.
CELL_SCRIPT = """
import pya
from pathlib import Path
ly = pya.Layout()
ly.read(src)
if top == '*':
    Path(out).write_text('\\n'.join(sorted(c.name for c in ly.top_cells())))
else:
    cell = ly.cell(top)
    if cut:
        layer = lambda spec: ly.layer(*map(int, spec.split('/')))
        contacts = cell.shapes(layer(cut))
        if gate:
            poly = pya.Region(cell.begin_shapes_rec(layer(gate)))
            cut_shape = next(s for s in contacts.each()
                             if not poly.interacting(pya.Region(s.polygon)).is_empty())
        else:
            # GF inverter: the lower-right diffusion cut connects an NMOS terminal.
            cut_shape = max(contacts.each(), key=lambda s: (s.bbox().right, -s.bbox().bottom))
        contacts.erase(cut_shape)
    opt = pya.SaveLayoutOptions()
    opt.select_cell(cell.cell_index())
    ly.write(out, opt)
"""


@unittest.skipUnless(shutil.which("klayout"), "needs KLayout in the check shell")
class Verdicts(unittest.TestCase):
    def setUp(self):
        self.root = Path(self.enterContext(tempfile.TemporaryDirectory(prefix="lr-klvs-")))
        self.script = self.root / "cell.py"
        self.script.write_text(CELL_SCRIPT)

    def require_files(self, *paths):
        missing = [str(p) for p in paths if not Path(p).is_file()]
        if missing:
            self.skipTest("missing PDK input: " + ", ".join(missing))

    def cell(self, src, name, out, cut="", gate=""):
        args = dict(src=src, top=name, out=out, cut=cut, gate=gate)
        subprocess.run(["klayout", "-b", "-r", self.script,
                        *(a for k, v in args.items() for a in ("-rd", f"{k}={v}"))],
                       check=True, cwd=self.root)

    def write_deck(self, rules):
        self.assertTrue(rules.devices, "reader extracted no devices")
        self.assertTrue(rules.connects, "reader extracted no connections")
        text, report = lr.write("klayout", rules, stages=("lvs",))
        deck = self.root / "translated.lvs"
        deck.write_text(text)
        return deck, report

    def klvs(self, deck, layout, top, reference, work, native=False):
        extra = {"topcell": top, "target_netlist": work / "extracted.cir",
                 "log": work / "native.log"} if native else {}
        j = runs.job("klayout", "lvs", deck, layout=layout, top=top,
                     netlist=reference, workdir=work, extra=extra)
        runs.run(j)
        return runs.results(j)

    def verdict(self, name, original, written):
        print(f"{name}: native={original.clean} translated={written.clean}", file=sys.stderr)
        self.assertIsNotNone(original.clean, original.log[-2000:])
        self.assertIsNotNone(written.clean, written.log[-2000:])
        self.assertIs(written.clean, original.clean, str(written.mismatches[:8]))

    def round_trip(self, deck, prefix, library, cdl, cuts, gate, mutant):
        self.require_files(deck, library, cdl)
        cases = [prefix + n for n in CELLS]
        variants = [(n, False) for n in cases] + [(prefix + mutant, True)]
        # Keep each library subcircuit verbatim. These standard cells are leaves.
        ref_text = cdl.read_text()
        inputs = []
        for top, changed in variants:
            name = top + ("-cut" if changed else "")
            gds = self.root / (name + ".gds")
            self.cell(library, top, gds, cuts if changed else "", gate)
            ref = self.root / (top + ".cdl")
            sub = re.search(rf"^\.subckt[ \t]+{re.escape(top)}\s.*?^\.ends\b[^\n]*",
                            ref_text, re.I | re.M | re.S)
            self.assertIsNotNone(sub, top)
            ref.write_text(sub[0] + "\n")
            native = self.klvs(deck, gds, top, ref, self.root / name / "native", native=True)
            inputs.append((name, top, gds, ref, native))
        rules, _ = lr.read_file("klayout", deck, stages=("lvs",))
        translated, _ = self.write_deck(rules)
        for name, top, gds, ref, native in inputs:
            with self.subTest(cell=name):
                written = self.klvs(translated, gds, top, ref, self.root / name / "translated")
                self.verdict(name, native, written)
                self.assertIs(native.clean, not name.endswith("-cut"))

    def test_ihp(self):
        lib = Path(os.environ.get("IHP_STDCELL", IHP / "libs.ref/sg13g2_stdcell"))
        if not (lib / "gds/sg13g2_stdcell.gds").is_file() and "IHP_STDCELL" not in os.environ:
            # A sparse PDK checkout may contain only LEF. Nix can have the full
            # reference library from the same PDK installed alongside that checkout.
            cached = Path("/nix/store").glob("*-source/ihp-sg13g2/libs.ref/sg13g2_stdcell")
            lib = next((p for p in sorted(cached) if (p / "gds/sg13g2_stdcell.gds").is_file()), lib)
        self.round_trip(IHP / "libs.tech/klayout/tech/lvs/sg13g2.lvs", "sg13g2_",
                        lib / "gds/sg13g2_stdcell.gds", lib / "cdl/sg13g2_stdcell.cdl",
                        "6/0", "5/0", "nand2_1")

    def test_gf180(self):
        name = "gf180mcu_fd_sc_mcu7t5v0"
        lib = GF / "libs.ref" / name
        self.round_trip(GF / "libs.tech/klayout/lvs/gf180mcu.lvs", name + "__",
                        lib / f"gds/{name}.gds", lib / f"cdl/{name}.cdl",
                        "33/0", "", "inv_1")

    @unittest.skipUnless(shutil.which("magic") and shutil.which("netgen"), "needs Magic and Netgen")
    def test_sky130(self):
        self.require_files(MAGIC_TECH, SETUP, SKY_GDS, SKY_REF)
        names = lr.pdk("sky130A").layer_names()
        magic, _ = lr.read_file("magic", MAGIC_TECH, layer_names=names, stages=("lvs",))
        self.assertTrue(any(c.kind == "global" for c in magic.connects), "missing Magic substrate")
        netgen, _ = lr.read_file("netgen", SETUP, stages=("lvs",))
        written, _ = self.write_deck(magic._replace(compare=netgen.compare))
        listing = self.root / "cells.txt"
        self.cell(SKY_GDS, "*", listing)
        sample = [n for n in listing.read_text().splitlines()[::40] if n != INV][:10]
        self.assertEqual(len(sample), 10)
        library_cells = set(re.findall(r"^\.subckt\s+(\S+)", SKY_REF.read_text(), re.I | re.M))
        for name in [INV, INV + "-cut", *sample]:
            with self.subTest(cell=name):
                cell = INV if name.endswith("-cut") else name
                gds = self.root / (name + ".gds")
                self.cell(SKY_GDS, cell, gds, "66/44" if name.endswith("-cut") else "", "66/20")
                ext = runs.job("magic", "lvs", MAGIC_TECH, layout=gds, top=cell,
                               workdir=self.root / name / "magic")
                runs.run(ext)
                extracted = runs.results(ext)
                self.assertIsNotNone(extracted.netlist, extracted.log[-2000:])
                # OpenPDKs installs the ef additions as separate SPICE files.
                reference = SKY_REF if cell in library_cells else SKY_REF.with_name(cell + ".spice")
                self.assertTrue(reference.is_file(), reference)
                j = runs.job("netgen", "lvs", SETUP, layout=extracted.netlist, top=cell,
                             netlist=reference, workdir=self.root / name / "netgen")
                runs.run(j)
                native = runs.results(j)
                kl = self.klvs(written, gds, cell, reference, self.root / name / "klayout")
                if cell == "sky130_fd_sc_hd__fill_2":
                    # Both engines remove this physical-only cell before comparison.
                    self.assertIn(f"Circuit {cell} contains no devices.", native.log)
                    db = self.root / name / "klayout/report.lvsdb"
                    self.assertRegex(db.read_text(), r"(?m)^Z\(\s*\)\s*\Z")
                    self.assertEqual((native.clean, kl.clean), (None, None))
                    print(f"{name}: no circuits compared by either tool", file=sys.stderr)
                else:
                    self.verdict(name, native, kl)
                if cell == INV:
                    self.assertIs(kl.clean, name == INV)


if __name__ == "__main__":
    unittest.main()
