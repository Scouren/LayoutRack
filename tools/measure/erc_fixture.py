"""Phase 0 ERC fixture: klayout -b -r erc_fixture.py -rd out=DIR -> DIR/erc.gds (dbu 1 nm).
Layers: diff 1/0, poly 2/0, contact 3/0, metal 4/0, metal labels 4/1, nwell 5/0.
T1 and T3 have floating gates; T2's gate is wired to T3's drain. Two metal nets
(VDD, X) are joined only through one n-well (a soft connection)."""
import os
import pya

ly = pya.Layout(); ly.dbu = 0.001
top = ly.create_cell("top")
L = {k: ly.layer(*v) for k, v in dict(diff=(1, 0), poly=(2, 0), cont=(3, 0), metal=(4, 0), mlab=(4, 1), nwell=(5, 0)).items()}
box = lambda k, *b: top.shapes(L[k]).insert(pya.Box(*b))
for x in (0, 5000, 9000):  # T1, T2, T3
    box("diff", x, 0, x + 2000, 500)
    box("poly", x + 900, -300, x + 1100, 800)
box("poly", 5900, 800, 6100, 1200); box("cont", 5950, 1000, 6050, 1100)    # T2 gate pad
box("cont", 10500, 200, 10600, 300)                                        # T3 drain
box("metal", 5900, 950, 10650, 1150); box("metal", 10450, 150, 10650, 1150)  # T2 gate -> T3 drain
box("nwell", 0, 3000, 4000, 4000)                                          # soft join
for x, name in ((500, "VDD"), (3500, "X")):
    box("cont", x, 3450, x + 100, 3550); box("metal", x - 100, 3350, x + 200, 3650)
    top.shapes(L["mlab"]).insert(pya.Text(name, x + 50, 3500))
os.makedirs(out, exist_ok=True)  # noqa: F821
ly.write(os.path.join(out, "erc.gds"))  # noqa: F821
