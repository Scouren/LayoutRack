#!/usr/bin/env bash
# Magic's `grow-min` and `bridge` against the KLayout helpers of src/dialects/klayout_cif.rb.
#   nix develop .#check -c tools/measure/cif_ops.sh OUTDIR
# For each case set of cif_probe.py, Magic writes the probe layers to GDS (sky130A's rc grid,
# `scalegrid 1 2`, and the style's `gridlimit`) and the helpers run on the same fixture; the
# script prints how many (case, probe) pairs have the same polygons and the first differences.
# docs/verification.md 18 quotes the result (the cases that differ are shapes that are not rectangles).
set -euo pipefail
out=$(realpath -m "$1"); here=$(dirname "$(realpath "$0")")
mkdir -p "$out"

# set, probes, grid in nm (the style's gridlimit; 0: none, as sky130A's drc style), diff
run() {
  local set=$1 probes=$2 gridnm=$3 diff=${4:-}
  local o="$out/${set}_g$gridnm" um
  um=$(python3 -c "print(5 * $gridnm / 1000 if $gridnm else 0)")  # gridlimit units of 5 nm
  klayout -b -r "$here/cif_probe.py" -rd out="$o" -rd set="$set" -rd grid="$gridnm" ${diff:+-rd diff=1} >"$o.magic.tsv" 2>"$o.magic.err"
  GRID=$um PROBES=$probes klayout -b -r "$here/cif_helpers_check.py" -rd out="$o" -rd set="$set" ${diff:+-rd diff=1} >"$o.kl.tsv" 2>"$o.kl.err"
  python3 - "$o.magic.tsv" "$o.kl.tsv" "$probes" "$set" <<'PY'
import sys
m = [l.rstrip("\n").split("\t") for l in open(sys.argv[1])]
k = [l.rstrip("\n").split("\t") for l in open(sys.argv[2])]
probes, name = sys.argv[3].split(","), sys.argv[4]
col = {n: i for i, n in enumerate(m[0])}
bad = tot = 0
for rm, rk in zip(m[1:], k[1:]):
    for j, n in enumerate(probes):
        tot += 1
        if rm[col[n]] != rk[1 + j]:
            bad += 1
            print(f"  differs: {rm[0]} {n}\n    magic    {rm[col[n]]}\n    klayout  {rk[1 + j]}")
print(f"{name}: {tot - bad}/{tot} agree")
sys.exit(0)
PY
}
run grow_min_sweep gm400 5
run grow_min_840 gm840,gm1270,gm410 5
run grow_min_840 gm840,gm1270,gm410 0
run grow_min gm400,gm1000 5
run bridge_sweep b380_380,b380_200,b380_600,b700_600,b270_270 5 diff
run bridge_sweep b380_380,b380_200,b380_600,b700_600,b270_270 0 diff
run bridge br380_380,br500_300,br300_500 5 diff
run bridge_overlap b380_380,b380_200,b270_270 5 diff
run bridge_overlap b700_600 5 diff   # differs: see docs/verification.md 18

