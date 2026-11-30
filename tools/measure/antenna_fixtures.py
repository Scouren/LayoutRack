"""Antenna fixtures on neutral layers: gate G 200/0, via V 202/0, metal M 201/0, diode D 203/0.
    klayout -b -r antenna_fixtures.py -rd out=DIR  ->  DIR/antenna.gds, DIR/antenna_cases.json
Gate cells are 500 x 500 nm (0.25 um2); limit 100 means 25 um2 of metal. Cases sit 100 um apart."""
import json, os
import pya
L = dict(G=(200, 0), M=(201, 0), V=(202, 0), D=(203, 0), M2=(204, 0), V2=(205, 0))
PITCH = 100_000
out = globals().get("out") or "."  # noqa: F821
ly = pya.Layout(); ly.dbu = 0.001
top = ly.create_cell("top")
def box(k, x0, y0, x1, y1, dx, dy):
    top.shapes(ly.layer(*L[k])).insert(pya.Box(x0 + dx, y0 + dy, x1 + dx, y1 + dy))
def gate(dx, dy, x=0):  # a gate and a via on it; the metal starts at the via
    box("G", x, 0, x + 500, 500, dx, dy); box("V", x + 100, 100, x + 300, 300, dx, dy)
def metal(area_um2, dx, dy, x=100):  # a 1 um wide strip from x of `area` um2
    n = round(area_um2 * 1000)  # nm of length at 1 um width
    box("M", x, 100, x + n, 1100, dx, dy)
CASES = {}
def case(name, build):
    i = len(CASES); dx, dy = (i % 8) * PITCH, (i // 8) * PITCH
    build(dx, dy); CASES[name] = [dx - 5000, dy - 5000, dx + PITCH - 10000, dy + PITCH - 10000]
for name, a in (("below", 24.75), ("at", 25.0), ("above", 25.25), ("far_below", 10.0), ("far_above", 60.0)):
    case(name, lambda dx, dy, a=a: (gate(dx, dy), metal(a, dx, dy)))
def two(dx, dy):  # one strip over two gates: ratio 40 / 0.5 = 80 total, 160 per gate
    gate(dx, dy); gate(dx, dy, 41000)
    box("M", 100, 100, 41300, 1100, dx, dy)
case("two_gates_80", two)
def two_hi(dx, dy):  # 60 um2 over two gates: 120 total, 240 per gate
    gate(dx, dy); gate(dx, dy, 61000)
    box("M", 100, 100, 61300, 1100, dx, dy)
case("two_gates_120", two_hi)
def dio(dx, dy):  # above the limit, with a diode on the metal
    gate(dx, dy); metal(60.0, dx, dy); box("D", 40000, 100, 41000, 1100, dx, dy)
case("diode_on_metal", dio)
def dio_far(dx, dy):  # diode on a separate net: no relief
    gate(dx, dy); metal(60.0, dx, dy); box("D", 40000, 5000, 41000, 6000, dx, dy)
case("diode_apart", dio_far)
def nogate(dx, dy):  # metal with no gate
    metal(60.0, dx, dy)
case("no_gate", nogate)
def two_metal(dx, dy):  # metal1 20 um2 + metal2 20 um2 over one gate, via V2 between
    gate(dx, dy); metal(20.0, dx, dy)
    box("V2", 10000, 300, 10200, 500, dx, dy); box("M2", 5000, 100, 25000, 1100, dx, dy)
case("two_levels_20_20", two_metal)
os.makedirs(out, exist_ok=True)
ly.write(os.path.join(out, "antenna.gds"))
json.dump(CASES, open(os.path.join(out, "antenna_cases.json"), "w"))
