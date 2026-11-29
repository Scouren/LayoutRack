#!/usr/bin/env bash
# Phase 2b: sky130A.tech -> canonical rules -> a Magic tech file on itself, then the
# checks docs/verification.md section 9 quotes.
#   nix develop .#check -c tools/measure/magic_roundtrip.sh OUTDIR
# Needs `zig build` (zig-out/bin/layoutrack) and `zig build py`. Writes OUTDIR/sky130A.tech
# and its rc, the translate report, both reads as JSON, and runs python/test_magic_write.py
# (round trip, Magic on the fixtures and 20 standard cells, the foreign rules).
set -euo pipefail
out=$(realpath -m "$1"); here=$(dirname "$(realpath "$0")"); root=$(realpath "$here/../..")
tech=${PDK_ROOT:-$HOME/.volare}/sky130A/libs.tech/magic/sky130A.tech
lr=$root/zig-out/bin/layoutrack
mkdir -p "$out"
# Exit status 1 is the read's own rows (cifoutput steps with no canonical form), not the write's.
"$lr" translate --from magic --to magic "$tech" --base "$tech" -o "$out/sky130A.tech" \
  --rc-out "$out/sky130A.magicrc" 2>"$out/translate.report" || true
"$lr" translate --from magic --to magic "$tech" --base "$tech" -o "$out/again.tech" 2>/dev/null || true
cmp "$out/sky130A.tech" "$out/again.tech" && echo "written twice: identical bytes"
"$lr" read --from magic "$tech" >"$out/original.json" 2>/dev/null || true
"$lr" read --from magic "$out/sky130A.tech" >"$out/written.json" 2>/dev/null || true
python3 -I - "$out/original.json" "$out/written.json" <<'EOF'
import json, sys
a, b = (json.load(open(p)) for p in sys.argv[1:3])
same = lambda k: a[k] == b[k]
print("layers, connects, devices, switches equal:", all(map(same, ("layers", "connects", "devices", "switches"))))
key = lambda c: ("magic.*" if c["id"].startswith("magic.") else c["id"], c["stage"], c["expr"], c["condition"])
print(f"checks: {len(a['checks'])} read, {len(b['checks'])} read back, "
      f"{sum(key(x) == key(y) for x, y in zip(a['checks'], b['checks']))} equal (ids magic.<line> aside)")
EOF
cd "$root/python" && python3 -m unittest test_magic_write -v
