"""Phase 5: SVRF fixtures and the Calibre translation audit.

    klayout -b -r tools/measure/svrf_fixtures.py -rd out=DIR      # DIR/svrf.gds, DIR/svrf_cases.json
    python3 -I tools/measure/svrf_fixtures.py audit OUT            # what audit_svrf.sh runs

The GDS (top cell `top`, dbu 1 nm, every coordinate on a 5 nm grid) holds:
- `fp.*`: one case per FreePDK45 rule kind the SVRF reader lowers, at the limit
  and one grid (5 nm) under, on FreePDK45's layers (active 1, pwell 2, nwell 3,
  poly 9, contact 10, metal1 11);
- `x.*`: two neutral layers (100/0 A, 101/0 B) and an inner one (102/0 C) for
  the Calibre options a writer needs that tools/fixtures.py does not cover
  (two-layer abutment, crossing, a non-rectangular inner shape).

`audit` (needs `nix develop .#check`, LAYOUTRACK_CALIBRE_HOST and
LAYOUTRACK_CALIBRE_SETUP) runs, through layoutrack.runs:
- (a) Magic (sky130A.tech, drc(full), euclidean) and Calibre on the Magic→SVRF
  deck, on tools/fixtures.py and tools/measure/recipe_fixtures.py;
- (b) Calibre on FreePDK45's calibreDRC.rul and on its SVRF→SVRF rewrite, on svrf.gds;
- (c) Calibre on the option variants in `VARIANTS`, on fixtures.gds and svrf.gds;
and writes OUT/audit.tsv (a, b) and OUT/options.tsv (c).
"""
import json
import os
import subprocess
import sys

A, B, C = (100, 0), (101, 0), (102, 0)
FP = {"active": (1, 0), "pwell": (2, 0), "nwell": (3, 0), "poly": (9, 0), "contact": (10, 0),
      "metal1": (11, 0)}
PITCH = 10_000  # nm; every FreePDK45 rule reach is below 2 um


def R(x0, y0, x1, y1):
    return [(x0, y0), (x1, y0), (x1, y1), (x0, y1)]


def bars(layer, w, gap, length=1000):  # two bars `w` wide, `gap` apart
    return [(layer, R(0, 0, w, length)), (layer, R(w + gap, 0, 2 * w + gap, length))]


def gate(top):  # poly crossing active; poly extends `top` past active's top edge, 50 below
    return [(FP["poly"], R(0, 0, 100, 1050 + top)), (FP["active"], R(-500, 50, 600, 1050))]


def rect_enc(side):  # a contact with `side` of metal1 left and right, none above and below
    return [(FP["contact"], R(0, 0, 65, 65)), (FP["metal1"], R(-side, 0, 65 + side, 65))]


CASES = {
    "fp.and.flag": [(FP["nwell"], R(0, 0, 1000, 1000)), (FP["pwell"], R(500, 0, 1500, 1000))],
    "fp.and.clean": [(FP["nwell"], R(0, 0, 1000, 1000)), (FP["pwell"], R(1225, 0, 2225, 1000))],
    "fp.space2.at": [(FP["nwell"], R(0, 0, 1000, 1000)), (FP["pwell"], R(1225, 0, 2225, 1000))],
    "fp.space2.below": [(FP["nwell"], R(0, 0, 1000, 1000)), (FP["pwell"], R(1220, 0, 2220, 1000))],
    "fp.width.at": [(FP["poly"], R(0, 0, 50, 1000))],
    "fp.width.below": [(FP["poly"], R(0, 0, 45, 1000))],
    "fp.space1.at": bars(FP["metal1"], 70, 65),
    "fp.space1.below": bars(FP["metal1"], 70, 60),
    "fp.wide.at": bars(FP["metal1"], 200, 90),
    "fp.wide.below": bars(FP["metal1"], 200, 85),
    "fp.enc.at": gate(50),
    "fp.enc.below": gate(45),
    "fp.rect.at": rect_enc(35),
    "fp.rect.below": rect_enc(30),
    "fp.offgrid.on": [(FP["metal1"], R(0, 0, 1000, 1000))],
    "fp.offgrid.off": [(FP["metal1"], R(0, 0, 1002, 1000))],
    "fp.not.inwell": [(FP["nwell"], R(-500, -500, 1500, 1500)), (FP["active"], R(0, 0, 1000, 1000))],
    "x.abut": [(A, R(0, 0, 500, 500)), (B, R(500, 0, 1000, 500))],
    "x.corner": [(A, R(0, 0, 500, 500)), (B, R(500, 500, 1000, 1000))],
    "x.cross": [(A, R(0, 0, 500, 500)), (B, R(400, 0, 900, 500))],
    "x.gap": [(A, R(0, 0, 500, 500)), (B, R(550, 0, 1050, 500))],
    "x.lshape": [(A, R(0, 0, 1000, 1000)), (C, [(200, 200), (800, 200), (800, 400), (400, 400), (400, 800), (200, 800)])],
}


def build(out):
    import pya
    ly = pya.Layout()
    ly.dbu = 0.001
    top = ly.create_cell("top")
    regions = {}
    for i, (name, shapes) in enumerate(CASES.items()):
        ox, oy = (i % 6) * PITCH, (i // 6) * PITCH
        for layer, pts in shapes:
            top.shapes(ly.layer(*layer)).insert(pya.Polygon([pya.Point(x, y) for x, y in pts]).moved(ox, oy))
        regions[name] = [ox - 2500, oy - 2500, ox + 5000, oy + 5000]
    os.makedirs(out, exist_ok=True)
    ly.write(os.path.join(out, "svrf.gds"))
    with open(os.path.join(out, "svrf_cases.json"), "w") as f:
        json.dump(regions, f, indent=1)


# Option variants measured on Calibre (c). Each is LayoutRack's own rule text.
VARIANTS = {
    "fixtures": """LAYER M1 68
LAYER OUTER 1
LAYER INNER 2
W.default { INT M1 < 0.14 }
W.singular { INT M1 < 0.14 SINGULAR }
W.abut90 { INT M1 < 0.14 ABUT < 90 }
S.default { EXT M1 < 0.14 }
S.singular { EXT M1 < 0.14 SINGULAR }
S.abut90 { EXT M1 < 0.14 ABUT < 90 }
S.shield4 { EXT M1 < 0.14 EXCLUDE SHIELDED 4 }
S.notch { EXT M1 < 0.14 NOTCH }
S.space { EXT M1 < 0.14 SPACE }
S.square { EXT M1 < 0.14 SQUARE }
S.opposite { EXT M1 < 0.14 OPPOSITE }
S.le { EXT M1 <= 0.14 }
E.default { ENC INNER OUTER < 0.06 }
E.singular { ENC INNER OUTER < 0.06 SINGULAR }
E.abut90 { ENC INNER OUTER < 0.06 ABUT < 90 }
E.abut0 { ENC INNER OUTER < 0.06 ABUT == 0 }
E.abutacute { ENC INNER OUTER < 0.06 ABUT > 0 < 90 }
E.outside { ENC INNER OUTER < 0.06 OUTSIDE ALSO }
E.rect { RECTANGLE ENCLOSURE INNER OUTER GOOD 0 0.06 0 0.06 }
A.lt { AREA M1 < 0.083 }
G.5 { OFFGRID M1 5 5 }
""",
    # LAYER MAP moves the mapped datatype off its own layer: M1 (68) keeps nothing.
    "map": """LAYER MAP 68 DATATYPE 20 1068
LAYER M1 68
LAYER M1M 1068
S.map { EXT M1M < 0.14 }
S.unmapped { EXT M1 < 0.14 }
""",
    "svrf": """LAYER LA 100
LAYER LB 101
LAYER LC 102
X.default { EXT LA LB < 0.1 }
X.abut0 { EXT LA LB < 0.1 ABUT == 0 }
X.singular { EXT LA LB < 0.1 SINGULAR }
X.and { LA AND LB }
R.nonrect { RECTANGLE ENCLOSURE LC LA GOOD 0 0.06 0 0.06 }
""",
}

# tools/fixtures.py cases with 1 nm offsets: Magic snaps them to its 5 nm sky130 grid, so
# they do not measure Magic (docs/verification.md 1, "Grid").
OFF_MAGIC_GRID = {"s.diag.exact", "s.diag.exact-1", "a.at"}

# The FreePDK45 rule each `fp.*` case is built for: its row is in audit.tsv even when clean.
TARGET = {"fp.and.": "Well.1", "fp.space2.": "Well.2", "fp.width.": "Poly.1", "fp.space1.": "Metal1.2",
          "fp.wide.": "Metal1.5", "fp.enc.": "Poly.3", "fp.rect.": "Metal1.3", "fp.offgrid.": "Grid.6",
          "fp.not.": "Active.4"}

HERE = os.path.dirname(os.path.abspath(__file__))
REPO = os.path.dirname(os.path.dirname(HERE))


def counts(results, cases, key=lambda r: r):
    """{(rule, case): n} from a Results, each marker placed by its centre."""
    out = {}
    for m in results.markers:
        x, y = (m.box[0] + m.box[2]) / 2, (m.box[1] + m.box[3]) / 2
        case = next((c for c, (x0, y0, x1, y1) in cases.items() if x0 <= x <= x1 and y0 <= y <= y1), "?")
        k = (key(m.rule), case)
        out[k] = out.get(k, 0) + 1
    return out


def calibre(runs, deck, gds, workdir):
    j = runs.job("calibre", "drc", deck, layout=gds, top="top", workdir=workdir)
    runs.remote_run(j, os.environ["LAYOUTRACK_CALIBRE_HOST"], setup=os.environ["LAYOUTRACK_CALIBRE_SETUP"],
                    timeout=1800)
    r = runs.results(j)
    if r.clean is None:
        sys.exit(f"calibre on {deck}: {r.log[:2000]}")
    return r


def report_rows(path):
    """{rule id: [code, ...]} of a translation report (stderr of layoutrack translate)."""
    rows = {}
    for line in open(path):
        head, _, rest = line.partition(": ")
        code = head[head.find("[") + 1:head.find("]")]
        rule = rest.split(":")[0] if not rest.startswith("line ") else ""
        rows.setdefault(rule, []).append(code)
    return rows


def audit(out):
    sys.path.insert(0, os.path.join(REPO, "python"))
    from layoutrack import runs
    tech = os.path.join(os.path.expanduser(os.environ.get("PDK_ROOT", "~/.volare")), "sky130A", "libs.tech",
                        "magic", "sky130A.tech")
    rows = []
    # (a) Magic vs Calibre on the Magic->SVRF deck.
    canon = json.load(open(os.path.join(out, "sky130.json")))
    paren = {}  # canonical id -> the id text Magic's markers carry (the last parenthesised group)
    kind = {}
    for chk in canon["checks"]:
        msg = chk["message"]
        # Magic's markers carry the message's last parenthesised group, or the whole message.
        paren[chk["id"]] = (msg[msg.rfind("(") + 1:msg.rfind(")")] if msg.rstrip().endswith(")") else msg) or chk["id"]
        if not msg and chk["view"]["kind"] == "overlap":  # exact_overlap: Magic's own marker text
            paren[chk["id"]] = "This layer can't abut or partially overlap between subcells"
        kind.setdefault(paren[chk["id"]], chk["view"]["kind"])
    why = report_rows(os.path.join(out, "sky130.svrf.err"))
    for gds, cases_json in (("fixtures.gds", "cases.json"), ("recipes.gds", "recipe_cases.json")):
        cases = json.load(open(os.path.join(out, cases_json)))
        jm = runs.job("magic", "drc", tech, layout=os.path.join(out, gds), top="top",
                      workdir=os.path.join(out, "magic-" + gds[:-4]),
                      extra={"style": "drc(full)", "euclidean": True})
        runs.run(jm, timeout=1800)
        rm = runs.results(jm)
        if rm.clean is None:
            sys.exit(f"magic on {gds}: {rm.log[:2000]}")
        rc = calibre(runs, os.path.join(out, "sky130.svrf"), os.path.join(out, gds),
                     os.path.join(out, "calibre-sky130-" + gds[:-4]))
        cm, cc = counts(rm, cases), counts(rc, cases, key=lambda r: paren.get(r.split("__")[0], r))
        for rule, case in sorted(set(cm) | set(cc)):
            a, b = cm.get((rule, case), 0), cc.get((rule, case), 0)
            ids = [i for i, p in paren.items() if p == rule] or [rule]
            codes = sorted({c for i in ids for c in why.get(i, [])} - {"info"})
            verdict = "agree" if bool(a) == bool(b) else ("calibre_more" if b else "magic_more")
            if verdict != "agree" and case in OFF_MAGIC_GRID:
                verdict = "off_grid_case"
            known = {"conservative", "approximated"} if verdict == "calibre_more" else {
                "unsupported", "permissive", "approximated"}
            # An implied cut rule (`VIA2.implied.border`) is LayoutRack's reading of a squares-grid
            # line: Magic draws the cut with its border and never checks it as a rule.
            implied = ".implied." in rule and verdict == "calibre_more"
            explained = verdict in ("agree", "off_grid_case") or implied or bool(known & set(codes))
            rows.append(("a", gds[:-4], kind.get(rule, "?"), rule, case, a, b, verdict,
                         ",".join(codes) if codes else "", "yes" if explained else "NO"))
    # (b) FreePDK45's deck vs its SVRF->SVRF rewrite.
    cases = json.load(open(os.path.join(out, "svrf_cases.json")))
    fp = json.load(open(os.path.join(out, "fp45.json")))
    fkind = {c["id"]: c["view"]["kind"] for c in fp["checks"]}
    r0 = calibre(runs, os.environ["FP45_DRC"], os.path.join(out, "svrf.gds"), os.path.join(out, "calibre-fp45"))
    r1 = calibre(runs, os.path.join(out, "fp45.svrf"), os.path.join(out, "svrf.gds"),
                 os.path.join(out, "calibre-fp45-rewrite"))
    c0, c1 = counts(r0, cases), counts(r1, cases)
    targets = {(rule, case) for case in cases for prefix, rule in TARGET.items() if case.startswith(prefix)}
    for rule, case in sorted(set(c0) | set(c1) | targets):
        a, b = c0.get((rule, case), 0), c1.get((rule, case), 0)
        verdict = "agree" if a == b else "differ"
        rows.append(("b", "svrf", fkind.get(rule, "?"), rule, case, a, b, verdict, "", "yes" if a == b else "NO"))
    with open(os.path.join(out, "audit.tsv"), "w") as f:
        f.write("part\tfixture\tkind\trule\tcase\tsource\ttranslated\tverdict\treport\texplained\n")
        for r in rows:
            f.write("\t".join(map(str, r)) + "\n")
    # (c) option variants.
    opt = []
    for name, gds, cj in (("fixtures", "fixtures.gds", "cases.json"), ("map", "fixtures.gds", "cases.json"),
                          ("svrf", "svrf.gds", "svrf_cases.json")):
        deck = os.path.join(out, f"variants_{name}.svrf")
        with open(deck, "w") as f:
            f.write(VARIANTS[name])
        cases = json.load(open(os.path.join(out, cj)))
        c = counts(calibre(runs, deck, os.path.join(out, gds), os.path.join(out, "calibre-variants-" + name)), cases)
        opt += [(rule, case, n) for (rule, case), n in sorted(c.items())]
    with open(os.path.join(out, "options.tsv"), "w") as f:
        f.write("rule\tcase\tmarkers\n")
        for r in opt:
            f.write("\t".join(map(str, r)) + "\n")
    bad = [r for r in rows if r[-1] == "NO"]
    print(f"{out}/audit.tsv: {len(rows)} rows, {len(bad)} unexplained; {out}/options.tsv: {len(opt)} rows")
    return 1 if bad else 0


if __name__ == "__main__" and len(sys.argv) > 2 and sys.argv[1] == "audit":
    sys.exit(audit(os.path.abspath(sys.argv[2])))
elif "out" in globals():
    build(out)  # noqa: F821  (`out` comes from klayout -rd out=DIR)
