#!/usr/bin/env bash
# sky130: rule values of the KLayout deck (read by LayoutRack's KLayout reader) against the
# Magic tech file (Magic reader), for every rule id both decks have after id normalisation.
#
#   tools/measure/klayout_values_vs_magic.sh OUT_DIR [LAYOUTRACK]
#
# Writes OUT_DIR/klayout_vs_magic.tsv (one row per normalised id: both ids, both values in
# nm or nm², verdict, both source lines) and prints the summary. Id normalisation (the PDK
# manifest's rule-id rule): lower case, `/` dropped, a leading `met` read as `m`
# (`met1.2` = `m1.2`, `diff/tap.1` = `difftap.1`), and one mapping seen in these decks:
# Magic `mcon.N` is KLayout `ct.N`. A check's value is the first `value` of a measuring op
# (width, space, enclose, area, ...) met walking its tree root first, skipping values with a
# dbu term (the `width(angle_limit(100), 1.dbu)` corner trick): `m1.3ab` = or(sep, space).
set -euo pipefail
out=${1:?usage: $0 OUT_DIR [LAYOUTRACK]}
lr=${2:-zig-out/bin/layoutrack}
tech=$HOME/.volare/sky130A/libs.tech/magic/sky130A.tech
deck=$HOME/.volare/sky130A/libs.tech/klayout/drc/sky130A_mr.drc
mkdir -p "$out"
"$lr" read --from magic "$tech" >"$out/magic.json" 2>"$out/magic.report" || true
"$lr" read --from klayout "$deck" --rd feol=1 --rd beol=1 --rd offgrid=1 --rd seal=1 \
    --rd floating_met=1 >"$out/klayout.json" 2>"$out/klayout.report" || true
python3 -I - "$out" "$tech" "$deck" <<'PY'
import json, re, sys
from decimal import Decimal
out, tech, deck = sys.argv[1:]

def norm(rid):
    r = rid.lower().replace("/", "")
    r = "ct" + r[4:] if r.startswith("mcon.") else r
    return "m" + r[3:] if r.startswith("met") else r

MEASURES = {"width", "space", "enclose", "extend", "overlap", "area", "with_area",
            "edge_filter", "off_grid", "max_width"}

def first_value(e):
    todo = [e]
    while todo:
        x = todo.pop(0)
        if not isinstance(x, list):
            continue
        for part in x[1:]:
            v = part.get("value") if isinstance(part, dict) and x[0] in MEASURES else None
            if isinstance(v, str) and "dbu" not in v:
                return v
        todo.extend(p for p in x[1:] if isinstance(p, list))
    return None

def nm(v, kind):
    if v is None or "dbu" in v:
        return v
    d = Decimal(v) * (Decimal(10) ** (6 if kind == "area" else 3))
    return str(d.normalize()) if d != d.to_integral() else str(int(d))

def values(path):
    rules = {}
    for c in json.load(open(path))["checks"]:
        area = c["view"]["kind"] in ("area", "with_area")
        rules.setdefault(norm(c["id"]), (c["id"], nm(first_value(c["expr"]), "area" if area else "len")))
    return rules

def lines(path, pattern):
    text = open(path, errors="replace").read().split("\n")
    return lambda rid: next((str(i + 1) for i, t in enumerate(text)
                             if re.search(pattern(re.escape(rid)), t) and not t.lstrip().startswith("#")), "")

k, m = values(f"{out}/klayout.json"), values(f"{out}/magic.json")
kline = lines(deck, lambda r: r'output\(\s*["\']' + r + r'["\']')
mline = lines(tech, lambda r: r'\(' + r + r'\)')
rows, n = [], {"equal": 0, "different": 0, "no simple value": 0}
for key in sorted(set(k) & set(m)):
    (kid, kv), (mid, mv) = k[key], m[key]
    verdict = "no simple value" if kv is None or mv is None else ("equal" if kv == mv else "different")
    n[verdict] += 1
    rows.append([key, kid, mid, kv or "", mv or "", verdict, kline(kid), mline(mid)])
with open(f"{out}/klayout_vs_magic.tsv", "w") as f:
    f.write("id\tklayout_id\tmagic_id\tklayout_nm\tmagic_nm\tverdict\tklayout_line\tmagic_line\n")
    for r in rows:
        f.write("\t".join(r) + "\n")
print(f"klayout ids {len(k)}, magic ids {len(m)}, both {len(rows)}, klayout only "
      f"{len(set(k) - set(m))}, magic only {len(set(m) - set(k))}")
print(", ".join(f"{v} {kk}" for kk, v in n.items()))
for r in rows:
    if r[5] == "different":
        print("different:", "\t".join(r))
PY
