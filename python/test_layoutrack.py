"""Acceptance tests: how LayoutRack is meant to be used. The implementation is
done when these pass (plus the per-dialect tests the implementer adds).

Run: PYTHONPATH=python python3 -m unittest test_layoutrack -v   (from LayoutRack/,
inside `nix develop` for the core, `nix develop .#check` for the tool runs).
PDK: $PDK_ROOT must hold sky130A (volare: ~/.volare).
"""
import json
import os
import shutil
import sys
import tempfile
import unittest

sys.path.insert(0, os.path.dirname(__file__))
import layoutrack as lr  # noqa: E402

ROOT = os.path.expanduser(os.environ.get("PDK_ROOT", "~/.volare"))
TECH = os.path.join(ROOT, "sky130A", "libs.tech")
MAGIC = os.path.join(TECH, "magic", "sky130A.tech")
KLAYOUT_DRC = os.path.join(TECH, "klayout", "drc", "sky130A_mr.drc")
HAVE_PDK = os.path.isfile(MAGIC)
def _sky130_names():
    try:
        return lr.pdk("sky130A").layer_names()
    except FileNotFoundError:
        return None


LAYER_NAMES = _sky130_names()  # LayoutRack's own GDS layer-name table (Magic types are named after it)


@unittest.skipUnless(HAVE_PDK, "sky130A not installed under $PDK_ROOT")
@unittest.skipUnless(LAYER_NAMES, "sky130A not installed under $PDK_ROOT")
class ReadMagic(unittest.TestCase):
    """Magic's tech file is the richest open source of sky130 rules."""

    @classmethod
    def setUpClass(cls):
        cls.rules, cls.report = lr.read_file("magic", MAGIC, layer_names=LAYER_NAMES)

    def test_named_values(self):
        t = self.rules.table()
        self.assertEqual(t["met1.1"], 140)   # width *m1,rm1 140 "... (met1.1)"
        self.assertEqual(t["met1.2"], 140)
        self.assertEqual(t["poly.1a"], 150)
        self.assertEqual(t["li.1"], 170)

    def test_checks_are_typed(self):
        c = next(c for c in self.rules.checks if c.id == "met1.2")
        self.assertEqual((c.stage, c.kind), ("drc", "space"))
        self.assertTrue(c.options.get("touching_ok"))

    def test_lvs_side(self):
        self.assertTrue(any(x.via == "via" and {x.a, x.b} == {"met1", "met2"} for x in self.rules.connects))
        self.assertTrue(any(d.name == "sky130_fd_pr__nfet_01v8" for d in self.rules.devices))

    def test_nothing_silent(self):
        # Whatever was not understood is in the report, with a line number.
        for e in self.report:
            self.assertTrue(e.line > 0 or e.rule, str(e))


@unittest.skipUnless(HAVE_PDK, "sky130A not installed under $PDK_ROOT")
class WriteKlayout(unittest.TestCase):
    def test_translate_drc(self):
        text, report = lr.translate("magic", "klayout", open(MAGIC).read(), stages=("drc",))
        self.assertIn("met1.1", text)
        self.assertIn("met1.2", text)
        for e in report.errors:                      # every loss says who can, or which way it errs
            self.assertIn(e.code, ("unsupported", "permissive"))
            if e.code == "unsupported":
                self.assertIn("dialects that", e.message.lower())

    def test_the_cif_tile_operations_are_written(self):
        # nwell.8, diff/tap.21 (bridge), rpm.* (grow-min), hvi.5 (mask-hints) and tunm.8
        # (boundary) were left out of the full variant: docs/verification.md 18.
        text, report = lr.translate("magic", "klayout", open(MAGIC).read(), stages=("drc",),
                                    switches={"drc_variant": "full"})
        for rule in ("nwell.8", "diff/tap.21", "rpm.3 + rpm.7", "hvi.5", "tunm.8"):
            self.assertTrue(any(f"output(\"{rule}\"" in l for l in text.splitlines()), rule)
        self.assertIn("lr_bridge(", text)
        self.assertIn("lr_grow_min(", text)
        self.assertIn(".extents", text)
        unwritten = [e.rule for e in report if e.code == "unsupported"]
        for rule in ("nwell.8", "diff/tap.21", "hvi.5", "tunm.8"):
            self.assertNotIn(rule, unwritten)
        # each tile rule says how it differs from Magic: the abutment box per cell is permissive
        self.assertTrue(any(e.code == "permissive" and e.rule == "tunm.8" for e in report))
        self.assertTrue(any(e.code == "approximated" and e.rule == "rpm.3 + rpm.7" for e in report))

    def test_rules_json_is_lossless(self):
        rules, _ = lr.read_file("magic", MAGIC, layer_names=LAYER_NAMES)
        again, report = lr.read("rules", lr.write("rules", rules)[0])
        self.assertTrue(report.ok)
        self.assertEqual(again, rules)


@unittest.skipUnless(HAVE_PDK, "sky130A not installed under $PDK_ROOT")
class Values(unittest.TestCase):
    """What rla asks: the value of a rule by kind and layer, whatever the id."""
    def test_value(self):
        rules, _ = lr.read_file("magic", MAGIC, layer_names=LAYER_NAMES)
        self.assertEqual(rules.value("width", "met1"), 140)
        self.assertEqual(rules.value("space", "met1"), 140)
        self.assertIsNone(rules.value("width", "no_such_layer"))


class Capabilities(unittest.TestCase):
    def test_caps_and_why_not(self):
        caps = lr.caps("magic")
        self.assertIn("width", caps["write"]["checks"])
        self.assertIsNone(lr.why_not("klayout", "width"))
        self.assertIsInstance(lr.why_not("lef", "density"), str)  # tech LEF has no density windows


class Jobs(unittest.TestCase):
    def test_plan_is_data(self):
        d = tempfile.mkdtemp()
        j = lr.job("klayout", "drc", KLAYOUT_DRC, layout="inv.gds", top="inv", workdir=d)
        self.assertEqual(j.argv[0], "klayout")
        self.assertIn("report", j.outputs)
        self.assertTrue(all(isinstance(a, str) for a in j.argv))  # an argument list, never a shell string

    def test_compare(self):
        m = lr.Marker("met1.2", "met1", (0, 0, 100, 100))
        a = lr.Results("magic", "drc", False, (m,), (), None, "")
        b = lr.Results("klayout", "drc", False, (m,), (), None, "")
        self.assertTrue(lr.compare(a, b).agree)
        c = lr.Results("klayout", "drc", True, (), (), None, "")
        self.assertEqual(lr.compare(a, c).only_a, (m,))


@unittest.skipUnless(HAVE_PDK and shutil.which("klayout") and shutil.which("magic"), "needs `nix develop .#check`")
class Audit(unittest.TestCase):
    """The translation holds when both tools flag the same violations on the same layout."""

    def test_magic_vs_translated_klayout(self):
        # Fixture: python/fixtures/sky130_drc_cases.gds — one known-bad shape per rule tested
        # (met1 too narrow, met1 too close, poly too narrow, li too narrow), made by the implementer.
        gds = os.path.join(os.path.dirname(__file__), "fixtures", "sky130_drc_cases.gds")
        d = tempfile.mkdtemp()
        text, _ = lr.translate("magic", "klayout", open(MAGIC).read(), stages=("drc",))
        deck = os.path.join(d, "translated.drc")
        open(deck, "w").write(text)
        a = lr.job("magic", "drc", MAGIC, layout=gds, top="cases", workdir=os.path.join(d, "m"))
        b = lr.job("klayout", "drc", deck, layout=gds, top="cases", workdir=os.path.join(d, "k"))
        lr.run(a), lr.run(b)
        diff = lr.compare(lr.results(a), lr.results(b))
        self.assertTrue(diff.agree, f"only magic: {diff.only_a}\nonly klayout: {diff.only_b}")


if __name__ == "__main__":
    unittest.main()
