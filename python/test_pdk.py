"""Compare role queries to the data consumed by Secular's SKY130 generators.

Every rule() lookup has a statement in sky130A.tech, in the KLayout deck
(urpm.1a, nwell.6) or in the SkyWater periphery rules (varac.5, nwell.5, licon.15,
cited in the manifest's `documented` rows). The contact to tap spacing and an
npc enclosure of a generic contact have no statement: licon.15 applies to
poly_contact only. Those queries return None.

SKY130 states the CONT, MCON and VIA1..4 cut arrays as `squares-grid` lines of
its GDS export style (the first cifoutput style, `gdsii`). The canonical reader
emits implied checks for the export style as well as the DRC CIF style, so all
six cut_array roles answer from those lines (source "implied").
"""
import json
import os
import re
import sys
import tempfile
import unittest
from decimal import Decimal
from functools import cache
from pathlib import Path
from unittest.mock import patch

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
import layoutrack as lr
pdk_mod = sys.modules["layoutrack.pdk"]

SIBLINGS = HERE.parent.parent
SPICE = HERE / "fixtures/spicerack_sky130A_layout.json"  # SpiceRack's old layout section, frozen

# Keep the rla operand selector next to its lookup. In particular the SONOS
# transistor has a different contact-to-gate spacing than the 1.8 V MOSFET.
RES = "sky130_fd_pr__res_xhigh_po"
MOS = "sky130_fd_pr__nfet_01v8"
RULE_CASES = [
    # (rla rule id, operand substring, query method, roles, keywords)
    ("licon.1", "", "width", ("contact",), {}),
    ("licon.2", "", "space", ("contact",), {}),
    ("licon.11", "nfet,nfetlvt", "space", ("contact", "gate"), {"device": MOS}),
    ("licon.8", "", "enclose", ("poly", "contact"), {}),
    ("poly.8", "allfetsstd", "extend", ("poly", "diff"), {"device": "mos"}),
    ("diff/tap.8", "", "enclose", ("nwell", "pdiff"), {}),
    ("diff/tap.2", "allfetsstd", "width", ("diff",), {"device": "mos"}),
    ("poly.1a", "", "width", ("poly",), {}),
    ("li.1", "", "width", ("li",), {}),
    ("met1.2", "", "space", ("metal1",), {}),
    ("li.5", "", "enclose", ("li", "contact"), {"sides": "one"}),
    ("licon.7", "", "enclose", ("tap", "contact"), {"sides": "one"}),
    ("diff/tap.10", "", "enclose", ("nwell", "ntap"), {}),
    ("nwell.1", "", "width", ("nwell",), {}),
    ("licon.1b + 2 * li.5", "", "width", ("rpm",), {"device": RES}),
    ("licon.1c + li.5", "", "extend", ("rpm", "poly_res"), {"device": RES}),
    ("licon.8a", "", "enclose", ("poly", "contact"), {"sides": "one"}),
    ("capm.3", "", "enclose", ("mim_bottom", "mim_top"), {}),
    ("capm.4 - via3.4", "", "enclose", ("mim_top", "mim_cut"), {}),
    ("capm.1", "", "width", ("mim_top",), {}),
    ("licon.5a", "ndic", "enclose", ("ndiff", "contact"), {}),
    ("licon.5c", "ndic", "enclose", ("ndiff", "contact"), {"sides": "one"}),
    ("licon.5a", "ndic", "enclose", ("diff", "contact"), {}),
    ("licon.5c", "ndic", "enclose", ("diff", "contact"), {"sides": "one"}),
    ("li.6", "allli,*obsli,coreli", "area", ("li",), {}),
    ("licon.10", "nsc", "space", ("contact", "varactor"), {"device": "varactor"}),
    ("licon.14", "", "space", ("contact", "diff"), {}),
    ("diff/tap.9", "*ndiff", "space", ("ndiff", "nwell"), {}),
    ("dnwell.2", "", "width", ("dnwell",), {}),
    ("diff/tap.3", "", "space", ("diff",), {}),
    # The dynamic _LEVELS and _METAL lookups used by ViaStack.
    ("met1.4", "", "enclose", ("metal1", "via0"), {}),
    ("met1.5", "", "enclose", ("metal1", "via0"), {"sides": "one"}),
    ("via.5a - via.4a", "", "enclose", ("metal1", "via1"), {"sides": "one"}),
    ("met2.5 - met2.4", "", "enclose", ("metal2", "via1"), {"sides": "one"}),
    ("via2.4a - via2.4", "", "enclose", ("metal2", "via2"), {"sides": "one"}),
    ("met3.4", "", "enclose", ("metal3", "via2"), {}),
    ("li.6", "", "area", ("li",), {}),
    ("met1.1", "", "width", ("metal1",), {}),
    ("met1.6", "", "area", ("metal1",), {}),
    ("met2.1", "", "width", ("metal2",), {}),
    ("met2.6", "", "area", ("metal2",), {}),
    ("met3.1", "", "width", ("metal3",), {}),
    ("met3.6", "", "area", ("metal3",), {}),
]
CUT_CASES = dict(zip(("contact", "via0", "via1", "via2", "via3", "via4"),
                     ("CONT", "MCON", "VIA1", "VIA2", "VIA3", "VIA4")))
MISSING = [  # no PDK file or published rule states these
    ("enclose", ("npc", "contact"), {}),  # licon.15 is a poly-contact rule: ("npc", "poly_contact")
    ("space", ("contact", "tap"), {}),
]
# Lookups no Magic check answers, with their source (Secular's acceptance queries 5 to 10).
FALLBACK = [
    # (method, roles, kw, nm, rule, source_kind, file fragment, line)
    ("width", ("urpm",), {}, 1270, "urpm.1a", "klayout", "sky130A_mr.drc", 325),
    ("enclose", ("nwell", "varactor"), {"device": "varactor"}, 150, "varac.5", "documented", "skywater-pdk.readthedocs.io", 0),
    ("enclose", ("nwell", "dnwell"), {}, 400, "nwell.5", "documented", "skywater-pdk.readthedocs.io", 0),
    ("extend", ("nwell", "dnwell"), {}, 1030, "nwell.6", "klayout", "sky130A_mr.drc", 259),
    ("enclose", ("npc", "poly_contact"), {}, 100, "licon.15", "documented", "skywater-pdk.readthedocs.io", 0),
    ("space", ("tap_contact", "gate"), {"device": "varactor"}, 250, "licon.10", "primary", "sky130A.tech", 4307),
]


def query_cases():
    """All generator queries, including implicit via stacks and device limits."""
    rows = [(method, roles, kw) for _, _, method, roles, kw in RULE_CASES]
    rows += [("device", ("varactor",), {})]
    rows += [("cut_array", (role,), {}) for role in CUT_CASES]
    seen = set()
    for method, roles, kw in rows + MISSING + [f[:3] for f in FALLBACK]:
        key = method, roles, tuple(kw.items())
        if key not in seen:
            seen.add(key)
            yield method, roles, kw


@cache
def lines(path):
    return Path(path).read_text().splitlines()


RLA = HERE / "fixtures/rla_sky130.json"  # rla's lookups and rule table, frozen (Secular owns the live contract)


def rla_data():
    """rla's rule table, its rule() lookups and its cut ids, as frozen when rla switched to lr.pdk."""
    frozen = json.loads(RLA.read_text())
    return frozen["table"], {tuple(x) for x in frozen["lookups"]}, set(frozen["cut_ids"])


def installed(*names):
    """True when every PDK named is installed (tests needing one skip, saying so, without it)."""
    for name in names:
        try:
            lr.pdk(name)
        except FileNotFoundError:
            return False
    return True


@unittest.skipUnless(installed("sky130A"), "sky130A not installed under $PDK_ROOT")
class Sky130(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.p = lr.pdk("sky130A")
        cls.q = cls.p.query()
        cls.data, cls.lookups, cls.cut_ids = rla_data()
        cls.spice = json.loads(SPICE.read_text())

    def test_inventory(self):
        # Every case tested here is one of rla's lookups. Lookups added to rla since (poly.6,
        # licon.5b, ...) are Secular's contract (tests/test_layoutrack_contract.py), not this file's.
        self.assertLessEqual({(id_, where) for id_, where, *_ in RULE_CASES}, self.lookups)
        self.assertLessEqual(self.cut_ids, set(CUT_CASES.values()))

    def test_registry(self):
        p = self.p
        self.assertIsInstance(p, lr.Pdk)
        self.assertEqual(p.name, "sky130A")
        self.assertEqual(lr.pdk("sky130").name, p.name)
        self.assertEqual(p.grid_nm, self.spice["grid_nm"])
        dialect, deck, rc = p.rules_source
        self.assertEqual(dialect, "magic")
        self.assertTrue(Path(deck).samefile(p.deck("drc", "magic")))
        self.assertTrue(Path(rc).is_file())
        self.assertTrue(Path(p.deck("drc", "klayout")).is_file())
        self.assertIsInstance(p.rules(), lr.Rules)
        self.assertIs(p.rules(), p.rules())
        with self.assertRaisesRegex(KeyError, "klayout"):
            p.deck("nonexistent", "tool")
        with self.assertRaisesRegex(KeyError, "metal9"):
            self.q.width("unknown-role")
        with self.assertRaisesRegex(KeyError, "metal9"):
            p.roles["unknown-role"]
        with patch.dict(os.environ, {"PDK_ROOT": "/invalid-pdk-root"}):
            with self.assertRaisesRegex(FileNotFoundError, "/invalid-pdk-root/sky130A"):
                lr.pdk("sky130A")
            self.assertEqual(lr.pdk("sky130A", root=Path(p.root).parent).name, p.name)

    def test_layer_map(self):
        for name, pair in self.spice["layers"].items():
            with self.subTest(name=name):
                layer = self.p.layer(name)
                self.assertIsInstance(layer, lr.PdkLayer)
                self.assertEqual(layer.gds, tuple(pair))
                fn, line = layer.source.rsplit(":", 1)
                self.assertTrue(lines(fn)[int(line) - 1].strip())
        routing = {"li": "li1", "via0": "mcon", "metal1": "met1", "via1": "via",
                   "metal2": "met2", "metal5": "met5", "via4": "via4"}
        for role, drawn in routing.items():
            self.assertEqual(self.p.layer(self.p.roles[role]).gds, self.p.layer(drawn).gds)
        self.assertLessEqual(self.p.roles.keys(), set(lr.ROLES))
        self.assertEqual(self.p.layer("m1").gds, self.p.layer("met1").gds)
        self.assertEqual(self.p.layer_names()["met1"], self.p.layer("met1").gds)

    def assert_source(self, ans):
        self.assertIsInstance(ans, lr.Answer)
        self.assertGreater(ans.line, 0)
        source = lines(ans.file)[ans.line - 1]
        # A continued Magic statement may put its operand types before the
        # distance. The defining line is the first line of that statement.
        i = ans.line
        while source.rstrip().endswith("\\"):
            source += "\n" + lines(ans.file)[i]
            i += 1
        numbers = [Decimal(v) for v in re.findall(r'(?<![\w.])-?\d+(?:\.\d+)?(?![\w.])', source)]
        self.assertTrue(ans.rule_id in source or Decimal(str(ans.nm)) in numbers,
                        (ans.rule_id, ans.file, ans.line, source))
        check = next(c for c in self.p.rules().checks
                     if c.id == ans.rule_id and c.source == (ans.file, ans.line))
        self.assertEqual(ans.condition, check.condition)
        self.assertEqual(ans.options, check.options)
        self.assertIsInstance(ans.approximated, bool)

    def rla_value(self, rid, where=""):
        values = {row["value"] for row in self.data["rules"][rid] if where in ",".join(row["layers"])}
        self.assertEqual(len(values), 1, (rid, where, values))
        return values.pop()

    def test_rla_rule_lookups(self):
        for rid, where, method, roles, kw in RULE_CASES:
            with self.subTest(lookup=(rid, where), query=(method, roles, kw)):
                answer = getattr(self.q, method)(*roles, **kw)
                self.assertIsNotNone(answer)
                self.assert_source(answer)
                self.assertEqual(answer.nm, self.rla_value(rid, where))
                self.assertIn(rid, {a.rule_id for a in answer.candidates})
                self.assertEqual(tuple(sorted(a.line for a in answer.candidates)),
                                 tuple(a.line for a in answer.candidates))
                self.assertEqual(answer, max(answer.candidates, key=lambda a: a.nm)
                                 ._replace(candidates=answer.candidates))

    def test_selection_is_not_the_layer(self):
        # capm.2b spaces mim_bottom, metal3 selected by the MIM cap: it must not
        # become metal3's spacing (reported by Secular's sign-off).
        for role, rule, nm in (("metal3", "met3.2", 300), ("metal4", "met4.2", 300)):
            with self.subTest(role=role):
                answer = self.q.space(role)
                self.assertEqual((answer.nm, answer.rule_id), (nm, rule))
        self.assertEqual(self.q.area("metal1").source_kind, "primary")

    def test_rla_contract_gaps(self):
        def at(answer, nm, rule, line, approximated=False):
            self.assertEqual((answer.nm, answer.rule_id, answer.line, answer.approximated),
                             (nm, rule, line, approximated))
            self.assertTrue(Path(answer.file).samefile(self.p.rules_source[1]))

        # licon.5b: a tap contact (Magic nsc/psc) to butting diffusion
        at(self.q.space("tap_contact", "ndiff"), 60, "licon.5b", 4322)
        self.assertEqual(self.q.space("contact", "ndiff").line, 4292)  # the generic role still takes licon.14
        self.assertEqual(self.q.space("poly_contact", "diff").rule_id, "licon.14")
        self.assertIsNone(self.q.space("diff_contact", "tap_contact"))  # roles are queryable, answers may be None
        # poly.6: an edge4way with an ok_types exemption is not exactly a spacing
        at(self.q.space("ptap", "gate"), 300, "poly.6", 4615, True)
        at(self.q.space("gate", "ptap"), 300, "poly.6", 4615, True)
        self.assertEqual(self.q.space("ntap", "gate").line, 4617)
        # licon.5a/5c on diode contacts
        at(self.q.enclose("ndiff", "contact", device="diode"), 40, "licon.5a", 4317)
        at(self.q.enclose("ndiff", "contact", sides="one", device="diode"), 60, "licon.5c", 4332)
        at(self.q.enclose("ndiff", "contact"), 40, "licon.5a", 4312)
        at(self.q.enclose("ndiff", "contact", sides="one"), 60, "licon.5c", 4327)

    def test_varactor(self):
        limits = self.q.device("varactor")
        self.assertIsInstance(limits, lr.DeviceLimits)
        for answer, rid in ((limits.min_w, "var.2"), (limits.min_l, "var.1")):
            self.assert_source(answer)
            self.assertEqual(answer.nm, self.rla_value(rid))

    def test_cif_arrays(self):
        ids = {c.id for c in self.p.rules().checks}
        for role, cif in CUT_CASES.items():
            with self.subTest(cut=role):
                square = next(row["squares"] for row in self.data["cif"][cif] if "squares" in row)
                result = self.q.cut_array(role)
                self.assertIn(f"{cif}.implied.size", ids)
                self.assertIsInstance(result, lr.CutArray)
                self.assertEqual(result.source, "implied")
                for answer, field in [(result.size, "size"), (result.space, "separation"), (result.border, "border")]:
                    self.assert_source(answer)
                    self.assertEqual(answer.nm, square[field])
                    self.assertEqual(answer.line, square["line"])

    def test_implied_arrays_when_reader_uses_export_style(self):
        # Exercise the reader's other documented branch with an in-memory
        # variant of the same tech file. The six squares stay on their
        # installed source lines, including the literal zero border of CONT.
        dialect, path, rc = self.p.rules_source
        text = Path(path).read_text()
        self.assertIn(" cifstyle drc\n", text)
        export_rules, _ = lr.read(dialect, text.replace(" cifstyle drc\n", " cifstyle gdsii\n"),
                                  path=path, rc=Path(rc).read_text(), layer_names=self.p.layer_names())
        with patch.object(self.p, "rules", return_value=export_rules):
            q = self.p.query()
            for role, cif in CUT_CASES.items():
                with self.subTest(cut=role):
                    array = q.cut_array(role)
                    self.assertIsInstance(array, lr.CutArray)
                    self.assertEqual(array.source, "implied")
                    square = next(row["squares"] for row in self.data["cif"][cif] if "squares" in row)
                    for answer, field in zip(array[:3], ("size", "separation", "border")):
                        self.assert_source(answer)
                        self.assertEqual(answer.nm, square[field])
                        self.assertEqual(answer.line, square["line"])

    def test_fractional_nm_and_file_order(self):
        # Scale a table value to exercise a sub-nanometre canonical check.
        magnitude = Decimal(self.rla_value("met1.1")) / 1000
        um = magnitude / 1000
        deck = f"LAYER met1 68\nfirst {{ INT met1 < {um} }}\nsecond {{ INT met1 < {um} }}\n"
        rules, report = lr.read("svrf", deck)
        self.assertTrue(report.ok, report)
        with patch.object(self.p, "rules", return_value=rules):
            ans = self.p.query().width("metal1")
            self.assertEqual(ans.nm, format(magnitude, "f"))
            self.assertEqual(ans.rule_id, "first")
            self.assertEqual([c.rule_id for c in ans.candidates], ["first", "second"])

    def test_spacing_and_options(self):
        self.assertEqual(self.q.space("nwell", "ndiff"), self.q.space("ndiff", "nwell"))
        mos = self.q.space("contact", "gate", device="mos")
        self.assertEqual(mos.nm, self.rla_value("licon.11", "nsonos"))
        nfet = self.q.space("contact", "gate", device=MOS)
        self.assertLess(nfet.nm, mos.nm)
        row = self.data["rules"]["met1.3b"][0]
        threshold, spacing = row["value"], int(row["args"][1])
        self.assertEqual(self.q.space("metal1", width=threshold - 1).nm, self.rla_value("met1.2"))
        wide = self.q.space("metal1", width=threshold)
        self.assertEqual(wide.nm, spacing)
        self.assertEqual(wide.options["wide_width"], threshold)
        self.assert_source(wide)
        self.assertEqual(self.q.enclose("poly", "contact", sides="end").nm, self.rla_value("licon.8a"))
        self.assertIsNone(self.q.space("metal1", device="missing-device"))
        self.assertIsNone(self.q.device("missing-device"))

    def test_klayout_notch_scope(self):
        expected = self.rla_value("met1.2")
        layer, datatype = self.p.layer_names()["met1"]
        with tempfile.TemporaryDirectory() as root:
            path = Path(root, "notch.drc")
            path.write_text(f"metal = input({layer}, {datatype})\n"
                            f'metal.notch({Decimal(expected) / 1000}.um).output("n", "notch")\n')
            rules, report = lr.read_file("klayout", path)
            self.assertTrue(report.ok, report)
            with patch.object(self.p, "rules", return_value=rules), patch.object(self.p, "_secondary_rules", ()):
                query = self.p.query()
                answer = query.notch("metal1")
                self.assertEqual((answer.nm, answer.file, answer.line), (expected, str(path), 2))
                self.assertIsNone(query.space("metal1"))

    def test_report_rows(self):
        self.assertEqual(self.p.report, ())
        p = lr.pdk("sky130A")
        p.layers, p.roles  # resolve the table, then drop the cut's GDS pair from it
        with patch.object(p, "_physical", {n: l for n, l in p.layers.items() if l.gds != (66, 44)}):
            self.assertTrue(any(row.startswith("contact:") for row in p.report))

    def test_gf180_contact_roles(self):
        p = lr.pdk("gf180mcuD")
        self.assertEqual(p.role_members["tap_contact"], ["nsubdiffcont", "psubdiffcont"])
        self.assertEqual(p.query().space("poly_contact", "diff").rule_id, "CO.8 - 2 * CO.6")

    def test_missing(self):
        for method, roles, kw in MISSING:
            with self.subTest(query=(method, roles, kw)):
                self.assertIsNone(getattr(self.q, method)(*roles, **kw))

    def test_fallback_sources(self):
        for method, roles, kw, nm, rule, kind, where, line in FALLBACK:
            with self.subTest(query=(method, roles, kw)):
                a = getattr(self.q, method)(*roles, **kw)
                self.assertEqual((a.nm, a.rule_id, a.source_kind, a.line), (nm, rule, kind, line))
                self.assertIn(where, a.file)
                if kind == "klayout":
                    self.assertIn(rule, lines(a.file)[line - 1])
        # the primary source wins whenever one of its checks applies
        self.assertEqual(self.q.width("poly").source_kind, "primary")


@unittest.skipUnless(installed("gf180mcuD", "ihp-sg13g2"), "gf180mcuD or IHP sg13g2 not installed")
class CrossPdk(unittest.TestCase):
    # Each row identifies a literal statement in the installed revision. Magic
    # uses a 1 nm scale here. The KLayout entry points load IHP's JSON values.
    CASES = {
        "gf180mcuD": [
            ("width", "metal1", 230, "M1.1", 2672, "width *m1,rm1 230"),
            ("space", "metal1", 230, "M1.2a", 2673, "allm1,obsm1 230 touching_ok"),
            ("width", "metal2", 280, "M2.1", 2700, "width *m2,rm2 280"),
            ("width", "metal3", 280, "M3.1", 2728, "width *m3,rm3 280"),
            ("width", "dnwell", 1700, "DN.1", 2461, "width dnwell 1700"),
        ],
        "ihp-sg13g2": [
            ("width", "metal1", 160, "M1.a", 32, "m1_a_l.output('M1.a'"),
            ("width", "metal2", 200, "M2.a", 41, 'mn_a_l.output("M#{met_no}.a"'),
            ("width", "poly", 130, "Gat.a", 32, "gata_l1.output('Gat.a'"),
            ("space", "contact", 180, "Cnt.b", 44, "cnt_b_l.output('Cnt.b'"),
            ("enclose", ("poly", "contact"), 70, "Cnt.d", 77, "cnt_d_l.output('Cnt.d'"),
        ],
    }

    @classmethod
    def setUpClass(cls):
        cls.pdks = {name: lr.pdk(name) for name in cls.CASES}

    def test_hand_checked_rules(self):
        for name, rows in self.CASES.items():
            p = self.pdks[name]
            q = p.query()
            for method, role, nm, rid, line, text in rows:
                with self.subTest(pdk=name, query=(method, role)):
                    roles = (role,) if isinstance(role, str) else role
                    a = getattr(q, method)(*roles)
                    self.assertIsInstance(a, lr.Answer)
                    self.assertEqual((a.nm, a.rule_id, a.line), (nm, rid, line))
                    if name == "ihp-sg13g2":
                        self.assertEqual(p.rules_source[0], "klayout")
                        self.assertTrue(Path(a.file).is_relative_to(Path(p.rules_source[1]).parent))
                    else:
                        self.assertTrue(Path(a.file).samefile(p.rules_source[1]))
                    self.assertIn(text, " ".join(lines(a.file)[line - 1].split()))

    def test_gf180_cut_arrays(self):
        # gf180mcuD states its cut arrays as `squares-grid` lines of the gdsii
        # export style. Where one cut has several (large arrays, vias over MIM
        # caps) one definition answers: the first whose input is the cut layer
        # itself. The others are CutArray candidates. (size, space, border)
        # as (nm, line) pairs, then the candidates' lines.
        q = self.pdks["gf180mcuD"].query()
        want = {
            "contact": ((220, 814), (250, 814), (5, 814), (819,)),
            "via1": ((260, 850), (260, 850), (0, 850), (855,)),
            "via2": ((260, 886), (260, 886), (10, 886), (891,)),
            "via3": ((260, 923), (260, 923), (10, 923), (928,)),
            "via4": ((260, 961), (260, 961), (10, 961), (966, 970)),
        }
        self.assertNotIn("via0", self.pdks["gf180mcuD"].roles)
        for role, (*rows, others) in want.items():
            array = q.cut_array(role)
            self.assertIsInstance(array, lr.CutArray, role)
            self.assertEqual(array.source, "implied")
            for answer, (nm, line) in zip(array[:3], rows):
                self.assertEqual((answer.nm, answer.line), (nm, line), role)
                self.assertIn("squares-grid", lines(answer.file)[line - 1])
            # Every component of an answer, and of each candidate, comes from one line.
            self.assertEqual({a.line for a in array[:3]}, {rows[0][1]})
            self.assertEqual(tuple(c.size.line for c in array.candidates), others, role)
            for c in array.candidates:
                self.assertEqual({a.line for a in c[:3]}, {c.size.line})
        # the MIM-cap definition (line 970) is a candidate, never the answer
        self.assertEqual(q.cut_array("via4").candidates[1].space.nm, 500)

    def test_ihp_via_fallback(self):
        # Emulate an older reader that cannot lower this Ruby entry point.
        # All LEF reads and the fallback query use the installed PDK unchanged.
        def without_klayout(dialect, path, **kw):
            if dialect == "klayout":
                return lr.Rules(1, (), ()), lr.Report()
            return lr.read_file(dialect, path, **kw)

        with patch("layoutrack.pdk.read_file", side_effect=without_klayout):
            p = lr.pdk("ihp-sg13g2")
            via = p.query().cut_array("via2")
        self.assertEqual(p.rules_source[0], "lef")
        self.assertIsInstance(via, lr.CutArray)
        self.assertEqual(via.source, "fallback")
        for answer, value, line, statement in (
            (via.size, 190, 145, "WIDTH 0.19 ;"),
            (via.space, 220, 144, "SPACING 0.22 ;"),
            (via.border, 5, 146, "ENCLOSURE 0.005 0.05 ;"),
        ):
            self.assertEqual((answer.nm, answer.line), (value, line))
            self.assertTrue(Path(answer.file).samefile(p.rules_source[1]))
            self.assertEqual(" ".join(lines(answer.file)[line - 1].split()), statement)

    def test_portable_queries(self):
        for p in self.pdks.values():
            q = p.query()
            for method, roles, kw in query_cases():
                if any(role not in p.roles for role in roles):
                    continue
                with self.subTest(pdk=p.name, method=method, roles=roles, kw=kw):
                    result = getattr(q, method)(*roles, **kw)
                    if result is None:
                        continue
                    if method == "cut_array":
                        self.assertIsInstance(result, lr.CutArray)
                        values = (result.size, result.space, result.border)
                    elif method == "device":
                        self.assertIsInstance(result, lr.DeviceLimits)
                        values = (result.min_w, result.min_l)
                    else:
                        values = (result,)
                    for a in values:
                        self.assertIsInstance(a, lr.Answer)
                        self.assertGreaterEqual(a.line, 1)
                        self.assertTrue(lines(a.file)[a.line - 1].strip())

def chain(q, pairs):
    """Each (lower, cut, upper) joins in the query's connects(), and its line holds a statement."""
    for lower, cut, upper in pairs:
        rows = [c for c in q.connects(cut) if (c.lower, c.upper) == (lower, upper)]
        assert rows, (lower, cut, upper)
        yield rows[0]


@unittest.skipUnless(installed("sky130A"), "sky130A not installed under $PDK_ROOT")
class Sky130Connects(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.pdk = lr.pdk("sky130A")
        cls.q = cls.pdk.query()

    def test_metal_chain(self):
        pairs = [("metal%d" % i, "via%d" % i, "metal%d" % (i + 1)) for i in range(1, 5)]
        for row in chain(self.q, [("li", "via0", "metal1"), *pairs]):
            self.assertIsInstance(row, lr.RoleConnect)
            self.assertEqual((row.source_kind, row.rule_id), ("primary", None))
            self.assertTrue(Path(row.file).samefile(self.pdk.rules_source[1]))
            self.assertIn(row.cut.replace("via0", "mcon").replace("via1", "via"), lines(row.file)[row.line - 1])

    def test_contacts_reach_li(self):
        for lower in ("poly", "ndiff", "pdiff", "ntap", "ptap"):
            row = next(chain(self.q, [(lower, "contact", "li")]))
            self.assertIn("locali", lines(row.file)[row.line - 1])  # `pc poly locali`
        self.assertTrue({c.lower for c in self.q.connects("li")} >= {"poly", "ndiff", "ntap"})

    def test_unmapped_layers_keep_their_name(self):
        self.assertTrue(any(c.lower == "obsli1" and c.cut == "obsli1c" for c in self.q.connects()))

    def test_multi_statement_id(self):
        # diff/tap.19 is two statements: a spacing (760) and an enclosure (330).
        checks = [c for c in self.q.rules.checks if c.id == "diff/tap.19"]
        self.assertEqual(sorted((c.kind, c.value) for c in checks), [("enclose", 330), ("space", 760)])
        self.assertEqual([c.source[1] for c in checks], [4098, 4110])
        # Every statement is a candidate; the strictest is the answer; ties keep both.
        answer = pdk_mod._governing(checks)
        self.assertEqual((answer.nm, len(answer.candidates)), (760, 2))
        self.assertEqual(sorted(c.nm for c in answer.candidates), [330, 760])
        # rla's operand pick (where="allnwell") selects the enclosure statement alone
        self.assertEqual([c.source[1] for c in checks if "allnwell" in pdk_mod._operands(c)], [4110])


@unittest.skipUnless(installed("gf180mcuD"), "gf180mcuD not installed")
class Gf180Connects(unittest.TestCase):
    def test_via1(self):
        q = lr.pdk("gf180mcuD").query()
        rows = list(chain(q, [("metal1", "via1", "metal2"), ("poly", "contact", "metal1"), ("ndiff", "contact", "metal1")]))
        self.assertEqual(rows[0].line, 211)
        self.assertTrue(all(lines(r.file)[r.line - 1].startswith("connect") or "metal" in lines(r.file)[r.line - 1] for r in rows))


@unittest.skipUnless(installed("ihp-sg13g2"), "IHP sg13g2 not installed")
class IhpConnects(unittest.TestCase):
    def test_via1(self):
        p = lr.pdk("ihp-sg13g2")
        q = p.query()
        rows = list(chain(q, [("metal1", "via1", "metal2"), ("poly", "contact", "metal1")]))
        self.assertEqual(rows[0].source_kind, "primary")
        self.assertTrue(Path(rows[0].file).samefile(p.rules_source[1]))
        self.assertIn("connect(", lines(rows[0].file)[rows[0].line - 1])


if __name__ == "__main__":
    unittest.main()
