"""Measure what a Magic cifoutput operation does: a GDS of cases on met1, Magic's own output.

    nix develop .#check -c klayout -b -r tools/measure/cif_probe.py -rd out=DIR -rd set=NAME

Builds a copy of sky130A.tech with one extra cifoutput style, `probe`, whose layers are the
`PROBES[set]` below (each a list of op lines on `m1`), writes the cases of `CASES[set]` as a GDS
(met1 is 68/20), has Magic read it and `gds write` it with that style, and prints, per case and
probe, the polygons of the output layer (merged, in nm). docs/verification.md 18 quotes the tables.
Every coordinate is on Magic's 5 nm grid; cases sit PITCH apart.
"""
import os
import subprocess
import sys

import pya

out = os.path.abspath(globals().get("out") or ".")  # noqa: F821  (-rd out=DIR)
which = globals().get("set") or "grow_min"  # noqa: F821  (-rd set=NAME)
os.makedirs(out, exist_ok=True)
TECH = os.path.join(os.environ.get("PDK_ROOT", os.path.expanduser("~/.volare")), "sky130A/libs.tech/magic/sky130A.tech")
SCALE = globals().get("scale") or "10"  # noqa: F821  (-rd scale=NM, the style's scalefactor)
GRID = globals().get("grid") or "5"  # noqa: F821  (-rd grid=NM, the style's gridlimit)
PITCH = 30_000
DIFF = bool(globals().get("diff"))  # noqa: F821  (-rd diff=1: print only what the probe added to the case)
M1 = (68, 20)
HVI = (75, 20)
BOUND = (235, 4)


def R(x0, y0, x1, y1):
    return [(x0, y0), (x1, y0), (x1, y1), (x0, y1)]


def m1(*boxes):
    return [("m1", R(*b)) for b in boxes]


# ---- the probes: name -> op lines on the types listed first ----
PROBES = {
    "bridge_overlap": {"b380_380": ("m1", ["bridge 380 380"]), "b700_600": ("m1", ["bridge 700 600"]),
                       "b270_270": ("m1", ["bridge 270 270"]), "b380_200": ("m1", ["bridge 380 200"])},
    "hints": {"hint": ("", ["mask-hints HVI"]), "hint_or": ("m1", ["mask-hints HVI"])},
    "bridge_sweep": {"b380_380": ("m1", ["bridge 380 380"]), "b380_200": ("m1", ["bridge 380 200"]), "b380_600": ("m1", ["bridge 380 600"]), "b700_600": ("m1", ["bridge 700 600"]), "b270_270": ("m1", ["bridge 270 270"])},
    "grow_min_840": {"gm840": ("m1", ["grow-min 840"]), "gm1270": ("m1", ["grow-min 1270"]), "gm410": ("m1", ["grow-min 410"])},
    "grow_min_sweep": {"gm400": ("m1", ["grow-min 400"])},
    "grow_min": {
        "gm400": ("m1", ["grow-min 400"]),
        "gm1000": ("m1", ["grow-min 1000"]),
    },
    "bridge": {
        "br380_380": ("m1", ["bridge 380 380"]),
        "br500_300": ("m1", ["bridge 500 300"]),
        "br300_500": ("m1", ["bridge 300 500"]),
    },
}

SWEEP = {}
for _w in range(300, 411, 5):
    SWEEP[f"w{_w}"] = m1((0, 0, _w, 1000))
    SWEEP[f"w{_w}o5"] = m1((5, 0, 5 + _w, 1000))
    SWEEP[f"h{_w}"] = m1((0, 0, 1000, _w))
    SWEEP[f"h{_w}o5"] = m1((0, 5, 1000, 5 + _w))

SWEEP2 = {}
for _w in (700, 705, 710, 715, 720, 800, 805, 810, 815, 820, 825, 830, 835, 840, 845):
    for _o in (0, 5, 10, 15, 20):
        SWEEP2[f"w{_w}o{_o}"] = m1((_o, 0, _o + _w, 1000))

def facing(g, o, a=(0, 0, 500, 2000), w=500, h=2000):
    """A on the left; B `g` to its right and `o` of its length facing A (overlap)."""
    return m1(a, (a[2] + g, a[3] - o, a[2] + g + w, a[3] - o + h))


BR = {}
for _g in (100, 200, 300, 370):
    for _o in (0, 50, 100, 150, 200, 250, 300, 350, 370):
        BR[f"g{_g}o{_o}"] = facing(_g, _o)

OV = {}
for _ox, _oy in ((50, 50), (100, 100), (200, 200), (100, 300), (300, 100), (370, 370), (380, 380), (450, 450),
                  (150, 350), (590, 590), (0, 0)):
    OV[f"c{_ox}_{_oy}"] = m1((0, 0, 500, 500), (500 - _ox, 500 - _oy, 1000 - _ox, 1000 - _oy))
# an L and a box at its inside corner, a T, a chain of three overlapping boxes
OV["L_box"] = m1((0, 0, 1000, 300), (0, 0, 300, 1000), (900, 900, 1400, 1400))
OV["T_box"] = m1((0, 0, 1500, 300), (600, 0, 900, 1000), (1000, 900, 1500, 1400))
OV["chain"] = m1((0, 0, 500, 500), (400, 400, 900, 900), (800, 800, 1300, 1300))

CASES = {
    "bridge_overlap": OV,
    "hints": {
        "hvi_box": [("hvi", R(0, 0, 1000, 1000))],
        "hvi_poly": [("hvi", [(0, 0), (1000, 0), (1000, 500), (500, 500), (500, 1000), (0, 1000)])],
        "hvi_and_m1": [("hvi", R(0, 0, 1000, 1000)), ("m1", R(2000, 0, 3000, 1000))],
        "m1_only": m1((0, 0, 1000, 1000)),
    },
    "bridge_sweep": BR,
    "grow_min_sweep": SWEEP,
    "grow_min_840": SWEEP2,
    "grow_min": {
        "thin": m1((0, 0, 100, 1000)),
        "wide": m1((0, 0, 600, 1000)),
        "at": m1((0, 0, 400, 1000)),
        "below": m1((0, 0, 395, 1000)),
        "sq_small": m1((0, 0, 100, 100)),
        "odd": m1((0, 0, 105, 1000)),
        "bar_h": m1((0, 0, 1000, 100)),
        "thin_wide": m1((0, 0, 100, 600)),
        "L": m1((0, 0, 100, 1000), (0, 0, 1000, 600)),
        "T": m1((450, 0, 550, 1000), (0, 1000, 1000, 1600)),
        "twin": m1((0, 0, 100, 1000), (200, 0, 300, 1000)),
        "twin_touch": m1((0, 0, 100, 1000), (100, 0, 200, 1000)),
        "ring": [("m1", ("ring", (0, 0, 1000, 1000), (100, 100, 900, 900)))],
        "neighbour": m1((0, 0, 100, 1000), (150, 0, 750, 1000)),
        "step": m1((0, 0, 100, 1000), (100, 0, 700, 400)),
    },
    "bridge": {
        "gap300": m1((0, 0, 500, 1000), (800, 0, 1300, 1000)),
        "gap380": m1((0, 0, 500, 1000), (880, 0, 1380, 1000)),
        "gap385": m1((0, 0, 500, 1000), (885, 0, 1385, 1000)),
        "gap375": m1((0, 0, 500, 1000), (875, 0, 1375, 1000)),
        "gap300v": m1((0, 0, 1000, 500), (0, 800, 1000, 1300)),
        "ovl300": m1((0, 0, 500, 1000), (800, 700, 1300, 1700)),
        "ovl380": m1((0, 0, 500, 1000), (800, 620, 1300, 1620)),
        "ovl400": m1((0, 0, 500, 1000), (800, 600, 1300, 1600)),
        "ovl200": m1((0, 0, 500, 1000), (800, 800, 1300, 1800)),
        "ovl450": m1((0, 0, 500, 1000), (800, 550, 1300, 1550)),
        "ovl600": m1((0, 0, 500, 1000), (800, 400, 1300, 1400)),
        "ovl500": m1((0, 0, 500, 1000), (800, 500, 1300, 1500)),
        "corner": m1((0, 0, 500, 500), (800, 800, 1300, 1300)),
        "short_a": m1((0, 0, 500, 300), (800, 0, 1300, 1000)),
        "three": m1((0, 0, 500, 1000), (800, 0, 1300, 1000), (1600, 0, 2100, 1000)),
        "tall_then": m1((0, 0, 500, 1000), (800, 0, 1300, 1000), (0, 1300, 1300, 1800)),
        "touching": m1((0, 0, 500, 1000), (500, 0, 1000, 1000)),
        "L_gap": m1((0, 0, 500, 1000), (800, 0, 1300, 400), (800, 400, 1000, 1000)),
    },
}


def add_ring(top, layer, outer, inner):
    r = pya.Region(pya.Box(*outer)) - pya.Region(pya.Box(*inner))
    top.shapes(layer).insert(r)


def build(cases, path):
    ly = pya.Layout()
    ly.dbu = 0.001
    top = ly.create_cell("top")
    idx = {n: ly.layer(*n) for n in (M1, HVI, BOUND)}
    boxes = {}
    for i, (name, shapes) in enumerate(cases.items()):
        dx, dy = (i % 8) * PITCH, (i // 8) * PITCH
        boxes[name] = (dx - 2000, dy - 2000, dx + PITCH - 4000, dy + PITCH - 4000, dx, dy)
        for lname, g in shapes:
            if lname in ("hvi", "bound"):
                top.shapes(idx[HVI if lname == "hvi" else BOUND]).insert(pya.Polygon([pya.Point(x + dx, y + dy) for x, y in g]))
            elif lname == "m1":
                if isinstance(g, tuple) and g[0] == "ring":
                    o, n = g[1], g[2]
                    r = pya.Region(pya.Box(*o)) - pya.Region(pya.Box(*n))
                    r.move(dx, dy)
                    top.shapes(idx[M1]).insert(r)
                else:
                    p = pya.Polygon([pya.Point(x + dx, y + dy) for x, y in g])
                    top.shapes(idx[M1]).insert(p)
    ly.write(path)
    open(os.path.join(os.path.dirname(path), "cases.txt"), "w").write("\n".join(cases) + "\n")
    return boxes


def probe_tech(probes, dst):
    text = open(TECH).read()
    lines = []
    for i, (name, (types, ops)) in enumerate(probes.items()):
        lines.append(f" layer P{i}_{name} {types}")
        lines += [f"\t{o}" for o in ops]
        lines.append(f"\tcalma {200 + i} 0")
    block = f"style probe\n scalefactor {SCALE} nanometers\n options calma-permissive-labels\n gridlimit {GRID}\n" + "\n".join(lines) + "\n\n"
    a = text.index("cifoutput\n")
    b = text.index("\nstyle drc\n", a) + 1
    open(dst, "w").write(text[:b] + block + text[b:])


def run():
    probes, cases = PROBES[which], CASES[which]
    fix = os.path.join(out, f"{which}.gds")
    boxes = build(cases, fix)
    tech = os.path.join(out, "probe.tech")
    probe_tech(probes, tech)
    tcl = os.path.join(out, "probe.tcl")
    open(tcl, "w").write(
        "set scalefac [tech lambda]\nif {[lindex $scalefac 1] < 2} { scalegrid 1 2 }\n" + f"gds read {fix}\nload top\nselect top cell\ncif ostyle probe\ngds write {out}/{which}_out.gds\nquit -noprompt\n")
    subprocess.run(["magic", "-dnull", "-noconsole", "-rcfile", "/dev/null", "-T", tech, tcl],
                   check=True, stdout=open(os.path.join(out, "magic.log"), "w"), stderr=subprocess.STDOUT)
    ly = pya.Layout()
    ly.read(f"{out}/{which}_out.gds")
    top = ly.top_cell()
    src = pya.Layout()
    src.read(fix)
    drawn = pya.Region(src.top_cell().begin_shapes_rec(src.layer(*M1))).merged()
    print("case\t" + "\t".join(probes))
    for case, (x0, y0, x1, y1, ox, oy) in boxes.items():
        row = []
        for i in range(len(probes)):
            li = ly.find_layer(200 + i, 0)
            reg = pya.Region(top.begin_shapes_rec(li)) if li is not None else pya.Region()
            reg = reg.merged() & pya.Region(pya.Box(x0, y0, x1, y1))
            if DIFF:
                reg = reg - drawn
            row.append(" ".join(poly_str(p, ox, oy) for p in reg.each()) or ".")
        print(case + "\t" + "\t".join(row))


def poly_str(p, ox, oy):
    if p.is_box():
        b = p.bbox()
        return f"[{b.left - ox},{b.bottom - oy} {b.right - ox},{b.top - oy}]"
    return "{" + ";".join(f"{q.x - ox},{q.y - oy}" for q in p.each_point_hull()) + "}"


run()
