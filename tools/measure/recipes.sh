#!/usr/bin/env bash
# Phase 2 prep: Magic's sky130 DRC and the KLayout recipes on recipe_fixtures.py, one table.
#   nix develop .#check -c tools/measure/recipes.sh OUTDIR
# Writes OUTDIR/recipes.tsv: case, then one column per tool:rule with the marker count.
# Columns: magic (drc euclidean on, as sky130's rc sets it), magic.manh (the tech file alone),
# kl (klayout_recipes.drc). docs/dev/klayout-recipes.md quotes this table.
set -euo pipefail
out=$(realpath -m "$1"); here=$(dirname "$(realpath "$0")")
tech=${PDK_ROOT:-$HOME/.volare}/sky130A/libs.tech/magic/sky130A.tech
mkdir -p "$out"
klayout -b -r "$here/recipe_fixtures.py" -rd out="$out"
klayout -b -r "$here/klayout_recipes.drc" -rd input="$out/recipes.gds" -rd report="$out/kl.lyrdb" >"$out/kl.log" 2>&1
for e in on off; do
  (cd "$out" && FIX="$out/recipes.gds" OUT="$out/magic_$e.txt" EUCLID=$e \
    magic -dnull -noconsole -rcfile /dev/null -T "$tech" "$here/magic_recipes.tcl" >"$out/magic_$e.log" 2>&1)
done
# Same table as collect.py, read through layoutrack.runs (Magic boxes are de-duplicated there).
python3 -I - "$here/../../python" "$out/recipe_cases.json" \
  magic="$out/magic_on.txt" magic.manh="$out/magic_off.txt" kl="$out/kl.lyrdb" >"$out/recipes.tsv" <<'EOF'
import json, sys
sys.path.insert(0, sys.argv[1])
from layoutrack import runs
cases = json.load(open(sys.argv[2]))
counts, columns = {}, []
for arg in sys.argv[3:]:
    name, path = arg.split("=", 1)
    tool = {"kl": "klayout"}.get(name.split(".")[0], name.split(".")[0])
    r = runs.results(runs.Job(tool, "drc", (), ".", {}, {}, {"report": path}))
    if r.clean is None:
        sys.exit(f"{name}: {r.log.splitlines()[0]}")
    for m in r.markers:
        col = f"{name}:{m.rule}"
        if col not in columns:
            columns.append(col)
        x, y = (m.box[0] + m.box[2]) / 2, (m.box[1] + m.box[3]) / 2
        case = next((c for c, (x0, y0, x1, y1) in cases.items() if x0 <= x <= x1 and y0 <= y <= y1), "?")
        counts[col, case] = counts.get((col, case), 0) + 1
print("case\t" + "\t".join(columns))
for case in list(cases) + ["?"]:
    row = [str(counts.get((c, case), "")) for c in columns]
    if case != "?" or any(row):
        print(case + "\t" + "\t".join(row))
EOF
echo "$out/recipes.tsv"
