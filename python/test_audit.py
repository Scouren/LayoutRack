"""tools/mutate.py invariants and tools/audit.py's classifier.

Run: cd python && python3 -I test_audit.py -v
The generator test needs `nix develop .#check` (klayout) and sky130A under $PDK_ROOT (~/.volare).
"""
import collections
import json
import os
import shutil
import subprocess
import sys
import tempfile
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
sys.path.insert(0, os.path.join(HERE, "..", "tools"))
import audit  # noqa: E402
from layoutrack import runs  # noqa: E402

MUTATE = os.path.join(HERE, "..", "tools", "mutate.py")
HAVE = shutil.which("klayout") and os.path.isfile(audit.MAGIC_TECH)


def m(rule, x, w=100):
    return runs.Marker(rule, "", (x, 0, x + w, 100))


CASES = {"inv_1.control": {"batch": 0, "region": [-5000, -5000, 5000, 5000]},
         "inv_1.delete": {"batch": 0, "region": [20000, -5000, 30000, 5000]}}


class Classify(unittest.TestCase):
    def test_kinds(self):
        self.assertEqual(audit.classify([m("met1.2", 0)], [m("met1.2", 150)], True, True), "agree")  # within tolerance
        self.assertEqual(audit.classify([m("met1.2", 0)], [m("met1.2", 900)], True, True), "semantic")
        self.assertEqual(audit.classify([m("met1.2", 0)], [], True, True), "semantic")
        self.assertEqual(audit.classify([m("LU.2", 0)], [], True, False), "coverage")

    def test_many_to_one(self):  # Magic boxes per tile, KLayout one edge pair
        self.assertEqual(audit.classify([m("li.3", 0), m("li.3", 100)], [m("li.3", 0, 200)], True, True), "agree")

    def test_audit_rows(self):
        a = {0: [m("met1.2", 0), m("LU.2", 21000)]}
        b = {0: [m("m1.2", 0), m("licon.1", 21000)]}
        rows = audit.audit(CASES, a, b, {"met1.2", "LU.2", "licon.1"}, {"m1.2", "licon.1"}, {"m1.2": "met1.2"})
        self.assertEqual(rows, [("inv_1.control", "met1.2", 1, 1, "agree"),
                                ("inv_1.delete", "LU.2", 1, 0, "coverage"),
                                # an unmapped KLayout id never meets a Magic id spelled alike
                                ("inv_1.delete", "klayout:licon.1", 0, 1, "coverage")])

    def test_unattributed(self):
        rows = audit.audit(CASES, {0: [m("met1.2", 90000)]}, {0: []}, {"met1.2"}, set(), {})
        self.assertEqual(rows[0][0], "?")

    def test_baseline(self):
        rows = [("a.delete", "met1.2", 1, 0, "semantic"), ("a.split", "met1.2", 1, 0, "semantic"),
                ("a.split", "LU.2", 1, 0, "coverage")]
        self.assertEqual(audit.uncovered("native", rows, {("native", "met1.2", "delete", "semantic")}), rows[1:2])
        self.assertEqual(audit.uncovered("native", rows, {("native", "met1.2", "*", "semantic")}), [])
        self.assertEqual(audit.uncovered("translated", rows, {("native", "met1.2", "*", "semantic")}), rows[:2])

    def test_files(self):
        rows = [ln.rstrip("\n").split("\t") for ln in open(audit.ALIASES) if not ln.startswith("#")]
        self.assertTrue(all(len(r) == 3 and r[2] for r in rows))
        self.assertEqual(len({r[1] for r in rows}), len(rows), "a KLayout id maps to one Magic id")
        for r in (ln.rstrip("\n").split("\t") for ln in open(audit.BASELINE) if not ln.startswith("#")):
            self.assertEqual(len(r), 6, r)
            self.assertIn(r[0], ("native", "translated"))
            self.assertIn(r[3], ("semantic", "coverage"))


@unittest.skipUnless(HAVE, "needs klayout (`nix develop .#check`) and sky130A")
class Mutate(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.d = tempfile.mkdtemp(prefix="lr-mutate-")
        cls.p = subprocess.run(["klayout", "-b", "-r", MUTATE, "-rd", f"out={cls.d}", "-rd", "step=100",
                                "-rd", "seed=3", "-rd", "batch=12"], capture_output=True, text=True)
        cls.cases = json.load(open(os.path.join(cls.d, "cases.json"))) if cls.p.returncode == 0 else {}

    def test_runs_with_every_assertion(self):  # mutate.py asserts each mutant differs from its control
        self.assertEqual(self.p.returncode, 0, self.p.stdout + self.p.stderr)

    def test_every_kind_and_a_control_per_cell(self):
        per = collections.defaultdict(set)
        for c in self.cases.values():
            per[c["cell"]].add(c["kind"])
        self.assertGreaterEqual(len(per), 4)
        for kinds in per.values():
            self.assertIn("control", kinds)
        self.assertEqual(set().union(*per.values()), {"control", *audit_kinds()})

    def test_regions_apart(self):  # each region is the cell's box grown 5 um; cells are >= 20 um apart
        for i, (a, ca) in enumerate(self.cases.items()):
            for b, cb in list(self.cases.items())[i + 1:]:
                if ca["batch"] != cb["batch"]:
                    continue
                ra, rb = ca["region"], cb["region"]
                gap = max(rb[0] - ra[2], ra[0] - rb[2], rb[1] - ra[3], ra[1] - rb[3])
                self.assertGreaterEqual(gap, 10_000, (a, b))

    def test_deltas(self):
        for k, c in self.cases.items():
            if c["kind"] in ("edge+1", "edge-1"):
                self.assertEqual(c["delta"], 5 if c["kind"] == "edge+1" else -5, k)
            if c["kind"].startswith("edge"):
                self.assertEqual(c["delta"] > 0, c["kind"][4] == "+", k)
                self.assertEqual(c["delta"] % 5, 0, k)
            if c["kind"] == "control":
                self.assertEqual((c["layer"], c["shape"], c["delta"]), ("", "", 0), k)

    def test_batches_written(self):
        for n in {c["batch"] for c in self.cases.values()}:
            self.assertTrue(os.path.isfile(os.path.join(self.d, f"batch_{n:02d}.gds")))


def audit_kinds():
    text = open(MUTATE).read()
    return set(eval(text[text.index("KINDS = ") + 8:].split("\n")[0]))  # the list literal


if __name__ == "__main__":
    unittest.main()
