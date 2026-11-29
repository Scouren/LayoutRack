"""Magic's two-set `spacing` semantics, measured on a minimal technology.

    klayout -b -r tools/measure/twoset_fixtures.py -rd out=DIR      (then tools/measure/twoset.sh)

Writes DIR/twoset_<rule>.tech (types a, b, c on plane one, e on plane two; one `spacing` rule each,
its id the rule name; one file per rule because Magic merges rules on the same edge types), DIR/twoset.mag and DIR/twoset.gds (the same
cases; 1 unit = 1 nm), DIR/twoset_cases.json ({case: [x0, y0, x1, y1]}), and
(tools/measure/twoset_candidates.drc holds the KLayout forms compared against Magic). Rule distance is 100 everywhere.
"""
import json
import os

import pya

D = 100
RULES = [  # (id, types1, types2, option)
    ("r_a_b_ok", "a", "b", "touching_ok"),          # A != B, disjoint
    ("r_a_ab_ok", "a", "a,b", "touching_ok"),       # A subset of B
    ("r_ac_bc_ok", "a,c", "b,c", "touching_ok"),    # A and B share c
    ("r_ab_a_ok", "a,b", "a", "touching_ok"),       # B subset of A
    ("r_ab_a_ill", "a,b", "a", "touching_illegal"),
    ("r_a_a_ok", "a", "a", "touching_ok"),          # one set
    ("r_a_b_ill", "a", "b", "touching_illegal"),
    ("r_a_ab_ill", "a", "a,b", "touching_illegal"),
    ("r_ac_bc_ill", "a,c", "b,c", "touching_illegal"),
    ("r_a_a_ill", "a", "a", "touching_illegal"),
    ("r_a_e_ill", "a", "e", "touching_illegal"),    # two planes
]
TECH = """tech
  format 27
  twoset
end
version
  version 1.0
  description "two-set spacing measurement"
end
planes
  p1,one
  p2,two
end
types
  one a
  one b
  one c
  two e
end
contact
end
styles
  styletype mos
  a 1
  b 2
  c 3
  e 4
end
compose
end
connect
end
cifoutput
end
cifinput
end
drc
%s
end
extract
end
"""
LAYER = {"a": (1, 0), "b": (2, 0), "c": (3, 0), "e": (4, 0)}
H = 100  # every shape is 100 tall unless stated
CASES = {  # name: [(type, x0, y0, x1, y1)]
    "ab.abut": [("a", 0, 0, 100, H), ("b", 100, 0, 200, H)],
    "ab.gap90": [("a", 0, 0, 100, H), ("b", 190, 0, 290, H)],
    "ab.gap100": [("a", 0, 0, 100, H), ("b", 200, 0, 300, H)],
    "ab.corner": [("a", 0, 0, 100, H), ("b", 100, H, 200, 2 * H)],
    "ab.partial": [("a", 0, 0, 100, H), ("b", 100, 50, 200, 150)],
    "aa.gap90": [("a", 0, 0, 100, H), ("a", 190, 0, 290, H)],
    "aa.abut": [("a", 0, 0, 100, H), ("a", 100, 0, 200, H)],
    "bb.gap90": [("b", 0, 0, 100, H), ("b", 190, 0, 290, H)],
    "ab.b_joins": [("a", 0, 0, 100, H), ("b", 100, 0, 160, H), ("a", 160, 0, 260, H)],
    "ab.b_between": [("a", 0, 0, 100, H), ("b", 140, 0, 160, H), ("a", 200, 0, 300, H)],
    "ab.b_abut_a2_gap90": [("a", 0, 0, 100, H), ("b", 100, 0, 200, H), ("a", 290, 0, 390, H)],
    "ab.a_abut_b_b2_gap90": [("b", 0, 0, 100, H), ("a", 100, 0, 200, H), ("b", 290, 0, 390, H)],
    "ac.abut": [("a", 0, 0, 100, H), ("c", 100, 0, 200, H)],
    "bc.abut": [("b", 0, 0, 100, H), ("c", 100, 0, 200, H)],
    "ac.gap90": [("a", 0, 0, 100, H), ("c", 190, 0, 290, H)],
    "bc.gap90": [("b", 0, 0, 100, H), ("c", 190, 0, 290, H)],
    "cc.gap90": [("c", 0, 0, 100, H), ("c", 190, 0, 290, H)],
    "cc.abut": [("c", 0, 0, 100, H), ("c", 100, 0, 200, H)],
    "ac.corner": [("a", 0, 0, 100, H), ("c", 100, H, 200, 2 * H)],
    "bc.corner": [("b", 0, 0, 100, H), ("c", 100, H, 200, 2 * H)],
    "cc.corner": [("c", 0, 0, 100, H), ("c", 100, H, 200, 2 * H)],
    "aa.corner": [("a", 0, 0, 100, H), ("a", 100, H, 200, 2 * H)],
    # a inside b, a slot of b ending 86 from a's corner (li.c2: a contact inside li beside a notch)
    "ab.inside_notch": [("b", -300, -100, -150, 170), ("b", -150, 70, 200, 170), ("b", -50, -100, 0, 70),
                        ("b", 0, 0, 200, 70), ("b", 100, -100, 200, 0), ("a", 0, -100, 100, 0)],
    # one polygon, a Z: the corners of its two notches face across the bar, 99 apart (poly.2 on cells)
    "z.diag": [("a", 0, 70, 300, 140), ("a", 0, 140, 100, 240), ("a", 170, -30, 300, 70)],
    "z.diag_far": [("a", 0, 70, 300, 140), ("a", 0, 140, 100, 240), ("a", 180, -30, 300, 70)],
    "ae.over": [("a", 0, 0, 100, H), ("e", 50, 0, 150, H)],
    "ae.abut": [("a", 0, 0, 100, H), ("e", 100, 0, 200, H)],
    "ae.gap90": [("a", 0, 0, 100, H), ("e", 190, 0, 290, H)],
    "ae.inside": [("a", 0, 0, 100, H), ("e", 20, 20, 80, 80)],
    "a.alone": [("a", 0, 0, 100, H)],
}
PITCH = 2000


def build(out):
    ly = pya.Layout()
    ly.dbu = 0.001
    top = ly.create_cell("top")
    mag, cases = ["magic", "tech twoset", "magscale 1 1", "timestamp 1"], {}
    planes = {}
    for n, (name, shapes) in enumerate(CASES.items()):
        dx = n * PITCH
        xs = [s[1] + dx for s in shapes] + [s[3] + dx for s in shapes]
        cases[name] = [min(xs) - D, -D, max(xs) + D, 2 * H + D]
        for t, x0, y0, x1, y1 in shapes:
            li = ly.layer(*LAYER[t])
            top.shapes(li).insert(pya.Box(x0 + dx, y0, x1 + dx, y1))
            planes.setdefault(t, []).append((x0 + dx, y0, x1 + dx, y1))
    for t, rs in planes.items():
        mag.append("<< %s >>" % t)
        mag += ["rect %d %d %d %d" % r for r in rs]
    mag.append("<< end >>")
    open(os.path.join(out, "twoset.mag"), "w").write("\n".join(mag) + "\n")
    ly.write(os.path.join(out, "twoset.gds"))
    for i, a, b, o in RULES:  # one technology per rule: Magic merges rules on the same edge types
        rule = '  spacing %s %s %d %s "%s"' % (a, b, D, o, i)
        open(os.path.join(out, "twoset_%s.tech" % i), "w").write(TECH % rule)
    json.dump(cases, open(os.path.join(out, "twoset_cases.json"), "w"))


build(os.path.abspath(out))  # noqa: F821 (`out` is the -rd variable)
