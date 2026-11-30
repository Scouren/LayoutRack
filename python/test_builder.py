"""The Python builder (`lr.Deck`) and `lr.to_python` (PLAN 4.6).

Run: cd python && nix develop .. -c python3 -I test_builder.py -v   (after `nix develop -c zig build py`).
"""
import json
import os
import subprocess
import sys
import tempfile
import unittest
from unittest import mock

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import layoutrack as lr  # noqa: E402
from layoutrack import builder  # noqa: E402

ROOT = os.path.expanduser(os.environ.get("PDK_ROOT", "~/.volare"))
MAGIC = os.path.join(ROOT, "sky130A", "libs.tech", "magic", "sky130A.tech")
RC = os.path.join(ROOT, "sky130A", "libs.tech", "magic", "sky130A.magicrc")
def _sky130_names():
    try:
        return lr.pdk("sky130A").layer_names()
    except FileNotFoundError:
        return None


LAYER_NAMES = _sky130_names()  # LayoutRack's own GDS layer-name table (Magic types are named after it)
V = json.loads(lr._core.vocabulary())
def text(path):
    with open(path, encoding="utf-8") as f:
        return f.read()


SAMPLE_KEY = {"count": "1..2"}  # keys whose text has a form of its own
SAMPLE = {"length": "0.1", "area": "0.01", "int": 3, "flag": True, "name": "met1"}


class Vocabulary(unittest.TestCase):
    def test_every_op_key_and_word_round_trips(self):
        d = lr.Deck("v")
        a, b = d.input(1, 0, "a"), d.input(2, 0, "b")
        expect = {}  # layer name or check id -> the expr it must hold
        done = set()
        for op, info in V["ops"].items():
            lo = max(info["inputs"][0], 2 if op in ("and", "or") else 0)  # one-input and/or is its input
            ins = (a, b)[:lo]
            names = [x.tree for x in ins]
            pos = [SAMPLE[info["options"][k]] for k in info["positional"]]
            keys = sorted(builder._keys(op) - set(info["positional"]))
            if op in ("ref", "opaque"):
                keys = []  # a bare name in the JSON; source text, built below
            sample = lambda k: (V["words"].get(k) or [SAMPLE_KEY.get(k, SAMPLE[info["options"][k]])])[0]
            req = {k: sample(k) for k in info["required"] if k not in info["positional"]}
            for key in keys:
                typ = info["options"][key]
                for i, v in enumerate(V["words"].get(key) or [SAMPLE_KEY.get(key, SAMPLE[typ])]):
                    tag = f"{op}.{key}.{i}"
                    kw = {**req, key: v}  # the options the op requires, and the one under test
                    if info["check"]:
                        getattr(d, op)(*ins, id=tag, **kw)
                    elif lo == 0:  # a source: its positional values, then the option
                        getattr(d, builder._RENAMED.get(op, op))(*pos, **kw).named(tag)
                    else:
                        getattr(ins[0], op)(*ins[1:], **kw).named(tag)
                    expect[tag] = [op, *names, *pos, kw]
                    done.add((op, key, v))
            done.add((op, None, None))
        # The ops whose positional values are their whole form.
        d.ref("a").named("ref"), d.unsupported("CORELI").named("unsupported")
        d.code("T", "magic", a, file="f.lyp", line=3).named("opaque")
        expect.update(ref="a", unsupported=["unsupported", "CORELI"],
                      opaque=["opaque", "a", {"what": "T", "language": "magic", "file": "f.lyp", "line": 3}])
        d.input(68, 20).named("gds")
        expect["gds"] = ["gds", 68, 20]

        r = d.rules()
        got = {l.name: l.expr for l in r.layers} | {c.id: c.expr for c in r.checks}
        for tag, tree in expect.items():
            self.assertEqual(got[tag], tree, tag)
        again, report = lr.read("rules", lr.write("rules", r)[0])
        self.assertTrue(report.ok, report)
        self.assertEqual(again, r)
        ns = {}
        exec(r.python(), ns)  # and every row has a call that to_python writes
        self.assertEqual(ns["d"].rules(), r)
        self.assertEqual({op for op, _, _ in done}, set(V["ops"]))
        words = sum(len(w) for w in V["words"].values())
        print(f"\nvocabulary: {len(V['ops'])} ops ({sum(i['check'] for i in V['ops'].values())} check kinds), "
              f"{len({k for _, k, _ in done if k})} option keys, {words} words; "
              f"{len(expect)} rows built and round-tripped", file=sys.stderr)

    def test_positional_values_and_nm(self):
        d = lr.Deck("p", grid="0.005")
        m = d.input(68, 20, "met1")
        d.width(m, "0.14", id="w1")
        d.width(m, 140, id="w2")
        m.with_area("lt", "0.083").named("small")
        m.size("0.1", "0.1", "square").named("big")
        d.area(m, 83000, id="a1")
        r = d.rules()
        self.assertEqual(r.dbu_nm, 5)
        self.assertEqual(r.checks[0].expr, r.checks[1].expr)
        self.assertEqual(r.checks[0].value, 140)
        self.assertEqual(r.checks[2].expr, ["area", "met1", {"value": "0.083"}])
        self.assertEqual(r.layers[1].expr, ["with_area", "met1", {"value": "0.083", "cmp": "lt"}])
        self.assertEqual(r.layers[2].expr, ["size", "met1", {"dx": "0.1", "dy": "0.1", "corner": "square"}])
        self.assertEqual(r.checks[0].options, {})  # options left out stay unset

    def test_plan_example(self):
        d = lr.Deck("sky130", grid="0.005")
        met1, via, met2 = d.input(68, 20, "met1"), d.input(68, 44, "via"), d.input(69, 20, "met2")
        wide = (met1 & met1.size(dx="-1.5", dy="-1.5").size(dx="1.5", dy="1.5")).named("met1_wide")
        d.width(met1, "0.14", id="met1.1", message="Metal1 width < 0.14")
        d.space(met1, "0.14", id="met1.2", metric="euclidean", touching_ok=True)
        d.enclose(via, met1, "0.055", id="via.4a")
        d.connect(met1, met2, via=via)
        d.device("sky130_fd_pr__nfet_01v8", met1, terminals={"g": met2}, params={"w": "width(met1)"})
        with d.switch("drc_variant", "full"):
            d.space(wide, met1, "0.28", id="met1.3b")
        r = d.rules()
        self.assertEqual(r.switches, ({"name": "drc_variant", "values": ("full",), "default": "full"},))
        self.assertEqual(r.checks[-1].condition, (("drc_variant", ("full",)),))
        self.assertEqual(r.checks[0].condition, ())
        self.assertEqual(r.connects, (lr.Connect("met1", "met2", "via"),))
        self.assertEqual(r.devices[0].terminals, {"g": "met2"})
        # And back: the script rebuilds the same rules.
        ns = {}
        exec(r.python(), ns)
        self.assertEqual(ns["d"].rules(), r)


class ClosedVocabulary(unittest.TestCase):
    def setUp(self):
        self.d = lr.Deck("c")
        self.m = self.d.input(68, 20, "met1")

    def test_unknown_keyword(self):
        valid = sorted(builder._keys("width") | {"id", "message", "stage", "source"})
        with self.assertRaises(TypeError) as e:
            self.d.width(self.m, "0.1", id="x", bogus=1)
        self.assertEqual(str(e.exception), f"width has no 'bogus'; it has: {', '.join(valid)}")
        with self.assertRaisesRegex(TypeError, r"^size has no 'bogus'; it has: corner, dx, dy$"):
            self.m.size(bogus=1)

    def test_required_and_allowed_options(self):
        with self.assertRaisesRegex(TypeError, r"^with_holes needs cmp"):
            self.m.with_holes(value=1)
        with self.assertRaisesRegex(TypeError, r"^width needs value"):
            self.d.width(self.m, id="x")
        with self.assertRaisesRegex(TypeError, r"^merge has no 'count'; it has: min_count$"):
            self.m.merge(count=(1, 2))
        self.m.interacting(self.m, count=(2, None)).named("many")
        self.m.interacting(self.m, count="1..3").named("few")
        with self.assertRaisesRegex(TypeError, "count is"):
            self.m.interacting(self.m, count="3..1")

    def test_code_keeps_its_dialect(self):
        self.d.code("x = 1", "klayout", self.m, file="a.drc", line=7).named("src")
        r = self.d.rules()
        self.assertEqual(r.layers[-1].expr,
                         ["opaque", "met1", {"what": "x = 1", "language": "klayout", "file": "a.drc", "line": 7}])
        ns = {}
        exec(r.python("rules"), ns)
        self.assertEqual(ns["d"].rules(), r)

    def test_float(self):
        with self.assertRaisesRegex(TypeError, "floats are inexact"):
            self.d.width(self.m, 0.14, id="x")
        with self.assertRaisesRegex(TypeError, "floats are inexact"):
            self.m.size(dx=0.1)
        with self.assertRaisesRegex(TypeError, "floats are inexact"):
            lr.Deck("f", dbu_nm=0.5)

    def test_unknown_op_or_kind(self):
        with self.assertRaisesRegex(AttributeError, r"no 'spacing'.*Check kinds: angle, antenna, area, .*edge_rule"):
            self.d.spacing
        with self.assertRaisesRegex(AttributeError, r"no op 'sized'; it has: .*size"):
            self.m.sized
        with self.assertRaisesRegex(ValueError, "metric is one of euclidean"):
            self.d.width(self.m, "0.1", id="x", metric="manhattan")

    def test_shape_of_a_call(self):
        with self.assertRaisesRegex(TypeError, "width needs id="):
            self.d.width(self.m, "0.1")
        with self.assertRaisesRegex(TypeError, "enclose takes 2 layers, got 1"):
            self.d.enclose(self.m, "0.1", id="x")
        with self.assertRaisesRegex(TypeError, "unnamed|no name"):
            self.d.connect(self.m.holes(), self.m)
        with self.assertRaisesRegex(ValueError, "already"):
            self.m.named("met1")


class Writing(unittest.TestCase):
    def setUp(self):
        self.d = lr.Deck("w")
        m = self.d.input(68, 20, "met1")
        self.d.width(m, "0.14", id="met1.1")
        (m & self.d.code("CORELI", "magic")).named("odd")
        self.d.width(self.d.ref("odd"), "0.2", id="odd.1")

    def test_rules(self):
        self.assertEqual(self.d.deck("rules"), lr.write("rules", self.d.rules())[0])
        self.assertTrue(self.d.deck("rules").report.ok)

    def test_strict(self):
        bad = lr.Report([lr.Entry("error", "unsupported", "odd.1", 0, "no form here")])
        with mock.patch.object(lr, "write", return_value=("text", bad)):
            with self.assertRaisesRegex(lr.Unsupported, "no form here"):
                self.d.deck("klayout")
            out = self.d.deck("klayout", strict=False)
        self.assertEqual((out, out.report), ("text", bad))

    def test_other_dialects(self):
        for dialect in ("klayout", "magic", "svrf"):
            with self.subTest(dialect):
                try:
                    out = self.d.deck(dialect, strict=False)
                except NotImplementedError as e:
                    self.skipTest(f"writing {dialect} is not implemented yet ({e})")
                self.assertEqual(out, lr.write(dialect, self.d.rules())[0])
                with self.assertRaises(lr.Unsupported):  # `unsupported` CORELI has no form anywhere
                    self.d.deck(dialect)


@unittest.skipUnless(os.path.isfile(MAGIC), "sky130A not installed under $PDK_ROOT")
@unittest.skipUnless(LAYER_NAMES, "sky130A not installed under $PDK_ROOT")
class ToPython(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.rules, cls.report = lr.read_file("magic", MAGIC, layer_names=LAYER_NAMES)
        # `read` of the text takes the rc script `read_file` finds beside the tech file.
        cls.script = lr.to_python(text(MAGIC), "magic", path=MAGIC, layer_names=LAYER_NAMES, rc=text(RC))

    def test_round_trip(self):
        ns = {}
        exec(self.script, ns)
        self.assertEqual(ns["d"].rules(), self.rules)
        self.assertEqual(self.script.report, self.report)
        print(f"\nsky130A.tech: {len(self.script.splitlines())} lines, "
              f"{self.script.count('d.code(')} d.code", file=sys.stderr)

    def test_deterministic(self):
        again = lr.to_python(text(MAGIC), "magic", path=MAGIC, layer_names=LAYER_NAMES, rc=text(RC))
        self.assertEqual(again, self.script)
        ns1, ns2 = {}, {}
        exec(self.script, ns1)
        exec(self.script, ns2)
        self.assertEqual(ns1["d"].rules(), ns2["d"].rules())
        self.assertEqual(ns1["d"].rules().python("magic"), self.script)

    def test_command_line(self):
        with tempfile.NamedTemporaryFile("w", suffix=".json", delete=False) as f:
            json.dump(LAYER_NAMES, f)
        try:
            run = subprocess.run([sys.executable, "-m", "layoutrack", "--from", "magic", MAGIC,
                                  "--layer-names", f.name], cwd=HERE, capture_output=True, text=True)
        finally:
            os.unlink(f.name)
        self.assertEqual(run.stdout, self.script)
        self.assertEqual(run.returncode, 1 if self.report.errors else 0, run.stderr[-2000:])
        bad = subprocess.run([sys.executable, "-m", "layoutrack", "--from", "magic", "/nonexistent.tech"],
                             cwd=HERE, capture_output=True, text=True)
        self.assertEqual(bad.returncode, 2, bad.stderr)


if __name__ == "__main__":
    unittest.main()
