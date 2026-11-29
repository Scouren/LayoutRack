"""Source locations survive reading, rules JSON, and Python builder replay."""
import json
import os
import sys
import tempfile
import unittest
from pathlib import Path

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import layoutrack as lr

TECH = os.path.expanduser("~/.volare/sky130A/libs.tech/magic/sky130A.tech")


class Provenance(unittest.TestCase):
    @unittest.skipUnless(os.path.isfile(TECH), f"not installed: {TECH}")
    def test_magic_and_rules_json(self):
        rules, _ = lr.read_file("magic", TECH)
        check = next(c for c in rules.checks if c.id == "met1.1")
        self.assertEqual(check.source, (TECH, 4424))
        sources = [c.source for c in rules.checks]
        self.assertTrue(all(file == TECH and line > 0 for file, line in sources))
        text, _ = lr.write("rules", rules)
        self.assertEqual([tuple(c["source"]) for c in json.loads(text)["checks"]], sources)
        again, report = lr.read("rules", text)
        self.assertTrue(report.ok, report)
        self.assertEqual(again, rules)

    def test_includes_and_tvf(self):
        with tempfile.TemporaryDirectory() as d:
            deck = Path(d, "main.tvf")
            included = Path(d, "rules.svrf")
            generated = Path(d, "more.tvf")
            deck.write_text('#!tvf\ntvf::LAYER M1 1\ntvf::output_to_svrf {INCLUDE rules.svrf}\n'
                            '\ntvf::RULECHECK top { tvf::OUTLAYER INT M1 < 0.2 }\n')
            included.write_text('\nplain {\n INT M1 < 0.3\n}\nINCLUDE more.tvf\n')
            generated.write_text('#!tvf\n\n\ntvf::RULECHECK sub { tvf::OUTLAYER INT M1 < 0.4 }\n')
            rules, report = lr.read_file("svrf", deck)
            self.assertTrue(report.ok, report)
            self.assertEqual({c.id: c.source for c in rules.checks},
                             {"top": (str(deck), 5), "plain": (str(included), 2),
                              "sub": (str(generated), 4)})

    def test_text_and_legacy_json(self):
        rules, _ = lr.read("svrf", "LAYER M1 1\n\nW { INT M1 < 0.2 }\n")
        self.assertEqual(rules.checks[0].source, ("", 3))
        ns = {}
        exec(rules.python(), ns)
        self.assertEqual(ns["d"].rules(), rules)
        doc = json.loads(lr.write("rules", rules)[0])
        del doc["checks"][0]["source"]
        legacy, report = lr.read("rules", json.dumps(doc))
        self.assertTrue(report.ok, report)
        self.assertEqual(legacy.checks[0].source, ("", 0))


if __name__ == "__main__":
    unittest.main()
