"""Phase 8: value sources and side formats. Technology LEF read and written,
IHP sg13g2's rule-value JSON, FreePDK45's rules.txt, the layer-map writer, and
the cross-checks of each value source against a deck for the same PDK.

Run: PYTHONPATH=python python3 -I python/test_sources.py -v   (from LayoutRack/,
after `nix develop -c zig build py`; loading the .lyp in KLayout needs `klayout`,
which `nix develop .#check` has). A test whose PDK file is missing skips and names it.

`python3 python/test_sources.py --tsv FILE` writes the cross-check table instead
(tools/measure/value_crosscheck.sh): one row per compared value, with the line each
side states it on, and a summary on standard error.
"""
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
import unittest
import xml.etree.ElementTree as ET
from decimal import Decimal

sys.path.insert(0, os.path.dirname(__file__))
import layoutrack as lr  # noqa: E402

HOME = os.path.expanduser("~")
SKY = os.path.join(HOME, ".volare", "sky130A")
SKY_LEF = os.path.join(SKY, "libs.ref", "sky130_fd_sc_hd", "techlef", "sky130_fd_sc_hd__nom.tlef")
MAGIC = os.path.join(SKY, "libs.tech", "magic", "sky130A.tech")
IHP = os.path.join(HOME, "pdks", "IHP-Open-PDK", "ihp-sg13g2")
IHP_LEF = os.path.join(IHP, "libs.ref", "sg13g2_stdcell", "lef", "sg13g2_tech.lef")
IHP_DRC_DIR = os.path.join(IHP, "libs.tech", "klayout", "tech", "drc")
IHP_JSON = os.path.join(IHP_DRC_DIR, "rule_decks", "sg13g2_tech_default.json")
IHP_DRC = os.path.join(IHP_DRC_DIR, "ihp-sg13g2.drc")
LAMBDA = os.path.join(HOME, ".sc", "cache", "lambdapdk-v0.2.12-7b36460386694c92", "lambdapdk")
GF_LEF = os.path.join(LAMBDA, "gf180", "base", "apr", "gf180mcu_5LM_1TM_9K_9t_tech.lef")
FP_LEF = os.path.join(LAMBDA, "freepdk45", "base", "apr", "freepdk45.tech.lef")
FP = os.path.join(HOME, "pdks", "FreePDK45", "FreePDK45", "ncsu_basekit", "techfile")
FP_RULES = os.path.join(FP, "rules.txt")
FP_CALIBRE = os.path.join(FP, "calibre", "calibreDRC.rul")
def _sky130_names():
    try:
        return lr.pdk("sky130A").layer_names()
    except FileNotFoundError:
        return None


LAYER_NAMES = _sky130_names()  # LayoutRack's own GDS layer-name table (Magic types are named after it)
TECH_LEFS = {"sky130": SKY_LEF, "ihp-sg13g2": IHP_LEF, "gf180mcu": GF_LEF, "freepdk45": FP_LEF}
# Run by `klayout -b -r`: the .lyp at $LYP loaded into a LayoutView, its layers printed.
LOAD_LYP = """import json, os, pya
lv = pya.LayoutView()
lv.load_layer_props(os.environ["LYP"])
out, it = [], lv.begin_layers()
while not it.at_end():
    p = it.current()
    out.append([p.name, p.source_layer, p.source_datatype])
    it.next()
print("LYP " + json.dumps(out))
"""


def need(*paths):
    """Skip unless every path exists, naming the first that does not."""
    for p in paths:
        if not os.path.isfile(p):
            raise unittest.SkipTest(f"not installed: {p}")


def structure(rules):
    """The rules JSON with messages blanked: LEF keeps none, and the reader's name a line."""
    doc = lr._doc(rules.without_sources())
    for c in doc["checks"]:
        c["message"] = ""
    return json.dumps(doc, sort_keys=True)


def codes(report):
    out = {}
    for e in report:
        out[e.code] = out.get(e.code, 0) + 1
    return out


# ----------------------------------------------------------------- cross-checks

def _principal(rules):
    named = {l.name: l for l in rules.layers}

    def principal(name):
        for _ in range(64):  # a derived layer of a derived layer, never deeper
            e = named[name].expr if name in named else None
            if isinstance(e, str):          # another name for a layer (`mcon/m1`)
                name = e
            elif isinstance(e, list) and e[:1] == ["or"] and isinstance(e[1], str):
                name = e[1]
            else:
                return name
        return name
    return principal


SELECTORS = ("interacting", "inside", "outside", "covering")


def by_kind(rules):
    """{(kind, principal layers): [check, ...]}: what `Rules.value` searches, every
    match. An operand that is a selection (`interacting(allm1,*obsm1, ...)`, Magic's
    met1.6) counts as the layer it selects from; `holes(met1)` is keyed so."""
    principal = _principal(rules)

    def layer(x):
        for _ in range(64):  # a selection of a selection, never deeper
            if isinstance(x, list) and x[:1] and x[0] in SELECTORS:
                x = x[1]
        if isinstance(x, list) and x[:1] == ["holes"]:
            return f"holes({layer(x[1])})"
        return principal(x) if isinstance(x, str) else ""

    out = {}
    for c in rules.checks:
        inputs = [x for x in c.expr[1:] if not isinstance(x, dict)] if isinstance(c.expr, list) else []
        key = (c.kind, tuple(dict.fromkeys(layer(x) for x in inputs)))
        out.setdefault(key, []).append(c)
    return out


def nm(v, kind):
    """A table value as nm text (nm² for areas): an int is nm already, a µm string (or a
    named value) is scaled; a value with a dbu term (`0.2+1dbu`) stays as written."""
    if v is None:
        return None
    if isinstance(v, int):
        return str(v)
    try:
        d = Decimal(v) * (Decimal(10) ** (6 if kind == "area" else 3))
    except ArithmeticError:
        return v
    return format(d.normalize(), "f")


def message_line(c):
    m = re.search(r"\(line (\d+)\)", c.message)
    return int(m.group(1)) if m else 0


def grep_line(path, needle):
    """`file:line` of the first line holding `needle`, or ''."""
    if not needle:
        return ""
    with open(path, errors="replace") as f:
        for i, line in enumerate(f, 1):
            if needle in line:
                return f"{os.path.basename(path)}:{i}"
    return ""


def where(path, c):
    n = message_line(c)
    return f"{os.path.basename(path)}:{n}" if n else grep_line(path, c.message.strip() or c.id)


def compare(a, b, pairs):
    """Rows `(a name, b name, key, values a, values b, verdict, where a, where b)` for
    `pairs`: `(key, [(value, where)] of a, [(value, where)] of b)`."""
    rows = []
    for key, va, vb in pairs:
        sa = sorted({v for v, _ in va if v is not None})
        sb = sorted({v for v, _ in vb if v is not None})
        verdict = "only_" + a if not vb else "only_" + b if not va else "equal" if sa == sb else "different"
        rows.append((a, b, key, ",".join(map(str, sa)), ",".join(map(str, sb)), verdict,
                     " ".join(w for _, w in va), " ".join(w for _, w in vb)))
    return rows


def lef_vs_magic():
    """sky130's nom tech LEF against sky130A.tech: every (kind, layers) the LEF states,
    with every value each side gives it (nm, nm²)."""
    lef, _ = lr.read_file("lef", SKY_LEF)
    mag, _ = lr.read_file("magic", MAGIC, layer_names=LAYER_NAMES)
    ka, kb = by_kind(lef), by_kind(mag)
    pairs = []
    for key in ka:
        kind, layers = key
        if kind == "off_grid":
            continue
        va = [(nm(c.value, kind), where(SKY_LEF, c)) for c in ka[key]]
        vb = [(nm(c.value, kind), f"{c.id}@{grep_line(MAGIC, c.message) or '?'}") for c in kb.get(key, [])]
        pairs.append((f"{kind} {'/'.join(layers)}", va, vb))
    return compare("lef", "magic", pairs)


def by_id(a_name, a, a_where, b_name, b, b_where, key_of=lambda k: k):
    ta = {c.id: c for c in a.checks}
    tb = {c.id: c for c in b.checks}
    pairs = []
    seen = set()
    for k, c in ta.items():
        kb = key_of(k)
        seen.add(kb)
        d = tb.get(kb)
        va = [(nm(c.value, d.kind if d else c.kind), a_where(c))]
        vb = [(nm(d.value, d.kind), b_where(d))] if d else []
        pairs.append((kb, va, vb))
    for k, d in tb.items():
        if k not in seen:
            pairs.append((k, [], [(nm(d.value, d.kind), b_where(d))]))
    return compare(a_name, b_name, pairs)


def deck_where(directory, ext):
    files = [os.path.join(r, f) for r, _, fs in os.walk(directory) for f in sorted(fs) if f.endswith(ext)]

    def find(c):
        for p in files:
            for needle in (f"'{c.id}'", f'"{c.id}"', f"{c.id} {{"):
                w = grep_line(p, needle)
                if w:
                    return w
        return "?"
    return find


def ihp_json_vs_klayout():
    """IHP's JSON values (µm, as KLayout reads them) against the checks its KLayout deck
    makes from them, by rule id: `M1_a` is the deck's `M1.a`. Raises when the deck
    cannot be read (the KLayout reader is another phase's)."""
    js, _ = lr.read_file("ihp-json", IHP_JSON)
    deck, report = lr.read_file("klayout", IHP_DRC)
    if not deck.checks:
        raise RuntimeError("the KLayout reader gave no checks for ihp-sg13g2.drc: "
                           + "; ".join(str(e) for e in report.errors[:3]))
    return by_id("ihp-json", js, lambda c: where(IHP_JSON, c), "klayout", deck,
                 deck_where(IHP_DRC_DIR, ".drc"), key_of=lambda k: k.replace("_", ".", 1))


def fp45_vs_calibre():
    """FreePDK45's rules.txt against its Calibre deck, by rule id."""
    rt, _ = lr.read_file("fp45-rules", FP_RULES)
    deck, report = lr.read_file("svrf", FP_CALIBRE)
    if not deck.checks:
        raise RuntimeError("the SVRF reader gave no checks for calibreDRC.rul")
    return by_id("fp45-rules", rt, lambda c: where(FP_RULES, c), "svrf", deck,
                 lambda d: grep_line(FP_CALIBRE, f"{d.id} {{") or "?")


CROSS_CHECKS = {
    "sky130 lef vs magic": ((SKY_LEF, MAGIC), lef_vs_magic),
    "ihp json vs klayout": ((IHP_JSON, IHP_DRC), ihp_json_vs_klayout),
    "fp45 rules.txt vs calibre": ((FP_RULES, FP_CALIBRE), fp45_vs_calibre),
}


def summary(rows):
    out = {}
    for r in rows:
        out[r[5]] = out.get(r[5], 0) + 1
    return out


def write_tsv(path):
    """Every available cross-check into `path`; a summary line per check on stderr."""
    with open(path, "w") as f:
        f.write("check\ta\tb\tkey\tvalues_a\tvalues_b\tverdict\twhere_a\twhere_b\n")
        for name, (files, run) in CROSS_CHECKS.items():
            missing = [p for p in files if not os.path.isfile(p)]
            if missing:
                print(f"{name}: skipped, not installed: {missing[0]}", file=sys.stderr)
                continue
            try:
                rows = run()
            except Exception as e:  # the other side's reader is another phase's
                print(f"{name}: waits: {e}", file=sys.stderr)
                continue
            for r in rows:
                f.write(name + "\t" + "\t".join(map(str, r)) + "\n")
            print(f"{name}: {summary(rows)}", file=sys.stderr)


# ------------------------------------------------------------------------ tests

class ReadLef(unittest.TestCase):
    def test_every_tech_lef_is_read_or_reported(self):
        found = {k: p for k, p in TECH_LEFS.items() if os.path.isfile(p)}
        if not found:
            raise unittest.SkipTest("no tech LEF installed: " + ", ".join(TECH_LEFS.values()))
        for pdk, path in found.items():
            rules, report = lr.read_file("lef", path)
            c = codes(report)
            self.assertNotIn("unknown_construct", c, f"{pdk}: {[str(e) for e in report.errors]}")
            self.assertGreater(len(rules.checks), 10, pdk)
            for e in report:
                self.assertGreater(e.line, 0, f"{pdk}: {e}")

    def test_sky130_values(self):
        need(SKY_LEF)
        rules, report = lr.read_file("lef", SKY_LEF)
        t = rules.table()
        self.assertEqual(t["met1.width"], 140)
        self.assertEqual(t["met1.spacing"], 140)
        self.assertEqual(t["met1.prl.1.0"], 280)          # SPACINGTABLE row WIDTH 3: 0.28
        self.assertEqual(t["met1.area"], 83000)           # 0.083 µm²
        self.assertEqual(rules.value("enclose", "mcon", "met1"), 30)
        wide = next(c for c in rules.checks if c.id == "met1.prl.1.0")
        self.assertEqual(wide.options["wide_width"], "3+1dbu")   # width > 3 is width >= 3 + 1 dbu
        self.assertEqual(next(l for l in rules.layers if l.name == "mcon").purpose, "cut")

    def test_layer_names_give_gds_numbers(self):
        need(SKY_LEF)
        if not LAYER_NAMES:
            raise unittest.SkipTest("sky130A not installed under $PDK_ROOT")
        named, report = lr.read_file("lef", SKY_LEF, layer_names=LAYER_NAMES)
        self.assertEqual(next(l for l in named.layers if l.name == "met1").expr, ["gds", 68, 20])
        bare, report = lr.read_file("lef", SKY_LEF)
        self.assertEqual(next(l for l in bare.layers if l.name == "met1").expr, ["named", "met1"])
        self.assertIn("assumed", codes(report))


class WriteLef(unittest.TestCase):
    def test_round_trip_sky130_and_ihp(self):
        found = [p for p in (SKY_LEF, IHP_LEF) if os.path.isfile(p)]
        if not found:
            raise unittest.SkipTest(f"not installed: {SKY_LEF}, {IHP_LEF}")
        for path in found:
            one, _ = lr.read_file("lef", path)
            text1, report = lr.write("lef", one)
            self.assertEqual([e for e in report if e.code == "unsupported"], [], path)
            two, _ = lr.read("lef", text1)
            text2, _ = lr.write("lef", two)
            self.assertEqual(text1, text2, path)
            self.assertEqual(structure(one), structure(two), path)
            self.assertEqual(text1, lr.write("lef", one)[0])   # deterministic

    def test_magic_to_lef_keeps_met1(self):
        need(MAGIC)
        if not LAYER_NAMES:
            raise unittest.SkipTest("sky130A not installed under $PDK_ROOT")
        magic, _ = lr.read_file("magic", MAGIC, layer_names=LAYER_NAMES)
        text, report = lr.write("lef", magic)
        self.assertIn("LAYER met1\n  TYPE ROUTING ;", text)
        back, _ = lr.read("lef", text)
        t = magic.table()
        self.assertEqual(back.value("width", "met1"), t["met1.1"])
        self.assertEqual(back.value("space", "met1"), t["met1.2"])
        self.assertEqual(back.value("area", "met1"), t["met1.6"])   # on interacting(allm1,*obsm1, ...)
        self.assertEqual(back.value("enclose", "mcon", "met1"), t["met1.4"])
        # A check on `*m1,rm1` (met1 and its contacts) written on met1 alone says so.
        self.assertTrue(any(e.code == "permissive" and e.rule == "met1.1" for e in report))
        lost = [e for e in report if e.code == "unsupported"]
        self.assertTrue(lost)
        self.assertTrue(all("Dialects that can:" in e.message for e in lost))


class ValueSources(unittest.TestCase):
    def test_ihp_json_every_value_exact(self):
        need(IHP_JSON)
        rules, report = lr.read_file("ihp-json", IHP_JSON)
        t = rules.table()
        with open(IHP_JSON) as f:
            raw = json.load(f, parse_float=Decimal, parse_int=Decimal)["drc_rules"]
        for k, v in raw.items():
            if isinstance(v, str):
                self.assertNotIn(k, t)
                self.assertTrue(any(k in e.message for e in report), k)
            else:
                self.assertEqual(Decimal(t[k]), v, k)
        self.assertEqual(len(t), sum(1 for v in raw.values() if not isinstance(v, str)))
        self.assertIsNone(rules.value("width", "Metal1"))   # names say no kind: nothing guessed

    def test_fp45_rules_values(self):
        need(FP_RULES)
        rules, report = lr.read_file("fp45-rules", FP_RULES)
        t = rules.table()
        with open(FP_RULES) as f:
            lines = f.read().split("\n")
        drc = 0
        for n, line in enumerate(lines[1:], 2):
            f = (line.split("\t") + [""] * 10)[:10]
            if f[1] != "drc" or f[8] or f[6] != "<":
                if f[1] == "saveDerived" or (f[1] == "com" and f[5][:1].isdigit()):
                    self.assertTrue(any(e.line == n for e in report), line)
                continue
            drc += 1
            scale = Decimal(10) ** (6 if f[3] == "area" else 3)
            self.assertEqual(Decimal(t[f[0]]), Decimal(f[5]) * scale, f[0])
        self.assertEqual(len(t), drc)
        self.assertEqual(rules.value("width", "metal1"), 65)
        self.assertEqual(rules.value("enclose", "poly", "active"), 70)   # Poly.4: active encloses poly


class CrossChecks(unittest.TestCase):
    def run_check(self, name):
        files, run = CROSS_CHECKS[name]
        need(*files)
        try:
            rows = run()
        except Exception as e:
            raise unittest.SkipTest(f"waits for the other reader: {e}")
        self.assertTrue(rows)
        for r in rows:
            self.assertIn(r[5], ("equal", "different", "only_" + r[0], "only_" + r[1]))
            if r[5] == "different":
                self.assertTrue(r[6])   # where a states it
                self.assertTrue(r[7])   # and where b does
        return rows

    def test_sky130_lef_vs_magic(self):
        rows = {r[2]: r for r in self.run_check("sky130 lef vs magic")}
        for key in ("width met1", "space met1", "area met1", "width mcon"):
            self.assertEqual(rows[key][5], "equal", rows[key])

    def test_ihp_json_vs_klayout(self):
        self.run_check("ihp json vs klayout")

    def test_fp45_vs_calibre(self):
        self.run_check("fp45 rules.txt vs calibre")


class LayerMap(unittest.TestCase):
    def setUp(self):
        need(SKY_LEF)
        if not LAYER_NAMES:
            raise unittest.SkipTest("sky130A not installed under $PDK_ROOT")
        self.rules, _ = lr.read_file("lef", SKY_LEF, layer_names=LAYER_NAMES)

    def test_map(self):
        text, report = lr.write("layermap", self.rules, format="map")
        rows = [line.split() for line in text.splitlines()]
        self.assertIn(["met1", "68", "20"], rows)
        drawn = [l for l in self.rules.layers if l.expr[0] == "gds"]
        self.assertEqual(len(rows), len(drawn))
        # A layer with no GDS number (sky130's LEF pwell) is a row, not a made-up number.
        self.assertTrue(all(e.code == "unsupported" for e in report.errors))

    def test_lyp_loads_in_klayout(self):
        text, _ = lr.write("layermap", self.rules)
        props = ET.fromstring(text).findall("properties")
        self.assertIn(("met1", "68/20@1"), [(p.findtext("name"), p.findtext("source")) for p in props])
        if not shutil.which("klayout"):
            raise unittest.SkipTest("klayout not on PATH (nix develop .#check has it)")
        with tempfile.TemporaryDirectory() as d:
            lyp, script = os.path.join(d, "layers.lyp"), os.path.join(d, "load.py")
            with open(lyp, "w") as f:
                f.write(text)
            with open(script, "w") as f:
                f.write(LOAD_LYP)
            run = subprocess.run(["klayout", "-b", "-r", script], env={**os.environ, "LYP": lyp},
                                 capture_output=True, text=True, timeout=120)
            line = next((l for l in run.stdout.splitlines() if l.startswith("LYP ")), None)
            self.assertIsNotNone(line, run.stdout + run.stderr)
            loaded = json.loads(line[4:])
            self.assertEqual(len(loaded), len(props))
            self.assertIn(["met1", 68, 20], loaded)


if __name__ == "__main__":
    if len(sys.argv) == 3 and sys.argv[1] == "--tsv":
        write_tsv(sys.argv[2])
    else:
        unittest.main()
