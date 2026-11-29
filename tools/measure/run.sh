#!/usr/bin/env bash
# Phase 0: fixtures through every tool, then one table (the runs go through layoutrack.runs).
#   nix develop .#check -c tools/measure/run.sh OUTDIR
# Calibre too when LAYOUTRACK_CALIBRE_HOST (ssh host) and LAYOUTRACK_PRIVATE (the
# private notes dir: calibre/measure/{variants.svrf,run_drc.csh}) are set.
set -euo pipefail
out=$(realpath -m "$1"); here=$(dirname "$(realpath "$0")")
mkdir -p "$out"
klayout -b -r "$here/../fixtures.py" -rd out="$out"
cal=()
if [[ -n "${LAYOUTRACK_CALIBRE_HOST:-}" && -n "${LAYOUTRACK_PRIVATE:-}" ]]; then
  m=$LAYOUTRACK_PRIVATE/calibre/measure; h=$LAYOUTRACK_CALIBRE_HOST
  r=$(ssh -o BatchMode=yes "$h" mktemp -d /tmp/lrack-m0.XXXX)
  scp -q "$out/fixtures.gds" "$m/variants.svrf" "$m/run_drc.csh" "$h:$r/"
  ssh -o BatchMode=yes "$h" "tcsh $r/run_drc.csh $r variants.svrf"
  scp -q "$h:$r/variants.rdb" "$out/cal_variants.rdb"
  ssh -o BatchMode=yes "$h" "rm -rf $r"
  cal=("$out/cal_variants.rdb")
fi
python3 -I "$here/collect.py" "$out" "${cal[@]}" >"$out/matrix.tsv"
echo "$out/matrix.tsv"
