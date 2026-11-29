"""Mutation corpus (PLAN 7.2.3): sky130 standard cells, each mutated once per kind, batched.

    klayout -b -r tools/mutate.py -rd out=DIR [-rd step=1] [-rd seed=0] [-rd batch=60] [-rd gds=LIB.gds]

Takes every `step`-th cell of sky130_fd_sc_hd (sorted, starting at seed % step); per cell
one control (unmutated) and one mutant per kind in KINDS, layer and shape picked by
random.Random(seed). Writes DIR/batch_NN.gds (top cell `top`, dbu 1 nm, mutants >= 20 um
apart) and DIR/cases.json: {id: {batch, region [x0, y0, x1, y1] nm, cell, kind, layer,
shape, delta}}. Edge deltas: 5 nm (Magic's grid) and the layer's min space (outward) or
min width (inward), from sky130A.tech through `lr.read_file` and `Rules.value`.
"""
import json
import os
import random
import sys

import pya

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(HERE, "..", "python"))
import layoutrack as lr  # noqa: E402

SKY = os.path.join(os.environ.get("PDK_ROOT", os.path.expanduser("~/.volare")), "sky130A")
GRID, GAP = 5, 20_000
# drawing layer -> the Magic type whose width/space rule is its min width/space
EDGE = {(64, 20): "nwell", (65, 20): "ndiff", (66, 20): "poly", (67, 20): "locali", (68, 20): "metal1", (69, 20): "metal2"}
CUTS = [(66, 44), (67, 44), (68, 44), (69, 44)]  # licon, mcon, via, via2
KINDS = ["edge+1", "edge-1", "edge+rule", "edge-rule", "delete", "delete_cut", "split", "merge", "flatten", "renest"]


def polys(cell, li):
    return [s for s in cell.shapes(li).each() if s.is_box() or s.is_polygon() or s.is_path()]


def merged(cell, li):
    return pya.Region(cell.begin_shapes_rec(li)).merged()


def replace(cell, li, shape, region):
    cell.shapes(li).erase(shape)
    cell.shapes(li).insert(region)


def edge_moves(cell, li, d, outward):
    """(shape, edge, region after) for every Manhattan edge whose move by d stays one edge's move."""
    for s in polys(cell, li):
        p = s.polygon
        for e in p.each_edge():
            if e.dx() and e.dy():
                continue
            mx, my = (e.p1.x + e.p2.x) // 2, (e.p1.y + e.p2.y) // 2
            nx, ny = (0, 1) if e.dy() == 0 else (1, 0)
            if p.inside(pya.Point(mx + nx, my + ny)) == outward:
                nx, ny = -nx, -ny  # (nx, ny) now points the way the edge moves
            q = (e.p1.x, e.p1.y, e.p2.x + nx * d, e.p2.y + ny * d)
            box = pya.Region(pya.Box(min(q[0], q[2]), min(q[1], q[3]), max(q[0], q[2]), max(q[1], q[3])))
            after = (pya.Region(p) + box).merged() if outward else pya.Region(p) - box
            want = p.area() + (1 if outward else -1) * d * e.length()
            if after.count() == 1 and after.area() == want:
                yield s, e, after


def others(cell, li, s):
    return pya.Region([x.polygon for x in polys(cell, li) if x != s])


def mutate(cell, kind, rng, rules):
    """Mutate `cell` in place; returns (layer, shape, delta), or None when no candidate changes its layer."""
    ly = cell.layout()
    if kind in ("flatten", "renest"):  # done by the placement
        return (), "", 0
    if kind.startswith("edge"):
        out = kind[4] == "+"
        options = []
        for (ln, dt), mtype in EDGE.items():
            li = ly.find_layer(ln, dt)
            if li is None:
                continue
            d = GRID if kind.endswith("1") else rules.value("space" if out else "width", mtype)
            assert isinstance(d, int) and d % GRID == 0, (mtype, d)
            options += [((ln, dt), li, d, m) for m in edge_moves(cell, li, d, out)]
        rng.shuffle(options)
        for layer, li, d, (s, e, after) in options:
            if not ((others(cell, li, s) + after).merged() ^ merged(cell, li)).is_empty():
                shape = str(s)
                replace(cell, li, s, after)
                return layer, f"{shape} edge {e}", d if out else -d
        return None
    layers = CUTS if kind == "delete_cut" else list(EDGE)
    for ln, dt in rng.sample(layers, len(layers)):
        li = ly.find_layer(ln, dt)
        if li is None:
            continue
        shapes = polys(cell, li)
        rng.shuffle(shapes)
        for s in shapes:
            r, shape = pya.Region(s.polygon), str(s)
            if kind in ("delete", "delete_cut"):
                if (others(cell, li, s).merged() ^ merged(cell, li)).is_empty():
                    continue  # covered by other shapes: deleting it changes nothing
                cell.shapes(li).erase(s)
                return (ln, dt), shape, 0
            if kind == "split":  # same geometry, two shapes
                b = s.bbox()
                x = (b.left + b.right) // 2 // GRID * GRID
                cut = pya.Region(pya.Box(b.left, b.bottom, x, b.top))
                if not b.left < x < b.right or (r & cut).is_empty() or (r - cut).is_empty():
                    continue
                cell.shapes(li).erase(s)
                cell.shapes(li).insert(r & cut)
                cell.shapes(li).insert(r - cut)
                return (ln, dt), f"{shape} at x={x}", 0
            # merge: two neighbours joined across their gap (the projection between facing edges)
            for t in polys(cell, li):
                if t == s:
                    continue
                gaps = sorted(r.separation_check(pya.Region(t.polygon), 1000, False, pya.Metrics.Projection).each(),
                              key=lambda ep: ep.distance())
                u = (r + pya.Region(t.polygon) + pya.Region(gaps[0].polygon(0))).merged() if gaps else None
                if u is not None and u.count() == 1:
                    ps, shape = s.polygon, f"{shape} + {t} across {gaps[0].distance()}"
                    cell.shapes(li).erase(t)  # may invalidate s: find it again
                    replace(cell, li, next(x for x in polys(cell, li) if x.polygon == ps), u)
                    return (ln, dt), shape, gaps[0].distance()
    return None


def signature(cell, depth):
    """What a mutant must differ from its control in: hierarchy depth and raw shapes (local frame)."""
    ly = cell.layout()
    shapes = []
    for li in ly.layer_indexes():
        it = cell.begin_shapes_rec(li)
        while not it.at_end():
            if not it.shape().is_text():
                shapes.append((li, str(it.shape().polygon.transformed(it.trans()))))
            it.next()
    return depth, tuple(sorted(shapes))


def build(out, step=1, seed=0, batch=60, gds=None):
    gds = gds or os.path.join(SKY, "libs.ref", "sky130_fd_sc_hd", "gds", "sky130_fd_sc_hd.gds")
    rules, _ = lr.read_file("magic", os.path.join(SKY, "libs.tech", "magic", "sky130A.tech"))
    src = pya.Layout()
    src.read(gds)
    names = sorted(c.name for c in src.top_cells())[seed % step::step]
    rng = random.Random(seed)
    plan = [(n, k) for n in names for k in ["control"] + KINDS]
    cases, skipped = {}, []
    os.makedirs(out, exist_ok=True)
    for b in range(0, len(plan), batch):
        ly = pya.Layout()
        ly.dbu = 0.001
        top = ly.create_cell("top")
        x = y = row_h = 0
        for name, kind in plan[b:b + batch]:
            mid = f"{name.removeprefix('sky130_fd_sc_hd__')}.{kind}"
            cell = ly.create_cell(mid.replace("+", "p").replace("-", "m").replace(".", "_"))
            cell.copy_tree(src.cell(name))
            depth = 1 + (1 if cell.child_cells() else 0)
            control = signature(cell, depth)
            what = ("", "", 0) if kind == "control" else mutate(cell, kind, rng, rules)
            if what is None:
                skipped.append(mid)
                ly.delete_cell(cell.cell_index())
                continue
            bb = cell.bbox()
            if x and x + bb.width() > 400_000:
                x, y, row_h = 0, y + row_h + GAP, 0
            at = pya.Trans(x - bb.left, y - bb.bottom)
            if kind == "renest":  # one level deeper, the inner placement rotated (net R0)
                wrap = ly.create_cell(cell.name + "_wrap")
                wrap.insert(pya.CellInstArray(cell.cell_index(), pya.Trans(pya.Trans.R90, 0, 0)))
                top.insert(pya.CellInstArray(wrap.cell_index(), at * pya.Trans(pya.Trans.R270, 0, 0)))
                depth += 1
            else:
                inst = top.insert(pya.CellInstArray(cell.cell_index(), at))
                if kind == "flatten":
                    inst.flatten()
                    depth = 0
            if kind != "control":
                assert signature(cell, depth) != control, mid
            r = bb.moved(at.disp)
            cases[mid] = {"batch": b // batch, "region": [r.left - 5000, r.bottom - 5000, r.right + 5000, r.top + 5000],
                          "cell": name, "kind": kind, "layer": "/".join(map(str, what[0])), "shape": what[1], "delta": what[2]}
            x += bb.width() + GAP
            row_h = max(row_h, bb.height())
        for c in [c for c in ly.top_cells() if c.name != "top"]:  # copies left behind by flatten
            ly.prune_cell(c.cell_index(), -1)
        ly.write(os.path.join(out, f"batch_{b // batch:02d}.gds"))
    with open(os.path.join(out, "cases.json"), "w") as f:
        json.dump(cases, f, indent=1)
    print(f"{len(names)} cells, {len(cases)} cases in {(len(plan) + batch - 1) // batch} batches; "
          f"no candidate: {len(skipped)} {skipped}")


build(out, int(globals().get("step", 1)), int(globals().get("seed", 0)),  # noqa: F821  (-rd out=DIR)
      int(globals().get("batch", 60)), globals().get("gds"))
