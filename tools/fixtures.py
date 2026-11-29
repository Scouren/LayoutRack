"""Semantic fixtures: one GDS where each case's right answer follows from how it is built.

    klayout -b -r tools/fixtures.py -rd out=DIR

Writes DIR/fixtures.gds (top cell `top`, dbu 1 nm) and DIR/cases.json
({case: [x0, y0, x1, y1]} in nm, the region a marker of that case falls in).

Layers: 68/20 is sky130 met1, so Magic's and KLayout's sky130 decks read it as
met1 (limits: width 140, space 140, area 0.083 um2). 1/0 and 2/0 are neutral
outer/inner layers for enclosure (limit 60), which sky130 decks ignore.
"""
import json
import os

import pya

M1, OUTER, INNER = (68, 20), (1, 0), (2, 0)
PITCH = 10_000  # nm between case origins: far beyond any rule's reach


def rect(x0, y0, x1, y1):
    return [(x0, y0), (x1, y0), (x1, y1), (x0, y1)]


# Each case: name -> list of (layer, points) in nm, local to the case origin.
CASES = {
    # width, limit 140
    "w.at": [(M1, rect(0, 0, 140, 1000))],
    "w.below": [(M1, rect(0, 0, 130, 1000))],
    "w.diag45.pass": [(M1, [(0, 0), (200, 0), (1200, 1000), (1000, 1000)])],  # normal width 141.4
    "w.diag45.fail": [(M1, [(0, 0), (190, 0), (1190, 1000), (1000, 1000)])],  # normal width 134.4
    # rectangles turned 45 degrees (right-angle corners, unlike the bars above whose ends are acute)
    "w.rot45.pass": [(M1, [(0, 0), (1000, 1000), (900, 1100), (-100, 100)])],  # width 141.4
    "w.rot45.fail": [(M1, [(0, 0), (1000, 1000), (905, 1095), (-95, 95)])],  # width 134.4
    "s.rot45.pass": [(M1, [(0, 0), (1000, 1000), (800, 1200), (-200, 200)]),
                     (M1, [(300, -300), (1300, 700), (1100, 900), (100, -100)])],  # normal gap 141.4
    "s.rot45.fail": [(M1, [(0, 0), (1000, 1000), (800, 1200), (-200, 200)]),
                     (M1, [(295, -295), (1295, 705), (1095, 905), (95, -95)])],  # normal gap 134.4
    "w.acute": [(M1, [(0, 0), (3000, 0), (3000, 1200)])],  # 21.8 degree tip
    "w.L": [(M1, [(0, 0), (1000, 0), (1000, 140), (140, 140), (140, 1000), (0, 1000)])],
    "w.ring": [(M1, "ring")],  # outer 1000, hole 720: ring width 140
    # space, limit 140
    "s.at": [(M1, rect(0, 0, 300, 1000)), (M1, rect(440, 0, 740, 1000))],
    "s.below": [(M1, rect(0, 0, 300, 1000)), (M1, rect(430, 0, 730, 1000))],
    "s.diag.100": [(M1, rect(0, 0, 400, 400)), (M1, rect(500, 500, 900, 900))],  # euclid 141.4, square 100
    "s.diag.90": [(M1, rect(0, 0, 400, 400)), (M1, rect(490, 490, 890, 890))],  # euclid 127.3
    "s.diag.exact": [(M1, rect(0, 0, 400, 400)), (M1, rect(484, 512, 884, 912))],  # 84,112: euclid exactly 140
    "s.diag.exact-1": [(M1, rect(0, 0, 400, 400)), (M1, rect(484, 511, 884, 911))],  # 139.3
    "s.touch_edge": [(M1, rect(0, 0, 300, 1000)), (M1, rect(300, 500, 600, 1500))],
    "s.touch_point": [(M1, rect(0, 0, 400, 400)), (M1, rect(400, 400, 800, 800))],
    "s.notch.below": [(M1, [(0, 0), (700, 0), (700, 1000), (415, 1000), (415, 400), (285, 400), (285, 1000), (0, 1000)])],
    "s.notch.at": [(M1, [(0, 0), (700, 0), (700, 1000), (420, 1000), (420, 400), (280, 400), (280, 1000), (0, 1000)])],
    "s.shield": [(M1, rect(0, 0, 300, 1000)), (M1, rect(360, 0, 370, 1000)), (M1, rect(430, 0, 730, 1000))],
    "s.runlen0": [(M1, rect(0, 0, 300, 1000)), (M1, rect(430, 1000, 730, 2000))],  # corners level, gap 130
    "s.runlen-50": [(M1, rect(0, 0, 300, 1000)), (M1, rect(430, 1050, 730, 2050))],  # euclid 139.3, no projection
    "s.hier.below": "hier:130",
    "s.hier.at": "hier:140",
    # enclosure of INNER by OUTER, limit 60
    "e.at": [(OUTER, rect(0, 0, 270, 270)), (INNER, rect(60, 60, 210, 210))],
    "e.below": [(OUTER, rect(0, 0, 260, 270)), (INNER, rect(60, 60, 210, 210))],  # 50 on the right
    "e.zero": [(OUTER, rect(0, 0, 210, 270)), (INNER, rect(60, 60, 210, 210))],  # flush on the right
    "e.cross": [(OUTER, rect(0, 0, 180, 270)), (INNER, rect(60, 60, 210, 210))],  # sticks out
    "e.disjoint": [(OUTER, rect(0, 0, 270, 270)), (INNER, rect(600, 60, 750, 210))],
    # OUTER is a square with a bite out of its top right (concave vertex 600,600); INNER's
    # corner (555,555) is dx=dy=45 from it: euclid 63.6, square 45, no projection
    "e.concave": [(OUTER, [(0, 0), (1000, 0), (1000, 600), (600, 600), (600, 1000), (0, 1000)]),
                  (INNER, rect(405, 405, 555, 555))],
    # area, limit 0.083 um2 = 83000 nm2
    "a.at": [(M1, rect(0, 0, 166, 500))],
    "a.below": [(M1, rect(0, 0, 165, 500))],
}


def build(out):
    ly = pya.Layout()
    ly.dbu = 0.001
    top = ly.create_cell("top")
    unit = ly.create_cell("unit")
    li = {l: ly.layer(*l) for l in (M1, OUTER, INNER)}
    unit.shapes(li[M1]).insert(pya.Box(0, 0, 300, 1000))
    regions = {}
    for i, (name, shapes) in enumerate(CASES.items()):
        ox, oy = (i % 6) * PITCH, (i // 6) * PITCH
        if isinstance(shapes, str):  # hierarchy: unit at origin and unit rotated 180 beside it
            gap = int(shapes.split(":")[1])
            top.insert(pya.CellInstArray(unit.cell_index(), pya.Trans(ox, oy)))
            top.insert(pya.CellInstArray(unit.cell_index(), pya.Trans(pya.Trans.R180, ox + 600 + gap, oy + 1000)))
        else:
            for layer, pts in shapes:
                if pts == "ring":
                    poly = pya.Polygon(pya.Box(0, 0, 1000, 1000))
                    poly.insert_hole(pya.Box(140, 140, 860, 860))
                else:
                    poly = pya.Polygon([pya.Point(x, y) for x, y in pts])
                top.shapes(li[layer]).insert(poly.moved(ox, oy))
        regions[name] = [ox - 1000, oy - 1000, ox + 5000, oy + 5000]
    os.makedirs(out, exist_ok=True)
    ly.write(os.path.join(out, "fixtures.gds"))
    with open(os.path.join(out, "cases.json"), "w") as f:
        json.dump(regions, f, indent=1)


build(out)  # noqa: F821  (`out` comes from klayout -rd out=DIR)
