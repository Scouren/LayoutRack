"""Run the KLayout helpers of src/dialects/klayout_cif.rb on a cif_probe.py fixture.

    klayout -b -r tools/measure/cif_helpers_check.py -rd out=DIR -rd set=NAME

Reads DIR/NAME.gds (written by cif_probe.py), applies `lr_grow_min` / `lr_bridge` with the
parameters of the probes named in `CALLS[NAME]`, and prints the same table cif_probe.py prints
for Magic, so the two can be diffed: `diff <(cut ... ) ...` (docs/verification.md 18).
"""
import os
import subprocess
import sys

import pya

out = os.path.abspath(globals().get("out") or ".")  # noqa: F821
which = globals().get("set") or "grow_min"  # noqa: F821
here = os.path.dirname(os.path.abspath(__file__))
helpers = open(os.path.join(here, "../../src/dialects/klayout_cif.rb")).read()
# probe name -> Ruby call on the met1 layer (units: um; unit 0.005, grid 0.025 as sky130A's style)
CALLS = {
    "gm400": "lr_grow_min(m1, 0.4, {g}, 0.005)",
    "gm840": "lr_grow_min(m1, 0.84, {g}, 0.005)",
    "gm1000": "lr_grow_min(m1, 1.0, {g}, 0.005)",
    "gm1270": "lr_grow_min(m1, 1.27, {g}, 0.005)",
    "gm410": "lr_grow_min(m1, 0.41, {g}, 0.005)",
    "br380_380": "lr_bridge(m1, 0.38, 0.38, {g}, 0.005)",
    "br500_300": "lr_bridge(m1, 0.5, 0.3, {g}, 0.005)",
    "br300_500": "lr_bridge(m1, 0.3, 0.5, {g}, 0.005)",
    "b380_380": "lr_bridge(m1, 0.38, 0.38, {g}, 0.005)",
    "b380_200": "lr_bridge(m1, 0.38, 0.2, {g}, 0.005)",
    "b380_600": "lr_bridge(m1, 0.38, 0.6, {g}, 0.005)",
    "b700_600": "lr_bridge(m1, 0.7, 0.6, {g}, 0.005)",
    "b270_270": "lr_bridge(m1, 0.27, 0.27, {g}, 0.005)",
}
names = sys.argv_names if hasattr(sys, "argv_names") else None
probes = [n for n in os.environ.get("PROBES", "").split(",") if n]
script = os.path.join(out, "helpers.drc")
lines = [helpers, f'source("{out}/{which}.gds")', f'target("{out}/{which}_kl.gds")', "m1 = input(68, 20)"]
for i, n in enumerate(probes):
    lines.append(CALLS[n].format(g=os.environ.get("GRID", "0.025")) + f".output({300 + i}, 0)")
open(script, "w").write("\n".join(lines) + "\n")
r = subprocess.run(["klayout", "-b", "-r", script], capture_output=True, text=True)
sys.stderr.write(r.stdout[-2000:] + r.stderr[-2000:])
ly = pya.Layout()
ly.read(f"{out}/{which}_kl.gds")
src = pya.Layout()
src.read(f"{out}/{which}.gds")
drawn = pya.Region(src.top_cell().begin_shapes_rec(src.layer(68, 20))).merged()
PITCH = 30_000
diff = bool(globals().get("diff"))  # noqa: F821
print("case\t" + "\t".join(probes))
cases = [c for c in open(os.path.join(out, "cases.txt")).read().split("\n") if c]
for i, case in enumerate(cases):
    ox, oy = (i % 8) * PITCH, (i // 8) * PITCH
    box = pya.Box(ox - 2000, oy - 2000, ox + PITCH - 4000, oy + PITCH - 4000)
    row = []
    for k in range(len(probes)):
        li = ly.find_layer(300 + k, 0)
        reg = pya.Region(ly.top_cell().begin_shapes_rec(li)) if li is not None else pya.Region()
        reg = reg.merged() & pya.Region(box)
        if diff:
            reg = reg - drawn
        cells = []
        for p in reg.each():
            if p.is_box():
                b = p.bbox()
                cells.append(f"[{b.left - ox},{b.bottom - oy} {b.right - ox},{b.top - oy}]")
            else:
                cells.append("{" + ";".join(f"{q.x - ox},{q.y - oy}" for q in p.each_point_hull()) + "}")
        row.append(" ".join(cells) or ".")
    print(case + "\t" + "\t".join(row))
