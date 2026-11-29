"""FreePDK45 inverter: klayout -b -r fp45_inv.py -rd out=DIR [-rd mutant=1] -> DIR/inv.gds.
Layer numbers are calibreLVS.rul's LAYER statements (datatype 0); coordinates in nm,
database unit 0.5 nm (the deck's PRECISION 2000). NMOS and
PMOS share one gate; body taps tie pwell to GND and nwell to VDD; labels A, Y, VDD, GND
sit on metal1. `mutant=1` leaves the NMOS drain contact out, so Y is open at the NMOS."""
import os
import pya

ly = pya.Layout(); ly.dbu = 0.0005
top = ly.create_cell("inv")
N = dict(active=1, pwell=2, nwell=3, nimplant=4, pimplant=5, poly=9, contact=10, metal1=11)
L = {k: ly.layer(v, 0) for k, v in N.items()}
box = lambda k, x0, y0, x1, y1: top.shapes(L[k]).insert(pya.Box(2 * x0, 2 * y0, 2 * x1, 2 * y1))
label = lambda text, x, y: top.shapes(L["metal1"]).insert(pya.Text(text, 2 * x, 2 * y))

box("pwell", -350, -300, 450, 260); box("nwell", -350, 490, 450, 960)
box("poly", 120, -50, 170, 950); box("poly", 110, 320, 185, 395)          # shared gate, input pad
box("contact", 115, 325, 180, 390); box("metal1", 110, 290, 185, 425)     # input contact
box("active", -250, 40, -130, 160); box("pimplant", -290, 0, -90, 200)    # ptap (GND)
box("contact", -225, 70, -160, 135)
box("active", -250, 650, -130, 770); box("nimplant", -290, 610, -90, 810)  # ntap (VDD)
box("contact", -225, 690, -160, 755)
for y0, y1, imp, c0, c1 in ((0, 200, "nimplant", 70, 135), (600, 900, "pimplant", 715, 780)):
    box("active", 0, y0, 350, y1); box(imp, -40, y0 - 40, 390, y1 + 40)
    box("contact", 20, c0, 85, c1)                                         # source
    if not (os.environ.get("mutant") or globals().get("mutant")) or y0:    # noqa: F821
        box("contact", 265, c0, 330, c1)                                   # drain
box("metal1", 15, -250, 90, 170); box("metal1", 15, 680, 90, 1100)        # sources to the rails
box("metal1", -240, -250, -140, 160); box("metal1", -260, 60, -125, 145)  # ptap strap
box("metal1", -250, 680, -140, 1100); box("metal1", -260, 680, -125, 765)  # ntap strap
box("metal1", -300, -250, 450, -150); box("metal1", -300, 1000, 450, 1100)  # GND, VDD rails
box("metal1", 265, 35, 330, 815)                                           # Y
label("A", 150, 350); label("Y", 297, 400); label("GND", 0, -200); label("VDD", 0, 1050)
os.makedirs(out, exist_ok=True)  # noqa: F821
ly.write(os.path.join(out, "inv.gds"))  # noqa: F821
