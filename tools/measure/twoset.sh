#!/usr/bin/env bash
# Magic two-set spacing semantics (twoset_fixtures.py): Magic and the KLayout candidates, one
# table of marker counts per (rule, case).
#   nix develop .#check -c tools/measure/twoset.sh OUTDIR
set -euo pipefail
out=$(realpath -m "$1"); here=$(dirname "$(realpath "$0")")
mkdir -p "$out"
klayout -b -r "$here/twoset_fixtures.py" -rd out="$out"
cat >"$out/twoset.tcl" <<TCL
load $out/twoset
select top cell
drc euclidean on
drc check
drc catchup
set f [open \$env(OUT) w]
foreach {why boxes} [drc listall why] { foreach b \$boxes { puts \$f "\$why\t\$b" } }
close \$f
quit -noprompt
TCL
: >"$out/magic.txt"
for tech in "$out"/twoset_r_*.tech; do
  OUT="$out/m.txt" magic -dnull -noconsole -rcfile /dev/null -T "$tech" "$out/twoset.tcl" </dev/null >"$out/magic.log" 2>&1
  cat "$out/m.txt" >>"$out/magic.txt"
done
klayout -b -r "$here/twoset_candidates.drc" -rd dir="$out" >"$out/kl.log" 2>&1
python3 -I "$here/twoset_table.py" "$out"
