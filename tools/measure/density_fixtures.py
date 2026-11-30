"""Density fixture: a 200 x 200 um layout whose extent starts at (-30, -20), 16 windows of 50 um.

    klayout -b -r density_fixtures.py -rd out=DIR      ->  DIR/density.gds

Layer 201/0 is the checked layer (its bounding box is the extent, (-30, -20) to (170, 180)). Every window is 40% full except
window (0, 0) of 20.0%, (0, 1) of 19.9% and (0, 2) of 20.1% (columns i, rows j from the lower left).
docs/verification.md 19 quotes what KLayout and Calibre flag."""
import pya, os, json
out = globals().get("out") or "."  # noqa: F821
um = 1000
ly = pya.Layout(); ly.dbu = 0.001
top = ly.create_cell("top")
m = ly.layer(201, 0)
ox, oy = -30, -20
def fill(i, j, width_nm):  # window (i, j) of 50 um: a stripe `width_nm` wide, full height
    x = (ox + 50 * i) * um if i < 3 else (ox + 50 * (i + 1)) * um - width_nm  # column 3 reaches the edge
    top.shapes(m).insert(pya.Box(x, (oy + 50 * j) * um, x + width_nm, (oy + 50 * j + 50) * um))
for i in range(4):
    for j in range(4):
        fill(i, j, 20 * um)             # 40%
fills = {(0, 0): 10 * um, (0, 1): 9950, (0, 2): 10050}  # 20.0%, 19.9%, 20.1%
for (i, j), w in fills.items():
    for s in list(top.shapes(m).each()):
        b = s.box
        if b.left == (ox + 50 * i) * um and b.bottom == (oy + 50 * j) * um:
            top.shapes(m).erase(s)
    fill(i, j, w)
ly.write(os.path.join(out, "density.gds"))
