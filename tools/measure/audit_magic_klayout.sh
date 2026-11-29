#!/usr/bin/env bash
# Phase 2 audit: sky130 Magic (drc(full), euclidean as the PDK's rc says) against the
# translated KLayout deck (`full` variant), on the recipe fixtures and phase 0's met1 cases.
#   nix develop .#check -c tools/measure/audit_magic_klayout.sh OUTDIR
# Writes OUTDIR/audit.tsv: one row per (rule, case) either tool flags: the marker counts, a
# verdict, and the translation report row that explains a disagreement (docs/verification.md 7).
#   agree         both flag the case
#   conservative  only KLayout flags it, and the translation says it may flag more
#   approximated  they differ, and the translation says the form is not exact there
#   unsupported   only Magic flags it, and the translation says the rule was not written
#   UNEXPLAINED   no report row explains it: a bug
# Also OUTDIR/paired.txt: the cases where layoutrack.compare pairs every marker (the test
# fixture's candidates). LAYOUTRACK (default zig-out/bin/layoutrack) is the command used.
set -euo pipefail
out=$(realpath -m "$1"); here=$(dirname "$(realpath "$0")"); root=$here/../..
tech=${PDK_ROOT:-$HOME/.volare}/sky130A/libs.tech/magic/sky130A.tech
lr=${LAYOUTRACK:-$root/zig-out/bin/layoutrack}
mkdir -p "$out"
klayout -b -r "$root/tools/make_audit_fixture.py" -rd out="$out/all.gds" -rd every=1 -rd regions="$out/cases.json"
"$lr" translate --from magic --to klayout "$tech" --switch drc_variant=full -o "$out/full.drc" 2>"$out/translate.report" || true
"$lr" read --from magic "$tech" >"$out/rules.json" 2>/dev/null || true
python3 -I - "$root/python" "$out" "$tech" <<'EOF'
import json, os, re, sys
sys.path.insert(0, sys.argv[1])
from layoutrack import runs
out, tech = sys.argv[2], sys.argv[3]
gds = os.path.join(out, "all.gds")
m = runs.job("magic", "drc", tech, layout=gds, top="cases", workdir=os.path.join(out, "magic"),
             extra={"style": "drc(full)"})
k = runs.job("klayout", "drc", os.path.join(out, "full.drc"), layout=gds, top="cases",
             workdir=os.path.join(out, "klayout"))
runs.run(m), runs.run(k)
rm, rk = runs.results(m), runs.results(k)
for r in (rm, rk):
    if r.clean is None:
        sys.exit(f"{r.tool}: {r.log[:2000]}")
# KLayout categories are rule ids; Magic's are the message's last bracket (or the message).
key = {}
for c in json.load(open(os.path.join(out, "rules.json")))["checks"]:
    g = re.search(r"\(([^()]*)\)\s*$", c["message"])
    key[c["id"]] = g.group(1) if g else c["message"]
    if c["expr"][0] == "overlap" and not c["message"]:  # exact_overlap: Magic's own message
        key[c["id"]] = "This layer can't abut or partially overlap between subcells"
rk = rk._replace(markers=tuple(x._replace(rule=key.get(x.rule, x.rule)) for x in rk.markers))
# Report rows by rule (the same Magic key), most telling first.
rows = {}
for line in open(os.path.join(out, "translate.report")):
    g = re.match(r"(\w+)\[(\w+)\]: (?:line \d+: )?([^:]+): (.*)", line.strip())
    if g and g.group(2) in ("conservative", "approximated", "unsupported"):
        rows.setdefault(key.get(g.group(3), g.group(3)), {})[g.group(2)] = g.group(4)
cases = json.load(open(os.path.join(out, "cases.json")))


def case_of(mk):
    x, y = (mk.box[0] + mk.box[2]) / 2, (mk.box[1] + mk.box[3]) / 2
    return next((c for c, (x0, y0, x1, y1) in cases.items() if x0 <= x <= x1 and y0 <= y <= y1), "?")


count = {}
by_case = {}
for tool, res in (("magic", rm), ("klayout", rk)):
    for mk in res.markers:
        c = case_of(mk)
        count[mk.rule, c, tool] = count.get((mk.rule, c, tool), 0) + 1
        by_case.setdefault((c, tool), []).append(mk)
with open(os.path.join(out, "audit.tsv"), "w") as f:
    f.write("rule\tcase\tmagic\tklayout\tverdict\texplained by\n")
    for rule, c in sorted({(r, c) for r, c, _ in count}):
        a, b = count.get((rule, c, "magic"), 0), count.get((rule, c, "klayout"), 0)
        have = rows.get(rule, {})
        if a and b:
            verdict, why = "agree", ""
        elif b and "conservative" in have:
            verdict, why = "conservative", have["conservative"]
        elif "approximated" in have:
            verdict, why = "approximated", have["approximated"]
        elif a and "unsupported" in have:
            verdict, why = "unsupported", have["unsupported"]
        else:
            verdict, why = "UNEXPLAINED", ""
        f.write(f"{rule}\t{c}\t{a}\t{b}\t{verdict}\t{why}\n")
with open(os.path.join(out, "paired.txt"), "w") as f:
    for c in cases:
        ma = runs.Results("magic", "drc", None, tuple(by_case.get((c, "magic"), ())), (), None, "")
        mb = runs.Results("klayout", "drc", None, tuple(by_case.get((c, "klayout"), ())), (), None, "")
        d = runs.compare(ma._replace(clean=not ma.markers), mb._replace(clean=not mb.markers))
        f.write(f"{c}\t{'paired' if d.agree else 'unpaired'}\t{len(d.only_a)}\t{len(d.only_b)}\n")
EOF
echo "$out/audit.tsv"
