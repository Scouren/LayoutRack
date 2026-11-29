#!/bin/sh
# Cross-checks each value source against a deck for the same PDK and writes the
# table (docs/verification.md section 12):
#   sky130 tech LEF vs sky130A.tech (by kind and layer, every value each states),
#   IHP sg13g2_tech_default.json vs IHP's KLayout deck (by rule id; M1_a is M1.a),
#   FreePDK45 rules.txt vs FreePDK45's Calibre deck (by rule id).
# One TSV row per compared value: the two sources, the key, each side's values (nm,
# nm²), equal / different / only_<side>, and the file:line each side states it on.
# A pair whose files or reader are missing is skipped with a line saying why.
#
# Usage: tools/measure/value_crosscheck.sh [OUT.tsv]   (default: value_crosscheck.tsv)
# Needs the Python extension: nix develop -c zig build py
set -eu
here=$(cd "$(dirname "$0")" && pwd)
root="$here/../.."
out=${1:-value_crosscheck.tsv}
PYTHONPATH="$root/python" python3 -I "$root/python/test_sources.py" --tsv "$out"
echo "wrote $out" >&2
