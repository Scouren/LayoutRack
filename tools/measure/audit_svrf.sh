#!/usr/bin/env bash
# Phase 5: the SVRF dialect audited against Calibre.
#   nix develop .#check -c tools/measure/audit_svrf.sh OUTDIR
# Needs LAYOUTRACK_CALIBRE_HOST (ssh host with a licensed Calibre) and
# LAYOUTRACK_CALIBRE_SETUP (the script that host sources before `calibre`);
# sky130A under $PDK_ROOT (~/.volare); FreePDK45 under $FP45_ROOT (~/pdks/FreePDK45/FreePDK45);
# SpiceRack's sky130A.json beside this repo for the sky130 layer names.
# Writes OUTDIR/audit.tsv (Magic vs the Magic->SVRF deck; FreePDK45 vs its SVRF->SVRF
# rewrite) and OUTDIR/options.tsv (Calibre's behaviour on the option variants);
# exit status 1 when a disagreement has no report row that explains it.
set -euo pipefail
: "${LAYOUTRACK_CALIBRE_HOST:?set it to the Calibre host}" "${LAYOUTRACK_CALIBRE_SETUP:?set it to the setup script of that host}"
out=$(realpath -m "$1"); here=$(dirname "$(realpath "$0")"); repo=$(realpath "$here/../..")
pdk=${PDK_ROOT:-$HOME/.volare}/sky130A/libs.tech/magic/sky130A.tech
export FP45_DRC=${FP45_ROOT:-$HOME/pdks/FreePDK45/FreePDK45}/ncsu_basekit/techfile/calibre/calibreDRC.rul
names=${SKY130_NAMES:-$out/sky130A_names.json}  # default: LayoutRack's own table, written below
[[ -n "${SKY130_NAMES:-}" ]] || mkdir -p "$out" && PYTHONPATH="$repo/python" python3 -I -c 'import json, sys, layoutrack as lr; json.dump(lr.pdk("sky130A").layer_names(), open(sys.argv[1], "w"))' "$names"
lr=${LAYOUTRACK_BIN:-$repo/zig-out/bin/layoutrack}  # LAYOUTRACK_BIN: a binary built elsewhere
mkdir -p "$out"
[ -n "${LAYOUTRACK_BIN:-}" ] || (cd "$repo" && zig build)
klayout -b -r "$repo/tools/fixtures.py" -rd out="$out"
klayout -b -r "$here/recipe_fixtures.py" -rd out="$out"
klayout -b -r "$here/svrf_fixtures.py" -rd out="$out"
python3 -I -c 'import json,sys; json.dump(json.load(open(sys.argv[1]))["layout"]["layers"], open(sys.argv[2], "w"))' \
  "$names" "$out/sky130_names.json"
# The translations; a report with errors (rules not written) is expected, so status 1 is not fatal.
"$lr" translate --from magic --to svrf "$pdk" --switch drc_variant=full --layer-names "$out/sky130_names.json" \
  -o "$out/sky130.svrf" 2>"$out/sky130.svrf.err" || [ $? -eq 1 ]
"$lr" read --from magic "$pdk" --layer-names "$out/sky130_names.json" >"$out/sky130.json" 2>/dev/null || [ $? -eq 1 ]
"$lr" translate --from svrf --to svrf "$FP45_DRC" -o "$out/fp45.svrf" 2>"$out/fp45.svrf.err"
"$lr" read --from svrf "$FP45_DRC" >"$out/fp45.json" 2>/dev/null
python3 -I "$here/svrf_fixtures.py" audit "$out"
