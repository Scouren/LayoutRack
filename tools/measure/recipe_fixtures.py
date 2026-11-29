"""Phase 2 prep: one GDS of cases for each Magic DRC construct sky130A.tech uses.

    klayout -b -r tools/measure/recipe_fixtures.py -rd out=DIR

Writes DIR/recipes.gds (top cell `top`, dbu 1 nm) and DIR/recipe_cases.json
({case: [x0, y0, x1, y1]} in nm). Case names are `<construct>.<case>`; the
construct prefixes and the rule each one tests are in docs/dev/klayout-recipes.md.
Every coordinate is on Magic's 5 nm sky130 grid. Cases sit PITCH apart.
"""
import json
import os

import pya

L = {  # GDS layer numbers from the cifinput `calma` lines of sky130A.tech
    "nwell": (64, 20), "diff": (65, 20), "tap": (65, 44), "poly": (66, 20),
    "nsdm": (93, 44), "cont": (66, 44), "psdm": (94, 20), "li": (67, 20), "mcon": (67, 44),
    "m1": (68, 20), "via2": (69, 44), "m2": (69, 20), "m3": (70, 20),
    "capm": (89, 44), "rdl": (74, 20), "glass": (76, 20),
}
PITCH = 80_000  # nm; the largest rule reach (rdl.3, 10.75 um) is far below it


def R(x0, y0, x1, y1):
    return [(x0, y0), (x1, y0), (x1, y1), (x0, y1)]


def ring(o, i):
    return ("ring", o, i)


def via2_at(x, y):  # a 200 nm via2 cut with its met2 pad
    return [("via2", R(x, y, x + 200, y + 200)), ("m2", R(x - 100, y - 100, x + 300, y + 300))]


# mimcap 2720 x 2720 in a met3 plate (capm.3 surround 140); via2 cut 200 x 200, whose
# Magic tile (cifinput `grow 40`) is 280 x 280: tile-to-capm = cut-to-capm - 40.
ILLEGAL_BASE = [("m3", R(0, 0, 4000, 4000)), ("capm", R(140, 140, 2000, 2860))]
# mimcap 2000 x 2000; plate surround 140 (or flush on the right/top); unrelated met3 bar.
SOK_PLATE = [("m3", R(0, 0, 2280, 2280)), ("capm", R(140, 140, 2140, 2140))]
SOK_FLUSH = [("m3", R(0, 0, 2140, 2280)), ("capm", R(140, 140, 2140, 2140))]
SOK_CORNER = [("m3", R(0, 0, 2140, 2140)), ("capm", R(140, 140, 2140, 2140))]
# nsd tap (tap + nsdm in nwell), poly 150 wide beside it
NSD = [("nwell", R(-1000, -1000, 3000, 3000)), ("tap", R(0, 0, 1000, 1000)), ("nsdm", R(0, 0, 1000, 1000))]
CUT = [("mcon", R(0, 0, 170, 170)), ("li", R(-80, -80, 250, 250))]
CUT2 = [("mcon", R(0, 0, 170, 170)), ("mcon", R(360, 0, 530, 170)), ("li", R(-80, -80, 610, 250))]  # gap 190: one Magic tile
NFET = [("diff", R(0, 0, 1000, 1000)), ("nsdm", R(-200, -200, 1200, 1200))]
NDIFF = [("diff", R(0, 0, 1000, 500)), ("nsdm", R(0, 0, 1000, 500))]
TAPC = [("cont", R(400, 400, 570, 570)), ("li", R(320, 320, 650, 650))]  # a licon on the tap
GLASS = [("glass", R(0, 0, 10000, 10000))]


def psd(*pts):
    return [("tap", pts), ("psdm", pts)]


def pdiff(*box):
    return [("diff", R(*box)), ("psdm", R(*box))]


def nsd_(*box):
    return [("tap", R(*box)), ("nsdm", R(*box))]


def ndiff(*box):
    return [("diff", R(*box)), ("nsdm", R(*box))]


NW = [("nwell", R(-1000, -1000, 3000, 2000))]
CELL_A = CUT + [("m1", R(-60, -60, 230, 230))]
CELLS = {"xa": CELL_A, "xb": CELL_A}  # two cells with the same contact

CASES = {
    # width: met1.1, `width *m1,rm1 140`
    "width.at": [("m1", R(0, 0, 140, 1000))],
    "width.below": [("m1", R(0, 0, 135, 1000))],
    "width.L": [("m1", [(0, 0), (1000, 0), (1000, 140), (140, 140), (140, 1000), (0, 1000)])],
    "width.ring": [("m1", ring((0, 0, 1000, 1000), (140, 140, 860, 860)))],
    "width.diag45": [("m1", [(0, 0), (190, 0), (1190, 1000), (1000, 1000)])],  # normal 134.4, along x 190
    "width.rot45": [("m1", [(0, 0), (1000, 1000), (905, 1095), (-95, 95)])],  # 45 deg rectangle 134.4 wide
    "width.acute": [("m1", [(0, 0), (3000, 0), (3000, 1200)])],  # 21.8 deg tip
    # the same tip 30 um up, where no other shape of its row has a vertex at its y (see the doc)
    "width.acute_iso": [("m1", [(0, 30000), (3000, 30000), (3000, 31200)])],
    "width.acute45": [("m1", [(0, 0), (2000, 0), (2000, 2000)])],  # 45 deg tip, legal angles
    "width.touch_point": [("m1", R(0, 0, 400, 400)), ("m1", R(400, 400, 800, 800))],
    # spacing touching_ok: met1.2, `spacing allm1,m1fill allm1,*obsm1,m1fill 140 touching_ok`
    "space.at": [("m1", R(0, 0, 300, 1000)), ("m1", R(440, 0, 740, 1000))],
    "space.below": [("m1", R(0, 0, 300, 1000)), ("m1", R(435, 0, 735, 1000))],
    "space.touch_edge": [("m1", R(0, 0, 300, 1000)), ("m1", R(300, 500, 600, 1500))],
    "space.diag100": [("m1", R(0, 0, 400, 400)), ("m1", R(500, 500, 900, 900))],  # euclid 141.4, square 100
    "space.diag95": [("m1", R(0, 0, 400, 400)), ("m1", R(495, 495, 895, 895))],  # euclid 134.4
    "space.diag135_40": [("m1", R(0, 0, 400, 400)), ("m1", R(535, 440, 935, 840))],  # euclid 140.8, square 135
    "space.runlen0": [("m1", R(0, 0, 300, 1000)), ("m1", R(435, 1000, 735, 2000))],
    "space.touch_point": [("m1", R(0, 0, 400, 400)), ("m1", R(400, 400, 800, 800))],
    "space.notch.at": [("m1", [(0, 0), (700, 0), (700, 1000), (420, 1000), (420, 400), (280, 400), (280, 1000), (0, 1000)])],
    "space.notch.below": [("m1", [(0, 0), (700, 0), (700, 1000), (420, 1000), (420, 400), (285, 400), (285, 1000), (0, 1000)])],
    "space.shield": [("m1", R(0, 0, 300, 1000)), ("m1", R(360, 0, 375, 1000)), ("m1", R(435, 0, 735, 1000))],
    "space.rot45": [("m1", [(0, 0), (1000, 1000), (800, 1200), (-200, 200)]),
                    ("m1", [(295, -295), (1295, 705), (1095, 905), (95, -95)])],  # normal gap 134.4
    # spacing touching_illegal: capm.8, `spacing via2 *mimcap 100 touching_illegal`
    "illegal.at": ILLEGAL_BASE + via2_at(2140, 1400),  # tile 100 from capm
    "illegal.below": ILLEGAL_BASE + via2_at(2135, 1400),  # 95
    "illegal.touch": ILLEGAL_BASE + via2_at(2040, 1400),  # tile abuts capm
    "illegal.overlap": ILLEGAL_BASE + via2_at(1990, 1400),
    "illegal.inside": ILLEGAL_BASE + via2_at(1000, 1400),
    "illegal.diag75": ILLEGAL_BASE + via2_at(2115, 2975),  # tile corner dx = dy = 75: euclid 106
    "illegal.diag70": ILLEGAL_BASE + via2_at(2110, 2970),  # 99
    # spacing surround_ok: capm.11, `spacing *mimcap *metal3/m3 500 surround_ok`
    "sok.plate": SOK_PLATE,
    "sok.beyond500": SOK_PLATE + [("m3", R(2640, 0, 3140, 2280))],  # 500 from capm, 360 from its plate
    "sok.beyond495": SOK_PLATE + [("m3", R(2635, 0, 3135, 2280))],
    "sok.flush500": SOK_FLUSH + [("m3", R(2640, 0, 3140, 2280))],
    "sok.flush495": SOK_FLUSH + [("m3", R(2635, 0, 3135, 2280))],
    "sok.diag355": SOK_CORNER + [("m3", R(2495, 2495, 2995, 2995))],  # euclid 502, square 355
    "sok.diag350": SOK_CORNER + [("m3", R(2490, 2490, 2990, 2990))],  # 495
    # spacing corner_ok: poly.5, `spacing allpolynonfet,polyfill *nsd 55 corner_ok var,varhvt,corenvar`
    "cok.at": NSD + [("poly", R(1055, 0, 1205, 1000))],
    "cok.below": NSD + [("poly", R(1050, 0, 1200, 1000))],
    "cok.touch": NSD + [("poly", R(1000, 0, 1150, 1000))],
    "cok.cross": NSD + [("poly", R(400, -300, 550, 1300))],  # forms var where it crosses
    "cok.end": NSD + [("poly", R(400, 700, 550, 1300))],  # ends inside the tap
    "cok.diag40": NSD + [("poly", R(1040, 1040, 1190, 1500))],  # euclid 56.6, square 40
    "cok.diag35": NSD + [("poly", R(1035, 1035, 1185, 1500))],  # 49.5
    # surround absence_illegal: met1.4, `surround mcon/m1 *met1 30 absence_illegal`
    "sur.at": CUT + [("m1", R(-30, -30, 200, 200))],
    "sur.below": CUT + [("m1", R(-30, -30, 195, 200))],
    "sur.zero": CUT + [("m1", R(-30, -30, 170, 200))],
    "sur.absent": CUT,
    "sur.partial": CUT + [("m1", R(85, -30, 200, 200))],
    "sur.array": CUT2 + [("m1", R(-30, -30, 560, 200))],
    "sur.concave": CUT + [("m1", [(-300, -300), (500, -300), (500, 195), (195, 195), (195, 500), (-300, 500)])],  # 25, 25: euclid 35.4
    "sur.concave20": CUT + [("m1", [(-300, -300), (500, -300), (500, 190), (190, 190), (190, 500), (-300, 500)])],  # 20, 20: euclid 28.3
    # met1 corner cut at 45 deg (x + y = 375): 24.7 normal to the cut corner, 35 along x and y
    "sur.chamfer": CUT + [("m1", [(-30, -30), (230, -30), (230, 145), (145, 230), (-30, 230)])],
    # surround directional: met1.5, `surround mcon/m1 *met1 60 directional`
    "dir.lr": CUT + [("m1", R(-60, -30, 230, 200))],
    "dir.tb": CUT + [("m1", R(-30, -60, 200, 230))],
    "dir.adj": CUT + [("m1", R(-60, -30, 200, 230))],
    "dir.three": CUT + [("m1", R(-60, -60, 230, 200))],
    "dir.all30": CUT + [("m1", R(-30, -30, 200, 200))],
    "dir.lr_below": CUT + [("m1", R(-60, -30, 225, 200))],
    "dir.tb0": CUT + [("m1", R(-60, 0, 230, 170))],
    "dir.array": CUT2 + [("m1", R(-60, -30, 590, 200))],
    # surround absence_ok: rdl.3, `surround glass metrdl 10750 absence_ok`
    "aok.absent": GLASS,
    "aok.at": GLASS + [("rdl", R(-10750, -10750, 20750, 20750))],
    "aok.below": GLASS + [("rdl", R(-10750, -10750, 20700, 20750))],
    "aok.partial": GLASS + [("rdl", R(5000, -10750, 30000, 20750))],
    # overhang: poly.8, `overhang *poly allfetsstd,allfetsspecial 130`
    "ovh.at": NFET + [("poly", R(425, -130, 575, 1130))],
    "ovh.below": NFET + [("poly", R(425, -130, 575, 1125))],
    "ovh.zero": NFET + [("poly", R(425, -130, 575, 1000))],
    "ovh.inside": NFET + [("poly", R(425, -130, 575, 800))],
    # extend: diff/tap.4, `extend *psd *ndiff 290`
    "ext.at": NDIFF + psd(*R(1000, 0, 1290, 500)),
    "ext.below": NDIFF + psd(*R(1000, 0, 1285, 500)),
    "ext.alone": psd(*R(0, 0, 285, 500)),
    "ext.step": NDIFF + psd((1000, 0), (1290, 0), (1290, 250), (1200, 250), (1200, 500), (1000, 500)),
    "ext.corner": NDIFF + psd(*R(1000, 500, 1200, 700)),
    "ext.tall": NDIFF + psd(*R(1000, -500, 1290, 1000)),
    # edge4way, no corner extension: diff/tap.5, `edge4way (*pdiff)/a (*nsd)/a 400 ~(*pdiff)/a 0 0`
    "e4.at": NW + pdiff(0, 0, 500, 500) + nsd_(500, 0, 900, 500) + pdiff(900, 0, 1400, 500),
    "e4.below": NW + pdiff(0, 0, 500, 500) + nsd_(500, 0, 895, 500) + pdiff(895, 0, 1395, 500),
    "e4.single": NW + pdiff(0, 0, 500, 500) + nsd_(500, 0, 700, 500),
    "e4.beyond": NW + pdiff(0, 0, 500, 500) + nsd_(500, 0, 700, 500) + pdiff(850, 0, 1350, 500),
    "e4.corner": NW + pdiff(0, 0, 500, 500) + nsd_(500, 0, 800, 500) + pdiff(850, 550, 1350, 1050),
    # edge4way with corner extension: psd.5b, `edge4way (*psd)/a ~(*ndiff,*psd)/a 125 ~(*ndiff)/a (*ndiff)/a 125`
    "e4c.flush": ndiff(0, 0, 500, 500) + psd(*R(500, 0, 1000, 500)),
    "e4c.step50": ndiff(0, 0, 500, 550) + psd(*R(500, 0, 1000, 500)),
    "e4c.step300": ndiff(0, 0, 500, 800) + psd(*R(500, 0, 1000, 500)),
    "e4c.psdup": ndiff(0, 0, 500, 500) + psd(*R(500, 0, 1000, 800)),
    "e4c.gap100": ndiff(0, 0, 500, 500) + psd(*R(600, 0, 1100, 500)),
    "e4c.gap130": ndiff(0, 0, 500, 500) + psd(*R(630, 0, 1130, 500)),
    "e4c.diag100": ndiff(0, 0, 500, 500) + psd(*R(600, 600, 1100, 1100)),  # euclid 141, square 100
    "e4c.diag80": ndiff(0, 0, 500, 500) + psd(*R(580, 580, 1080, 1080)),  # euclid 113
    # area: met1.6, `area allm1,*obsm1 83000 140`
    "area.at": [("m1", R(0, 0, 200, 415))],
    "area.below": [("m1", R(0, 0, 200, 410))],
    "area.L": [("m1", [(0, 0), (400, 0), (400, 150), (200, 150), (200, 265), (0, 265)])],  # 83000
    "area.L_below": [("m1", [(0, 0), (400, 0), (400, 150), (200, 150), (200, 260), (0, 260)])],  # 82000
    "area.touch2": [("m1", R(0, 0, 200, 250)), ("m1", R(200, 0, 400, 250))],  # 50000 + 50000
    "area.kiss": [("m1", R(0, 0, 250, 250)), ("m1", R(250, 250, 500, 500))],  # 62500 each, one corner
    # angles: x.3a, `angles allm1,m1fill 45`; x.2, `angles *locali,rli 90`
    "ang.m1_45": [("m1", [(0, 0), (1000, 0), (1000, 500), (500, 1000), (0, 1000)])],
    "ang.m1_22": [("m1", [(0, 0), (1000, 0), (1000, 600), (0, 1000)])],
    "ang.m1_tip45": [("m1", [(0, 0), (2000, 0), (2000, 2000)])],
    "ang.li_45": [("li", [(0, 0), (1000, 0), (1000, 500), (500, 1000), (0, 1000)])],
    "ang.li_90": [("li", R(0, 0, 1000, 1000))],
    # widespacing: met1.3b, `widespacing allm1 3005 allm1,*obsm1,m1fill 280 touching_ok`
    "wsp.at": [("m1", R(0, 0, 3010, 3010)), ("m1", R(3290, 0, 3590, 3010))],
    "wsp.below": [("m1", R(0, 0, 3010, 3010)), ("m1", R(3285, 0, 3585, 3010))],
    "wsp.w3005": [("m1", R(0, 0, 3005, 3005)), ("m1", R(3280, 0, 3580, 3005))],
    "wsp.w3000": [("m1", R(0, 0, 3000, 3000)), ("m1", R(3275, 0, 3575, 3000))],
    "wsp.arm": [("m1", R(0, 0, 3010, 3010)), ("m1", R(3010, 0, 5010, 300)), ("m1", R(3300, 575, 5010, 875))],
    "wsp.diag200": [("m1", R(0, 0, 3010, 3010)), ("m1", R(3210, 3210, 3710, 3710))],  # euclid 283, square 200
    "wsp.diag195": [("m1", R(0, 0, 3010, 3010)), ("m1", R(3205, 3205, 3705, 3705))],  # 275.8
    # cifspacing: met1.3a, `cifspacing m1_large_halo m1_large_halo 280 touching_ok`
    "csp.at": [("m1", R(0, 0, 3010, 3010)), ("m1", R(1000, 3010, 1200, 4010)), ("m1", R(1480, 3010, 1680, 4010))],
    "csp.below": [("m1", R(0, 0, 3010, 3010)), ("m1", R(1000, 3010, 1200, 4010)), ("m1", R(1475, 3010, 1675, 4010))],
    "csp.small": [("m1", R(0, 0, 2990, 2990)), ("m1", R(1000, 2990, 1200, 3990)), ("m1", R(1475, 2990, 1675, 3990))],
    "csp.diag200": [("m1", R(0, 0, 3010, 3010)), ("m1", R(2610, 3010, 2810, 4010)), ("m1", R(3010, 2610, 4010, 2810))],
    "csp.diag195": [("m1", R(0, 0, 3010, 3010)), ("m1", R(2615, 3010, 2815, 4010)), ("m1", R(3010, 2615, 4010, 2815))],
    # cifmaxwidth bend_illegal: met1.7, `cifmaxwidth m1_hole_empty 0 bend_illegal`
    "cmw.at": [("m1", ring((0, 0, 1000, 1000), (300, 300, 650, 700)))],  # hole 140000 nm2
    "cmw.below": [("m1", ring((0, 0, 1000, 1000), (300, 300, 645, 700)))],  # 138000
    "cmw.above": [("m1", ring((0, 0, 1000, 1000), (300, 300, 655, 700)))],  # 142000
    # cifmaxwidth bend_illegal: licon.16, `cifmaxwidth tap_missing_licon 0 bend_illegal`
    "cmw2.bare": NSD,
    "cmw2.contact": NSD + TAPC,
    "cmw2.joined": NSD + TAPC + nsd_(1000, 0, 2000, 500),  # second tap abuts the contacted one
    "cmw2.kiss": NSD + TAPC + nsd_(1000, 1000, 1500, 1500),  # second tap touches it at a corner
    "cmw2.var": NSD + TAPC + [("poly", R(700, -300, 850, 1300))],  # contacted tap with a poly crossing
    "cmw2.beside": NSD + [("cont", R(1100, 400, 1270, 570)), ("li", R(1020, 320, 1350, 650))],  # licon off the tap
    # exact_overlap: `exact_overlap mcon/li`; two cells with the same contact
    "xov.single": [("inst", "xa", 0, 0)],
    "xov.exact": [("inst", "xa", 0, 0), ("inst", "xb", 0, 0)],
    "xov.partial": [("inst", "xa", 0, 0), ("inst", "xb", 85, 0)],
    "xov.abut": [("inst", "xa", 0, 0), ("inst", "xb", 170, 0)],
    "xov.flat_abut": [("mcon", R(0, 0, 170, 170)), ("mcon", R(170, 0, 340, 170)), ("li", R(-80, -80, 420, 250)),
                      ("m1", R(-60, -60, 400, 230))],
    # rect_only: capm.7, `rect_only *mimcap`
    "rect.ok": [("m3", R(-140, -140, 2140, 2140)), ("capm", R(0, 0, 2000, 2000))],
    "rect.L": [("m3", R(-140, -140, 2140, 2140)), ("capm", [(0, 0), (2000, 0), (2000, 1000), (1000, 1000), (1000, 2000), (0, 2000)])],
    "rect.m3L": [("m3", [(-140, -140), (2140, -140), (2140, 1000), (1000, 1000), (1000, 2140), (-140, 2140)]),
                 ("capm", R(0, 0, 2000, 2000))],  # capm a rectangle, mimcap (met3 and capm) an L
    "rect.chamfer": [("m3", R(-140, -140, 2140, 2140)), ("capm", [(0, 0), (2000, 0), (2000, 1500), (1500, 2000), (0, 2000)])],
}


def build(out):
    ly = pya.Layout()
    ly.dbu = 0.001
    top = ly.create_cell("top")
    li = {n: ly.layer(*l) for n, l in L.items()}
    cells = {}
    for name, shapes in CELLS.items():
        c = cells[name] = ly.create_cell(name)
        for layer, pts in shapes:
            c.shapes(li[layer]).insert(pya.Polygon([pya.Point(x, y) for x, y in pts]))
    regions = {}
    for i, (name, shapes) in enumerate(CASES.items()):
        ox, oy = (i % 10) * PITCH, (i // 10) * PITCH
        for item in shapes:
            if item[0] == "inst":
                _, cell, dx, dy = item
                top.insert(pya.CellInstArray(cells[cell].cell_index(), pya.Trans(ox + dx, oy + dy)))
                continue
            layer, pts = item
            if pts[0] == "ring":
                poly = pya.Polygon(pya.Box(*pts[1]))
                poly.insert_hole(pya.Box(*pts[2]))
            else:
                poly = pya.Polygon([pya.Point(x, y) for x, y in pts])
            top.shapes(li[layer]).insert(poly.moved(ox, oy))
        q = PITCH // 4
        regions[name] = [ox - q, oy - q, ox + 3 * q, oy + 3 * q]
    os.makedirs(out, exist_ok=True)
    ly.write(os.path.join(out, "recipes.gds"))
    with open(os.path.join(out, "recipe_cases.json"), "w") as f:
        json.dump(regions, f, indent=1)


build(out)  # noqa: F821  (`out` comes from klayout -rd out=DIR)
