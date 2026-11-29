"""The Magic -> KLayout audit fixture: one GDS of sky130 DRC cases, top cell `cases`.

    klayout -b -r tools/make_audit_fixture.py -rd out=python/fixtures/sky130_drc_cases.gds
    klayout -b -r tools/make_audit_fixture.py -rd out=DIR/all.gds -rd every=1 -rd regions=DIR/cases.json

The cases are tools/measure/recipe_fixtures.py's (one per Magic construct sky130A.tech
uses) and the met1 cases of tools/fixtures.py (phase 0, prefixed `p0.`), each on Magic's
5 nm grid (a case with any other coordinate is left out), 80 um apart, dbu 1 nm.

Without `every`, the cases in EXCLUDED are left out: on each, the two decks flag the same
case but `layoutrack.compare` cannot pair the markers, or they differ in a way a report
row of the translation explains (docs/verification.md 7 lists each). What remains is
python/fixtures/sky130_drc_cases.gds, on which test_layoutrack.Audit needs `diff.agree`.
`regions` writes {case: [x0, y0, x1, y1]} in nm, the area a marker of that case falls in.
"""
import json
import os

import pya

HERE = os.path.dirname(os.path.abspath(__file__))
PITCH = 80_000
GRID = 5

# case -> why it is not in the test fixture (tools/measure/audit_magic_klayout.sh measures them all)
_AXIS = "45-degree geometry or an acute tip: KLayout flags more (conservative row)"
_SPLIT = "Magic boxes the missing surround outside the cut, KLayout marks the cut: same case, no pairing"
_METRIC = "a diagonal at the limit: the test reads the tech file without its rc, so the deck measures square"
EXCLUDED = {
    **dict.fromkeys(["width.diag45", "width.rot45", "width.acute", "width.acute_iso", "space.rot45", "sur.chamfer",
                     "p0.w.diag45.fail", "p0.w.rot45.fail", "p0.s.rot45.fail", "p0.w.acute"], _AXIS),
    **dict.fromkeys(["sur.at", "sur.below", "sur.zero", "sur.partial", "sur.array", "dir.adj",
                     "dir.all30", "dir.lr_below"], _SPLIT),
    **dict.fromkeys(["space.diag100", "space.diag135_40", "illegal.diag75", "sok.diag355", "cok.diag40",
                     "sur.concave", "wsp.diag200", "csp.diag200", "p0.s.diag.100"], _METRIC),
    "cmw.below": "met1.7: Magic's `close` fills no hole, KLayout's does (conservative row)",
    "xov.partial": "exact_overlap is not written yet (unsupported row)",
    "xov.abut": "exact_overlap is not written yet (unsupported row)",
}


def load(path):
    """A fixture generator's tables, without running its build (it needs `-rd out`)."""
    src = open(path).read().rsplit("\nbuild(out)", 1)[0]
    ns = {"__file__": path}
    exec(compile(src, path, "exec"), ns)
    return ns


def on_grid(shapes):
    for item in shapes:
        if item[0] == "inst":
            if item[2] % GRID or item[3] % GRID:
                return False
            continue
        pts = item[1]
        coords = [v for b in pts[1:] for v in b] if pts[0] == "ring" else [v for p in pts for v in p]
        if any(v % GRID for v in coords):
            return False
    return True


def cases():
    rec = load(os.path.join(HERE, "measure", "recipe_fixtures.py"))
    p0 = load(os.path.join(HERE, "fixtures.py"))
    out = {}
    for name, shapes in rec["CASES"].items():
        out[name] = [(rec["L"][s[0]], s[1]) if s[0] != "inst" else s for s in shapes]
    m1 = p0["M1"]
    for name, shapes in p0["CASES"].items():
        if isinstance(shapes, str):  # hier:<gap>: a unit cell and its 180-degree copy
            gap = int(shapes.split(":")[1])
            out["p0." + name] = [("inst", "unit", 0, 0, 0), ("inst", "unit", 600 + gap, 1000, 2)]
            continue
        if any(layer != m1 for layer, _ in shapes):
            continue  # the neutral enclosure layers: no sky130 rule reads them
        out["p0." + name] = [(m1, ("ring", (0, 0, 1000, 1000), (140, 140, 860, 860)) if pts == "ring" else pts)
                             for layer, pts in shapes]
    cells = {n: [(rec["L"][l], pts) for l, pts in s] for n, s in rec["CELLS"].items()}
    cells["unit"] = [(m1, [(0, 0), (300, 0), (300, 1000), (0, 1000)])]
    return {n: s for n, s in out.items() if on_grid(s)}, cells


def polygon(pts):
    if pts[0] == "ring":
        p = pya.Polygon(pya.Box(*pts[1]))
        p.insert_hole(pya.Box(*pts[2]))
        return p
    return pya.Polygon([pya.Point(x, y) for x, y in pts])


def build(path, everything, regions_path):
    ly = pya.Layout()
    ly.dbu = 0.001
    top = ly.create_cell("cases")
    all_cases, cell_shapes = cases()
    chosen = {n: s for n, s in all_cases.items() if everything or n not in EXCLUDED}
    cells = {}
    for name, shapes in cell_shapes.items():
        c = cells[name] = ly.create_cell(name)
        for layer, pts in shapes:
            c.shapes(ly.layer(*layer)).insert(polygon(pts))
    regions = {}
    for i, (name, shapes) in enumerate(chosen.items()):
        ox, oy = (i % 10) * PITCH, (i // 10) * PITCH
        for item in shapes:
            if item[0] == "inst":
                rot = item[4] if len(item) > 4 else 0
                t = pya.Trans(rot, False, ox + item[2], oy + item[3])
                top.insert(pya.CellInstArray(cells[item[1]].cell_index(), t))
                continue
            layer, pts = item
            top.shapes(ly.layer(*layer)).insert(polygon(pts).moved(ox, oy))
        q = PITCH // 4
        regions[name] = [ox - q, oy - q, ox + 3 * q, oy + 3 * q]
    os.makedirs(os.path.dirname(os.path.abspath(path)), exist_ok=True)
    ly.write(path)
    if regions_path:
        with open(regions_path, "w") as f:
            json.dump(regions, f, indent=1)


build(out, bool(globals().get("every")), globals().get("regions"))  # noqa: F821  (-rd out=..., every=1, regions=...)
