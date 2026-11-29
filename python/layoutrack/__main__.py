"""`python -m layoutrack --from DIALECT FILE [--layer-names F]`: the deck as a
Python script that rebuilds it with `layoutrack.Deck`. The report of reading
it goes to standard error. Exit status 0, 1 when the report has an error (the
script is still printed), 2 when the command line is wrong or a file cannot be read."""
import argparse
import json
import sys

import layoutrack as lr

p = argparse.ArgumentParser(prog="python -m layoutrack", description=__doc__)
p.add_argument("--from", dest="frm", required=True, help="the deck's dialect: magic, rules")
p.add_argument("file", help="the deck (a Magic tech file is read with the rc script beside it)")
p.add_argument("--layer-names", help='a JSON file {"met1": [68, 20], ...} naming Magic types after GDS layers')
a = p.parse_args()
try:
    names = json.load(open(a.layer_names, encoding="utf-8")) if a.layer_names else None
    rules, report = lr.read_file(a.frm, a.file, layer_names=names)
except (OSError, ValueError) as e:
    print(f"python -m layoutrack: {e}", file=sys.stderr)
    sys.exit(2)
sys.stdout.write(rules.python(a.frm))
for e in report:
    print(e, file=sys.stderr)
sys.exit(1 if report.errors else 0)
