"""ERC fixtures (PLAN 7.3a) on sky130 layers: one fault each, with a clean twin.

    klayout -b -r erc_fixtures.py -rd out=DIR     -> DIR/<name>.gds (top cell "top", dbu 1 nm)
                                                      and DIR/index.json

index.json maps each fixture to {"flags": [checks that must flag it], "deck": "hard"|"soft"}.
The twin of a fault is named `<fault>_twin` and is flagged by nothing. Layers (sky130A): diff
65/20, tap 65/44, poly 66/20, nwell 64/20, nsdm 93/44, psdm 94/20, licon1 66/44, li1 67/20,
li1 labels 67/5. The cell is an inverter: nMOS (in the p-substrate), pMOS (in an n-well),
rails VPWR and VGND, input A on a poly contact, output Y, an n-tap and a p-tap. Not DRC-clean:
only what the extractor sees matters.
"""
import json
import os

import pya

L = dict(mcon=(67, 44), met1=(68, 20), diff=(65, 20), tap=(65, 44), poly=(66, 20), nwell=(64, 20), nsdm=(93, 44), psdm=(94, 20),
         licon1=(66, 44), li1=(67, 20), label=(67, 5))

BASE = dict(
    ntap=True,            # the n-well has a tap
    tap_to="VPWR",        # the net the n-tap reaches: "VPWR" (up) or "VGND" (down, the right-hand column)
    a_contact=True,       # the input poly has a contact and a pad
    a_labels=("A",),      # labels on the input pad
    rail_labels=("VPWR",),  # labels on the power rail
    island=None,          # (label or None) an li1 island away from the cell
    off_label=False,      # a label over no shape
    pass_gate=None,       # None, "floating" or "grounded": a second nMOS beside the cell
    receiver=False,       # a second nMOS whose gate is on the output net Y (a 1.8 V device)
    pad=False,            # a met1 pad on the drain net of the second nMOS (needs pass_gate)
    far_diff=None,        # x of an n+ diffusion island (nm); the taps are within 1.7 um of the cell
)

# fault name -> (changes to BASE, checks that flag it); the twin changes one thing back
FAULTS = {
    "floating_gate": (dict(a_contact=False, a_labels=()), {"floating_gate"}),
    "floating_well": (dict(ntap=False), {"floating_well"}),
    "bulk": (dict(tap_to="VGND"), {"bulk", "well_tie"}),
    "overvoltage": (dict(a_labels=("VDD33",)), {"overvoltage"}),
    "label_short": (dict(a_labels=("A", "B")), {"label_short"}),
    "label_open": (dict(island="A"), {"label_open"}),
    "floating": (dict(island=""), {"floating"}),
    "label_off_shape": (dict(off_label=True), {"label_off_shape"}),
    "supply_short": (dict(rail_labels=("VPWR", "VGND")), {"supply_short", "label_short", "label_open"}),
    "path_to": (dict(pass_gate="floating"), {"path_to"}),
    # a pad on the lone nMOS's drain: no clamp when its source floats (the net also has no path)
    "esd_path": (dict(pass_gate="floating", pad=True), {"esd_path", "path_to"}),
    # the inverter runs from 3.3 V and drives the gate of a 1.8 V nMOS: its own pMOS is over its
    # drain-source rating too
    "domain_crossing": (dict(receiver=True, rail_labels=("VDD33",)), {"domain_crossing", "overvoltage"}),
    "tap_distance": (dict(far_diff=9000), {"tap_distance"}),  # 7.3 um from the p-tap; limit 5 um
}
TWINS = {
    "floating_gate": dict(),
    "floating_well": dict(),
    "bulk": dict(),
    "overvoltage": dict(a_labels=("VDD18",)),
    "label_short": dict(),
    "label_open": dict(island="Z"),
    "floating": dict(),
    "label_off_shape": dict(),
    "supply_short": dict(rail_labels=("VPWR", "VPWR")),
    "path_to": dict(pass_gate="grounded"),
    "esd_path": dict(pass_gate="grounded", pad=True),
    "domain_crossing": dict(receiver=True, rail_labels=("VDD18",)),            # the nMOS is a clamp to VGND
    "tap_distance": dict(far_diff=3500),                       # 1.8 um from the p-tap
}


def cell(ly, top, kw):
    shape = lambda k, *b: top.shapes(ly.layer(*L[k])).insert(pya.Box(*b))  # noqa: E731
    label = lambda s, x, y: top.shapes(ly.layer(*L["label"])).insert(pya.Text(s, x, y))  # noqa: E731
    right = 4400
    shape("nwell", -300, 1100, 2400, 2800)
    # nMOS and pMOS share one poly strip
    shape("diff", 0, 0, 1150, 420); shape("nsdm", -100, -100, 1250, 520)
    shape("diff", 0, 1500, 1150, 1920); shape("psdm", -100, 1400, 1250, 2020)
    shape("poly", 500, -250, 650, 2250)
    for x in (150, 900):                                            # source and drain cuts
        shape("licon1", x, 150, x + 100, 250); shape("licon1", x, 1650, x + 100, 1750)
    shape("li1", -200, -400, right, -200)                           # VGND rail
    shape("li1", 100, -300, 300, 300)                               # nMOS source to it
    shape("li1", -200, 2500, 2400, 2700)                            # VPWR rail
    shape("li1", 100, 1600, 300, 2600)                              # pMOS source to it
    shape("li1", 800, 100, 1000, 1800)                              # Y: both drains
    # p-tap (substrate) on the VGND rail
    shape("tap", 1400, 100, 1600, 300); shape("psdm", 1300, 0, 1700, 400)
    shape("licon1", 1450, 150, 1550, 250); shape("li1", 1400, -300, 1600, 300)
    if kw["ntap"]:
        shape("tap", 2000, 2000, 2200, 2200); shape("nsdm", 1900, 1900, 2300, 2300)
        shape("licon1", 2050, 2050, 2150, 2150)
        if kw["tap_to"] == "VPWR":
            shape("li1", 2000, 2000, 2200, 2600)
        else:
            shape("li1", 2000, -300, 2200, 2200)                    # down to the VGND rail
    if kw["a_contact"]:
        shape("licon1", 520, 900, 620, 1000); shape("li1", 450, 850, 700, 1050)
    for i, name in enumerate(kw["a_labels"]):
        label(name, 575 + 10 * i, 950)
    for i, name in enumerate(kw["rail_labels"]):
        label(name, 2300 + 10 * i, 2600)
    label("VGND", 0, -300)
    label("Y", 900, 1000)
    if kw["island"] is not None:
        shape("li1", 3000, 1000, 3300, 1300)
        if kw["island"]:
            label(kw["island"], 3100, 1100)
    if kw["receiver"]:                                              # nMOS on 2600..3600, gate to Y
        shape("diff", 2600, 0, 3600, 420); shape("nsdm", 2500, -100, 3700, 520)
        shape("poly", 3000, -250, 3150, 1900); shape("poly", 2920, 1650, 3230, 1850)
        shape("licon1", 2650, 150, 2750, 250); shape("li1", 2650, -300, 2750, 300)   # source to VGND
        shape("licon1", 3450, 150, 3550, 250); shape("li1", 3450, 100, 3550, 300)    # drain, alone
        shape("licon1", 3000, 1700, 3100, 1780); shape("li1", 800, 1700, 3200, 1800)  # gate to Y
    if kw["pad"]:                                                   # li1 -> mcon -> met1 on the drain
        shape("mcon", 3860, 150, 3940, 230); shape("met1", 3800, 100, 4000, 300)
    if kw["far_diff"] is not None:
        x = kw["far_diff"]
        shape("diff", x, 0, x + 500, 420); shape("nsdm", x - 100, -100, x + 600, 520)
    if kw["off_label"]:
        label("NOSHAPE", 3600, 3600)
    if kw["pass_gate"]:                                             # a lone nMOS: S and D nets
        shape("diff", 3000, 0, 4000, 420); shape("nsdm", 2900, -100, 4100, 520)
        shape("poly", 3400, -250, 3550, 700)
        shape("licon1", 3050, 150, 3150, 250); shape("licon1", 3850, 150, 3950, 250)
        shape("licon1", 3420, 600, 3520, 680)                       # gate contact
        shape("li1", 3380, 560, 3560, 700); label("G2", 3470, 640)
        shape("li1", 3850, 100, 3950, 300); shape("li1", 3000, 100, 3200, 300)
        if kw["pass_gate"] == "grounded":
            shape("li1", 3050, -300, 3150, 300)                     # source down to the rail
        else:
            shape("li1", 3050, 100, 3150, 300)


def soft(ly, top, two_wells):
    """Two n-taps on different nets (VPWR and VPB): in one n-well, or one n-well each."""
    shape = lambda k, *b: top.shapes(ly.layer(*L[k])).insert(pya.Box(*b))  # noqa: E731
    label = lambda s, x, y: top.shapes(ly.layer(*L["label"])).insert(pya.Text(s, x, y))  # noqa: E731
    if two_wells:
        shape("nwell", 0, 0, 1400, 1000); shape("nwell", 1600, 0, 3000, 1000)
    else:
        shape("nwell", 0, 0, 3000, 1000)
    for x, name in ((200, "VPWR"), (2600, "VPB")):
        shape("tap", x, 300, x + 200, 500); shape("nsdm", x - 100, 200, x + 300, 600)
        shape("licon1", x + 50, 350, x + 150, 450); shape("li1", x, 300, x + 200, 500)
        label(name, x + 100, 400)


def write(name, out, build):
    ly = pya.Layout(); ly.dbu = 0.001
    top = ly.create_cell("top")
    build(ly, top)
    ly.write(os.path.join(out, name + ".gds"))


index = {}
os.makedirs(out, exist_ok=True)  # noqa: F821
for name, (change, flags) in FAULTS.items():
    write(name, out, lambda ly, top: cell(ly, top, {**BASE, **change}))  # noqa: F821
    write(name + "_twin", out, lambda ly, top: cell(ly, top, {**BASE, **TWINS[name]}))  # noqa: F821
    index[name] = {"flags": sorted(flags), "deck": "hard"}
    index[name + "_twin"] = {"flags": [], "deck": "hard"}
write("soft_connect", out, lambda ly, top: soft(ly, top, False))  # noqa: F821
write("soft_connect_twin", out, lambda ly, top: soft(ly, top, True))  # noqa: F821
index["soft_connect"] = {"flags": ["soft_connect"], "deck": "soft"}
index["soft_connect_twin"] = {"flags": [], "deck": "soft"}
with open(os.path.join(out, "index.json"), "w") as f:  # noqa: F821
    json.dump(index, f, indent=1, sort_keys=True)
