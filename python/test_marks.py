"""layoutrack.marks, layoutrack.extract and the klayout view / magic pex plans.

Run: cd python && python3 -I -m unittest test_marks -v   (no PDK or tool needed)
"""
import math
import os
import struct
import sys
import tempfile
import unittest
import xml.etree.ElementTree as ET
from pathlib import Path

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from layoutrack import extract, marks, runs  # noqa: E402


def real8(x: float) -> bytes:
    if x == 0:
        return bytes(8)
    exp = math.ceil(math.log(abs(x), 16) + 1e-12) if abs(x) < 1 else math.floor(math.log(abs(x), 16)) + 1
    mant = round(abs(x) / 16.0 ** exp * (1 << 56))
    return bytes([exp + 64]) + mant.to_bytes(7, "big")


def rec(kind: int, body: bytes = b"") -> bytes:
    if len(body) % 2:
        body += b"\0"
    return struct.pack(">HH", 4 + len(body), kind) + body


def gds(top: str, texts: list[tuple[str, int, int]]) -> bytes:
    """A stream with one structure `top` holding a TEXT per (string, x, y) in 1 nm units."""
    out = rec(0x0002, struct.pack(">h", 3)) + rec(0x0102, bytes(24)) + rec(0x0206, b"lib")
    out += rec(0x0305, real8(1e-3) + real8(1e-9)) + rec(0x0502, bytes(24)) + rec(0x0606, top.encode())
    for text, x, y in texts:
        out += rec(0x0C00) + rec(0x0D02, struct.pack(">h", 68)) + rec(0x1602, struct.pack(">h", 5))
        out += rec(0x1003, struct.pack(">ii", x, y)) + rec(0x1906, text.encode()) + rec(0x1100)
    return out + rec(0x0700) + rec(0x0400)


class Marks(unittest.TestCase):
    def setUp(self):
        self.d = tempfile.mkdtemp(prefix="lr-marks-")
        self.gds = os.path.join(self.d, "t.gds")
        Path(self.gds).write_bytes(gds("t", [("OUT", 1000, 2000), ("vdd", 0, 0), ("out", 5000, 0)]))

    def test_labels_in_nm(self):
        got = marks.gds_labels(self.gds, "t")
        self.assertEqual([tuple(x) for x in got],
                         [("OUT", 68, 1000, 2000), ("vdd", 68, 0, 0), ("out", 68, 5000, 0)])
        self.assertEqual(marks.gds_labels(self.gds, "other"), [])

    def test_not_a_gds(self):
        Path(self.gds).write_bytes(b"\x00\x01\x02")
        with self.assertRaises(ValueError):
            marks.gds_labels(self.gds, "t")

    def test_mark_nets_writes_a_box_per_label(self):
        path = os.path.join(self.d, "probe.lyrdb")
        self.assertEqual(marks.mark_nets(self.gds, "t", ["out"], path), 2)
        root = ET.parse(path).getroot()
        self.assertEqual(root.findtext("top-cell"), "t")
        values = [v.text for v in root.iter("value")]
        self.assertEqual(values, ["box: (0.75,1.75;1.25,2.25)", "box: (4.75,-0.25;5.25,0.25)"])
        self.assertEqual([c.findtext("name") for c in root.find("categories")], ["net out"])

    def test_inverted_box_is_refused(self):
        with self.assertRaises(ValueError):
            marks.write_lyrdb(os.path.join(self.d, "x.lyrdb"), "t", [("c", (5, 0, 0, 0))])


class Plans(unittest.TestCase):
    def test_klayout_view_is_a_command_and_nothing_to_read(self):
        d = tempfile.mkdtemp(prefix="lr-view-")
        j = runs.job("klayout", "view", "", layout="a.gds", top="a", workdir=d,
                     extra={"lyp": "k.lyp", "markers": "m.lyrdb"})
        self.assertEqual(j.argv[:3], ("klayout", "-e", os.path.abspath("a.gds")))
        self.assertEqual(j.argv[3:], ("-l", os.path.abspath("k.lyp"), "-m", os.path.abspath("m.lyrdb")))
        self.assertEqual(j.outputs, {})
        bare = runs.job("klayout", "view", "", layout="a.gds", top="a", workdir=d)
        self.assertEqual(bare.argv, ("klayout", "-e", os.path.abspath("a.gds")))
        with self.assertRaisesRegex(ValueError, "unknown extra"):
            runs.job("klayout", "view", "", layout="a.gds", top="a", workdir=d, extra={"x": 1})

    def test_magic_pex_plans_rc_and_capacitance_only(self):
        d = tempfile.mkdtemp(prefix="lr-pex-")
        rc = runs.job("magic", "pex", "/nonexistent/x.tech", layout="a.gds", top="a", workdir=d)
        co = runs.job("magic", "pex", "/nonexistent/x.tech", layout="a.gds", top="a", workdir=d,
                      extra={"conly": True})
        self.assertTrue(rc.outputs["netlist"].endswith("a.pex.spice"))
        self.assertTrue(co.outputs["netlist"].endswith("a.conly.spice"))
        self.assertEqual((rc.env["LR_CONLY"], co.env["LR_CONLY"]), ("", "1"))
        self.assertIn("extresist all", Path(rc.inputs["script"]).read_text())
        self.assertRaisesRegex(ValueError, "unknown extra",
                               runs.job, "magic", "pex", "/x.tech", layout="a.gds", top="a", workdir=d,
                               extra={"style": "x", "bad": 1})

    def test_results_of_a_pex_names_the_netlist(self):
        d = tempfile.mkdtemp(prefix="lr-pexr-")
        j = runs.job("magic", "pex", "/nonexistent/x.tech", layout="a.gds", top="a", workdir=d)
        Path(j.outputs["netlist"]).write_text("C0 a b 1f\n")
        Path(j.outputs["log"]).write_text("#exit 0\n")
        r = runs.results(j)
        self.assertEqual(r.netlist, j.outputs["netlist"])
        self.assertIn("extract.caps", r.log)


class ResultFiles(unittest.TestCase):
    R = runs.Results("klayout", "drc", False, (runs.Marker("m1.1", "", (0, 10, 130, 20), "w"),),
                     ("Cell x disconnected node: A", "Final result: failed"), None, "")

    def test_result_json(self):
        doc = runs.result_json(self.R, stamp="t")
        self.assertEqual(doc, {"clean": False, "markers": [{"rule": "m1.1", "box_nm": [0, 10, 130, 20]}],
                               "mismatches": list(self.R.mismatches), "opens": ["Cell x disconnected node: A"],
                               "stamp": "t"})
        self.assertRegex(runs.result_json(self.R)["stamp"], r"^\d{4}-\d\d-\d\dT")
        d = tempfile.mkdtemp(prefix="lr-res-")
        runs.write_result(self.R._replace(clean=None), os.path.join(d, "result.json"), stamp="t")
        import json
        self.assertIsNone(json.loads(Path(d, "result.json").read_text())["clean"])

    def test_results_lyrdb(self):
        path = os.path.join(tempfile.mkdtemp(prefix="lr-res-"), "r.lyrdb")
        self.assertEqual(marks.results_lyrdb(self.R, "t", path), 1)
        self.assertEqual([v.text for v in ET.parse(path).getroot().iter("value")], ["box: (0,0.01;0.13,0.02)"])


class Caps(unittest.TestCase):
    NET = """* header
C0 a b 2f
C1 a gnd 3f $ trailing
+ extra
C2 b VSUB! c=1.5f
c3 x y 1e-15
R1 a b 100
"""

    def test_cards_counted_and_summed(self):
        got = extract.caps(self.NET)
        self.assertEqual((got["coupling"], got["ground"]), (2, 2))
        self.assertAlmostEqual(got["coupling_f"], 3e-15)
        self.assertAlmostEqual(got["ground_f"], 4.5e-15)

    def test_magic_unlabelled_substrate_is_ground(self):
        got = extract.caps("C0 a b 2f\nC1 a w_0_0# 3f\nC2 b w_-10_20# 3f\n")
        self.assertEqual((got["coupling"], got["ground"]), (1, 2))

    def test_suffixes(self):
        self.assertAlmostEqual(extract.spice_number("2meg"), 2e6)
        self.assertAlmostEqual(extract.spice_number("10u"), 1e-5)
        self.assertIsNone(extract.spice_number("abc"))


if __name__ == "__main__":
    unittest.main()
