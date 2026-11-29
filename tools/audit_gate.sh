#!/usr/bin/env bash
# Mutation audit gate (PLAN 7.2.3): a fresh default corpus through both deck pairs.
#   nix develop .#check -c tools/audit_gate.sh [OUT]
# Exit 1 when a semantic disagreement has no class in tools/audit-baseline.tsv (each is
# printed); coverage rows are listed, never failures. 2 when a tool run failed.
set -uo pipefail
here=$(dirname "$(realpath "$0")"); out=$(realpath -m "${1:-${TMPDIR:-/tmp}/layoutrack-audit}")
rm -rf "$out/corpus"
klayout -b -r "$here/mutate.py" -rd out="$out/corpus" || exit 2
rc=0
for pair in native translated; do
  python3 -I "$here/audit.py" "$pair" "$out"; s=$?
  (( s > rc )) && rc=$s
done
exit $rc
