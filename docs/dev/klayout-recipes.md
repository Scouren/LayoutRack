# KLayout recipes for Magic DRC rules

This is groundwork for the phase 2 KLayout writer. For each DRC construct in
sky130A.tech, it gives the KLayout DSL form that flags the same cases as
Magic. Each form is checked on generated layouts.

**How it was measured**

- KLayout 0.30.8 and Magic 8.3.629, both from `nix develop .#check`.
- Every number below comes from one command:
  `nix develop .#check -c tools/measure/recipes.sh OUT`.
  - It builds `tools/measure/recipe_fixtures.py`, a GDS with one case per row,
    80 µm apart.
  - It runs Magic through `tools/measure/magic_recipes.tcl` and the recipes in
    `tools/measure/klayout_recipes.drc`.
  - It writes `OUT/recipes.tsv`, the marker count per case and rule. Markers
    are read through `layoutrack.runs`, which also merges Magic's duplicate
    boxes.
  - The phase 0 readers have moved out of `collect.py` into `layoutrack.runs`,
    so the script reads with that module.
- **Magic as sky130 ships it:**
  - The tech file `~/.volare/sky130A/libs.tech/magic/sky130A.tech`, with
    `drc euclidean on` as the PDK's `.magicrc` sets it. This is column
    `magic`.
  - Column `magic.manh` is the tech file alone, which measures Manhattan.
- **DRC style.** Magic's default style is `drc(fast)`: its log says "The
  current style is "drc(fast)"", and the rc does not change it.
  - `drc(fast)` leaves out every `cifmaxwidth` and `cifspacing` rule, because
    they sit under `variants (full)`.
  - The script selects `drc(full)`, which also has all the fast rules.
  - A Magic reader therefore needs the style. Without it, the `cif*` rules
    are not part of what Magic checks by default.
- **Fixtures.** Every coordinate is on Magic's 5 nm grid. Layers are GDS
  pairs from the tech file's `cifinput` `calma` lines:
  - 68/20 met1, 67/44 mcon, 67/20 li, 69/44 via2, 69/20 met2, 70/20 met3,
    89/44 capm;
  - 64/20 nwell, 65/20 diff, 65/44 tap, 66/20 poly, 66/44 licon, 93/44 nsdm,
    94/20 psdm;
  - 74/20 rdl, 76/20 glass.
- **The recipes run `flat`,** so every marker is in the top cell's frame.
  Phase 0 found hierarchy changes nothing (verification.md 1). The one
  hierarchy-sensitive recipe, `exact_overlap`, walks instances itself.
- **Reading the tables.**
  - A cell is a marker count; `·` means none.
  - Magic reports one box per tile, so its counts are higher. Only *which
    cases* are flagged is compared.
  - Distances in brackets are Euclidean.
- **Verdicts:**
  - `exact`: the same cases are flagged.
  - `conservative`: KLayout flags a superset.
  - `permissive`: KLayout misses cases Magic flags.
  - The cases behind each verdict are named.

## Constructs in sky130A.tech

The table counts the lines of the `drc` section (lines 4019–4787) whose first
word is the keyword, with comment lines left out. The count is over all
variants. The second column marks the rule this document tests.

| construct | lines | flags that occur (count) | tested on |
|---|---|---|---|
| `spacing` | 84 | `touching_ok` 47, `touching_illegal` 48, `surround_ok` 4, `corner_ok` 4 (some in continuation lines) | met1.2, capm.8, capm.11, poly.5 |
| `width` | 45 | | met1.1 |
| `surround` | 45 | `absence_illegal` 23, `directional` 21, `absence_ok` 1 | met1.4, met1.5, rdl.3 |
| `edge4way` | 22 | | diff/tap.5 (cornerDist 0), psd.5b (with corner extension) |
| `cifmaxwidth` | 18 | `bend_illegal` 18, always with width 0; `bend_ok` 0 | met1.7, licon.16 |
| `cifspacing` | 11 | `touching_ok`, `touching_illegal` | met1.3a |
| `area` | 10 | | met1.6 |
| `angles` | 9 | `90`, `45` | x.3a, x.2 |
| `widespacing` | 8 | `touching_ok` | met1.3b |
| `overhang` | 8 | | poly.8 |
| `exact_overlap` | 8 | | mcon/li |
| `extend` | 6 | | diff/tap.4 |
| `rect_only` | 3 | | capm.7 |

- **Keywords not in this tech file.** `edge`, `maxwidth`, `cifwidth`,
  `off_grid` and `notch` do not occur. (`notch` is not a Magic keyword at
  all; Magic's own manual names it only as something `rect_only` forbids.)
  They are not measured, and the writer should report them `unsupported`
  until a PDK that uses them is measured. A recipe for `edge` follows from
  the `edge4way` one; see the `edge` section.
- **Statements that are not rules.** These complete the list: `variants`
  (38), `style`, `scalefactor`, `cifstyle`. `variants` matters: it splits
  rules between `drc(fast)` and `drc(full)`.
- **Counts that differ from the brief.** The brief's counts were `spacing`
  79, `width` 42 and `cifmaxwidth` 17; this table has 84, 45 and 18. The
  difference is probably lines that sit under several variants or are
  continued. The table counts first words.

## Magic types from GDS

Magic checks tile types, and `cifinput` style `sky130(vendor)` makes them
from GDS. The recipes start from GDS layers and compose the types they need.

| Magic type | cifinput (line) | KLayout | does it change a result here? |
|---|---|---|---|
| `mcon` | `layer mcon MCON` / `grow 95 shrink 95 shrink 85 grow 85 or MCON` (3412–3417) | `mcon.sized(0.095).sized(-0.095).sized(-0.085).sized(0.085) \| mcon` | yes: cuts up to 190 apart become one tile, so sur.array and dir.array are one enclosure |
| `via2` (`m3c`) | `templayer m3cbase VIA2 grow 40`; `layer m3c m3cbase grow 60 shrink 60 shrink 140 grow 140 or m3cbase` (3491–3499) | `b = via2.sized(0.04)`; `b.sized(0.06).sized(-0.06).sized(-0.14).sized(0.14) \| b` | yes: capm.8's 100 is measured from the cut grown by 40 |
| `mimcap` | `layer mimcap MET3 and CAPM` (3437–3438) | `m3 & capm` | yes: rect.m3L is a capm rectangle whose mimcap is an L |
| `ndiff` / `pdiff` | `DIFF and-not POLY, NWELL, PSDM ... and NSDM` (2351–2369); pdiff in NWELL with PSDM (2430–2446) | `diff & nsdm - poly - nwell - psdm`; `diff & psdm & nwell - poly - nsdm` | |
| `nsd` / `psd` | `TAP and NSDM and-not POLY` (2734–2737); psd with PSDM (2766–2769) | `tap & nsdm - poly - psdm`; `tap & psdm - poly - nsdm` | |
| `var` | `POLY and TAP and NSDM and NWELL` (3808–3811) | `poly & tap & nsdm & nwell` | yes: poly.5's corner_ok, licon.16 |
| nFET | `DIFF and POLY and-not PSDM and NSDM ...` (2646–2655) | `diff & poly & nsdm - psdm` | |
| `allpolynonfet` | poly off diffusion | `poly - diff - tap` | |
| met1 (`allm1`) | `MET1` | `input(68, 20)` | no contacts in these cases |

The composition leaves out layers no fixture draws, such as HVI, LVTN,
COREID, the TXT/PIN layers and the `*res` layers.

**Equivalence of the sizing.** Magic's CIF `grow`/`shrink` are Manhattan.
KLayout's `sized(d)` keeps 90° corners square in its default mode. On
Manhattan input the two are the same operation. They differ only on 45°
input, and no composed layer here has any.

## width

**Syntax.** `width types w "why"`. Every region of `types` must be at least
`w` wide.

**Rule tested.** Line 4424: `width *m1,rm1 140 "Metal1 width < %d (met1.1)"`

**Recipe.**
```ruby
met1.width(0.14, euclidian, angle_limit(45))         # square for a Manhattan-only Magic deck
```

The `angle_limit` reference says the check is not performed "for edges having
an angle of [the limit] or more". With 45, edges that meet at 45° are not
checked against each other, which is what Magic does on a 45° wedge tip
(width.acute45).

| case | geometry (nm) | magic:met1.1 | magic.manh:met1.1 | kl:width.a45 | kl:width.euclid | kl:width.a45_ntc | magic:x.3a |
|---|---|---|---|---|---|---|---|
| width.at | 140 wide | · | · | · | · | · | · |
| width.below | 135 wide | 1 | 1 | 1 | 1 | 1 | · |
| width.L | L, arms 140 | · | · | · | · | · | · |
| width.ring | ring 140 wide | · | · | · | · | · | · |
| width.diag45 | 45° bar: normal 134.4, along x 190 | · | · | 1 | 3 | 1 | · |
| width.rot45 | 45° rectangle 134.4 wide | · | · | 1 | 1 | 1 | · |
| width.acute | 21.8° wedge tip, in a row of other cases | 3 | 3 | 1 | 2 | 1 | 7 |
| width.acute_iso | the same tip, no other vertex at its y | · | · | 1 | 2 | 1 | 1 |
| width.acute45 | 45° wedge tip | · | · | · | 2 | · | · |
| width.touch_point | two squares, one common corner | 1 | 1 | 2 | 2 | · | · |

**Verdict: `conservative`**, on 45° geometry and acute tips only.

- width.diag45 and width.rot45 are flagged by KLayout and not by Magic, as
  expected: Magic measures along x and y.
- **width.acute and width.acute_iso** are the same 21.8° wedge.
  - Magic flags width.acute's tip in met1.1 (3 boxes).
  - It does not flag width.acute_iso, which is the same wedge 30 µm higher.
  - Magic's corner-stitched plane cuts tiles at the y of other shapes'
    vertices in the same cell. width.rot45, in the same row, has a vertex at
    y = 95, and the markers end at y = 95. That cut makes a thin split tile
    at the tip, and the width rule sees it.
  - So **Magic's width result on a non-45° tip depends on unrelated geometry
    at the same height**. Phase 0's w.acute was the "alone" case, which is
    why verification.md says "angle rule only".
  - Either way the tip breaks x.3a, which always flags it. Legal sky130 metal
    has only 45° tips, and there the recipe is exact (width.acute45).
- `without_touching_corners` (width.a45_ntc) would be **permissive**: Magic
  flags width.touch_point.
- Plain `euclidian` (default `angle_limit` 90) would also flag width.acute45.

## spacing … touching_ok

**Syntax.** `spacing types1 types2 d touching_ok "why"`.

- types1 and types2 may touch.
- Material that does not touch must be `d` apart. Notches count.

The edge checks are not shielded: phase 0 found Magic measures A–C through B.

**Rule tested.** Line 4425: `spacing allm1,m1fill allm1,*obsm1,m1fill 140 touching_ok "Metal1 spacing < %d (met1.2)"`

**Recipe.**
```ruby
met1.space(0.14, euclidian, transparent)             # types1 == types2: space; else types1.separation(types2, ...)
```

| case | geometry (nm) | magic:met1.2 | magic.manh:met1.2 | kl:space.transparent | kl:space.shielded | kl:space.transparent_ntc | kl:space.square |
|---|---|---|---|---|---|---|---|
| space.at | gap 140 | · | · | · | · | · | · |
| space.below | gap 135 | 2 | 2 | 1 | 1 | 1 | 1 |
| space.touch_edge | abutting (one polygon) | · | · | · | · | · | · |
| space.diag100 | corners dx = dy = 100 (euclid 141.4) | · | 2 | · | · | · | 2 |
| space.diag95 | dx = dy = 95 (134.4) | 2 | 2 | 2 | 2 | 2 | 2 |
| space.diag135_40 | dx 135, dy 40 (140.8) | · | 2 | · | · | · | 2 |
| space.runlen0 | gap 135, projections meet at a point | 2 | 2 | 1 | 1 | 1 | 1 |
| space.touch_point | two squares, one common corner | 2 | 2 | 2 | 2 | · | 2 |
| space.notch.at | slot 140 in one polygon | · | · | · | · | · | · |
| space.notch.below | slot 135 | 2 | 2 | 1 | 1 | 1 | 1 |
| space.shield | A, B (15 wide), C; A–B, B–C 60, A–C 135 | 5 | 5 | 3 | 2 | 3 | 3 |
| space.rot45 | 45° pair, normal gap 134.4 | · | · | 1 | 1 | 1 | 1 |

**Verdict: `conservative`**, on space.rot45 only (45° geometry).

- Shielded and transparent flag the same cases here. In space.shield, the
  A–C pair (3 markers instead of 2) is the one Magic also measures.
- `without_touching_corners` would miss space.touch_point, which Magic flags.

## spacing … touching_illegal

**Syntax.** `spacing types1 types2 d touching_illegal "why"`.

- The two may not touch or overlap.
- They may be on different planes.

**Rule tested.** Lines 4724–4725: `spacing via2 *mimcap 100 touching_illegal` / `"MiM cap spacing to via2 < %d (capm.8 - via2.4)"`

Cases:

- A 200 nm via2 cut with its met2 pad sits beside or under a capm.
- capm is 1860 × 2720 on a met3 plate.
- The via2 tile is the cut grown by 40, so the tile-to-capm distance is the
  cut-to-capm distance minus 40.

**Recipe.**
```ruby
via2t = (via2.sized(0.04) ...)                       # composed as above
via2t.separation(mimcap, 0.1, euclidian).output(id)
(via2t & mimcap).output(id)                          # overlap and "inside": separation does not see them
```

| case | geometry (nm) | magic:capm.8 - via2.4 | magic.manh:capm.8 - via2.4 | kl:illegal.sep_and | kl:illegal.sep | kl:illegal.square_and |
|---|---|---|---|---|---|---|
| illegal.at | tile 100 from capm | · | · | · | · | · |
| illegal.below | 95 | 2 | 2 | 1 | 1 | 1 |
| illegal.touch | tile abuts capm | 2 | 2 | 1 | 1 | 1 |
| illegal.overlap | tile overlaps capm edge | 4 | 4 | 1 | · | 1 |
| illegal.inside | via2 under capm | 4 | 4 | 1 | · | 1 |
| illegal.diag75 | tile corner dx = dy = 75 (106) | · | 1 | · | · | 2 |
| illegal.diag70 | dx = dy = 70 (99) | 1 | 1 | 2 | 2 | 2 |

**Verdict: `exact`** (and `illegal.square_and` against `magic.manh`).

- `separation` flags two layers that abut, at distance 0 (illegal.touch).
  The touching case needs no extra term.
- Overlap does need `&`: `separation` alone (illegal.sep) is
  **permissive** on illegal.overlap and illegal.inside.
- With `touching_ok` and different types, the recipe would be the same
  `separation` without the `&` term, plus `without_touching_edges`. That
  combination is not measured: it does not occur on a two-type rule here
  that could be built from GDS.

## spacing … surround_ok

**Syntax.** `spacing types1 types2 d surround_ok "why"`. It is a spacing
check to *unrelated* types2. Where types2 surrounds types1, the check is
skipped.

**Rule tested.** Lines 4726–4727: `spacing *mimcap *metal3/m3 500 surround_ok` / `"MiM cap spacing to unrelated metal3 < %d (capm.11)"`

Cases:

- A 2000 × 2000 mimcap on a met3 plate, with a 140 surround or flush on
  some sides.
- A second, unrelated met3 shape nearby.

**What Magic does**, measured here and in a scratch run with the plate flush
on each side in turn:

- **A capm edge with met3 beyond it** is not checked at all. Even unrelated
  met3 495 away, past the plate (sok.beyond495), is not flagged.
- **An exposed edge** (the plate flush with the capm) is checked for any met3
  within 500, with Euclidean corners.
- **Plus one more region at the clockwise end of each exposed edge.** The
  first 500 of the next capm edge are checked outward, and the capm's own
  plate there is flagged. This is why sok.flush500 and sok.diag355 have one
  marker each.
  - With the plate flush on the right, that marker is the plate strip under
    the capm's bottom-right 500.
  - Flush on the left, it is above the top-left.
  - Flush on top, beside the top-right.
  - Flush on the bottom, beside the bottom-left.

**Recipe** (KLayout polygons are clockwise, so `start_segments` of the next
edge is the region at the exposed edge's end):
```ruby
exposed = mimcap.edges - mimcap.edges.inside_part(met3)
exposed.separation(met3.edges, 0.5, euclidian).output(id)
(mimcap.edges.inside_part(met3).start_segments(0.5).interacting(exposed).extended_out(0.5) & met3).output(id)
```

| case | geometry (nm) | magic:capm.11 | magic.manh:capm.11 | kl:sok.exposed | kl:sok.deck | kl:sok.exposed_square |
|---|---|---|---|---|---|---|
| sok.plate | capm in its plate, surround 140 | · | · | · | · | · |
| sok.beyond500 | unrelated m3 500 from capm (360 from the plate) | · | · | · | · | · |
| sok.beyond495 | the same at 495 | · | · | · | 1 | · |
| sok.flush500 | plate flush on capm's right; unrelated m3 500 beyond | 1 | 1 | 1 | · | 1 |
| sok.flush495 | the same at 495 | 3 | 3 | 2 | 1 | 2 |
| sok.diag355 | flush right and top; m3 square dx = dy = 355 (502) | 1 | 2 | 1 | · | 3 |
| sok.diag350 | dx = dy = 350 (495) | 2 | 2 | 3 | 2 | 3 |

**Verdict: `exact`** (and `exact` in square metric against `magic.manh`).

- sky130A_mr.drc's form, `m3.not_interacting(capm).separation(capm, 0.5)`
  (sok.deck), is both:
  - **conservative** on sok.beyond495;
  - **permissive** on sok.flush500 and sok.diag355, which are the
    clockwise-end regions.
- The clockwise-end region looks like an artefact of how Magic builds the
  rule from one-sided edge checks. The recipe copies it so the translation
  stays exact. A writer could offer the KLayout deck's form as the `intent`
  mode (PLAN.md 6).
- The other surround_ok rules are rdl.6 (padl–metrdl), cap2m.11 and line
  4033 (nwell–dnwell). They take the same recipe, but are not measured.

## spacing … corner_ok

**Syntax.** `spacing types1 types2 d corner_ok types3 "why"`. The spacing
applies, but not where types1 and types2 meet at a corner of a types3
device formed by their overlap.

**Rule tested.** Lines 4606–4607: `spacing allpolynonfet,polyfill *nsd 55 corner_ok var,varhvt,corenvar` / `"poly spacing to diffusion tap < %d (poly.5)"`

Cases: an nsd tap (tap and nsdm in nwell) with a 150-wide poly beside,
across or into it. Where poly crosses the tap, it forms `var`.

**Recipe.**
```ruby
polynonfet.separation(nsd, 0.055, euclidian).not_interacting(var)
```

| case | geometry (nm) | magic:poly.5 | magic.manh:poly.5 | kl:cok.sep_novar | kl:cok.sep_ntc | kl:cok.sep | kl:cok.square_novar |
|---|---|---|---|---|---|---|---|
| cok.at | poly 55 from nsd | · | · | · | · | · | · |
| cok.below | 50 | 1 | 1 | 1 | 1 | 1 | 1 |
| cok.touch | poly abuts nsd | 1 | 1 | 1 | 1 | 1 | 1 |
| cok.cross | poly crosses the tap (var inside) | · | · | · | · | 8 | · |
| cok.end | poly ends inside the tap | · | · | · | · | 4 | · |
| cok.diag40 | corner dx = dy = 40 (56.6) | · | 1 | · | · | · | 2 |
| cok.diag35 | dx = dy = 35 (49.5) | 1 | 1 | 2 | 2 | 2 | 2 |

**Verdict: `exact`.**

- `without_touching_corners` instead of `.not_interacting(var)`
  (cok.sep_ntc) is also exact here. Where poly crosses the tap, poly and nsd
  meet only at the var's corners. The `not_interacting(types3)` form says
  what the rule says, so it is the one to emit.
- Plain `separation` (cok.sep) is **conservative**: it flags those corners
  in cok.cross and cok.end.
- Poly abutting the tap (cok.touch) is flagged by both tools.

## surround … absence_illegal

**Syntax.** `surround types1 types2 d absence_illegal "why"`.

- types2 must surround types1 by `d`.
- types1 without types2 is an error.

**Rule tested.** Lines 4428–4429: `surround mcon/m1 *met1 30 absence_illegal` / `"Metal1 overlap of local interconnect contact < %d (met1.4)"`

Cases: a 170 mcon cut (with li) and met1 around it. The sur.* cases are also
the met1.5 test below.

**Recipe.**
```ruby
met1.enclosing(mcont, 0.03, euclidian).output(id)    # mcont: the composed mcon tile
(mcont - met1).output(id)                            # absence and partial cover
```

| case | geometry (nm) | magic:met1.4 | magic.manh:met1.4 | kl:sur.enc | kl:sur.enc_square | magic:met1.5 | kl:dir.rect | kl:dir.corner |
|---|---|---|---|---|---|---|---|---|
| sur.at | m1 30 around | · | · | · | · | 8 | 4 | 1 |
| sur.below | 25 on one side | 1 | 1 | 1 | 1 | 8 | 4 | 1 |
| sur.zero | flush on one side | 1 | 1 | 1 | 1 | 6 | 4 | 1 |
| sur.absent | no m1 | 4 | 4 | 1 | 1 | · | · | · |
| sur.partial | m1 over half the cut | 5 | 5 | 1 | 1 | 4 | 2 | 1 |
| sur.array | two cuts 190 apart (one Magic tile), 30 around | · | · | · | · | 8 | 6 | 2 |
| sur.concave | concave m1 corner dx = dy = 25 from the cut corner (35.4) | · | 1 | · | 2 | · | · | · |
| sur.concave20 | dx = dy = 20 (28.3) | 1 | 1 | 2 | 2 | · | · | · |
| sur.chamfer | 45° m1 corner: 24.7 normal, 35 along x and y | · | · | 2 | 2 | 3 | 4 | 1 |

**Verdict: `conservative`**, on sur.chamfer only (45° geometry).

- Magic measures enclosure Euclidean at concave corners: sur.concave passes
  with `drc euclidean on` and fails without it. `square` matches
  `magic.manh`.
- KLayout's `enclosing` flags a flush edge (sur.zero), and so does Magic. Its
  `zero_enclosure` is `flagged`, so no option is needed.

## surround … directional

**Syntax.** `surround types1 types2 d directional "why"`. In at least one
direction, both opposite sides must be surrounded by `d`. The other pair may
be smaller, down to zero; a separate `absence_illegal` rule sets their
minimum.

**Rule tested.** Lines 4430–4431: `surround mcon/m1 *met1 60 directional` / `"Metal1 overlap of local interconnect contact < %d in one direction (met1.5)"`

**Recipe.**
```ruby
mcont.enclosed(met1, 0.06, projection, one_side_allowed, two_opposite_sides_allowed)
```

- The rectangle filters waive errors on one side, or on two opposite sides,
  of a rectangle.
- They apply to the *primary* layer's rectangles. The first try,
  `met1.enclosing(mcont, ...)`, made met1 the primary and waived nothing, so
  the cut must be the primary.

| case | geometry (nm) | magic:met1.5 | magic.manh:met1.5 | kl:dir.rect | kl:dir.corner | magic:met1.4 |
|---|---|---|---|---|---|---|
| dir.lr | left/right 60, top/bottom 30 | · | · | · | · | · |
| dir.tb | top/bottom 60, left/right 30 | · | · | · | · | · |
| dir.adj | left, top 60; right, bottom 30 | 2 | 2 | 2 | 1 | · |
| dir.three | three sides 60, top 30 | · | · | · | · | · |
| dir.all30 | 30 all round | 8 | 8 | 4 | 1 | · |
| dir.lr_below | left 60, right 55, top/bottom 30 | 4 | 4 | 3 | 1 | · |
| dir.tb0 | left/right 60, top/bottom 0 | · | · | · | · | 2 |
| dir.array | two-cut tile, left/right 60, top/bottom 30 | · | · | · | · | · |

**Verdict: `exact`**, on the dir.* cases and on the sur.* cases (column
`magic:met1.5` in the previous table).

- sky130A_mr.drc's m1.5 form is also exact on every case. It looks for corner
  edge pairs among the short enclosure edges:
  `mcont.interacting(m1.enclosing(mcont, 0.06, projection).second_edges.width(angle_limit(100.0), 1.dbu).polygons(1.dbu))`
  (`dir.corner`).
- `directional` does not flag an absent met1 (sur.absent). Both recipes agree
  on that.
- The rectangle filter needs rectangular tiles. A merged mcon array is a
  rectangle, but an L-shaped array would fall back to plain enclosure. The
  `dir.corner` form has no such limit, so it is the safer one to emit.

## surround … absence_ok

**Syntax.** As `absence_illegal`, but types1 may exist without types2. Where
they meet, types2 must surround it by `d`.

**Rule tested.** Line 4584: `surround glass metrdl 10750 absence_ok "RDL must surround glass cut by %d (rdl.3)"`

**Recipe.**
```ruby
rdl.enclosing(glass, 10.75, euclidian).output(id)
(glass.interacting(rdl) - rdl).output(id)            # glass partly on RDL; glass alone is legal
```

| case | geometry (nm) | magic:rdl.3 | magic.manh:rdl.3 | kl:aok.enc |
|---|---|---|---|---|
| aok.absent | glass, no RDL | · | · | · |
| aok.at | RDL 10.75 around | · | · | · |
| aok.below | 10.70 on one side | 1 | 1 | 1 |
| aok.partial | RDL over half the glass | 1 | 1 | 1 |

**Verdict: `exact`.**

## overhang

**Syntax.** `overhang types1 types2 d "why"`. types1 must extend `d` beyond
types2.

- It is checked on types2's edges that do not face the device's own
  terminals.
- It flags the complete absence of types1.

**Rule tested.** Line 4192: `overhang *poly allfetsstd,allfetsspecial 130 "poly overhang of transistor < %d (poly.8)"`

Cases: a 1000 × 1000 n-diffusion with a 150-long poly gate across it.

**Recipe.**
```ruby
gate_ends = gate.edges - (diff - poly).edges          # gate edges not facing source/drain
(gate_ends.extended_out(0.13) - poly)
```

| case | geometry (nm) | magic:poly.8 | magic.manh:poly.8 | kl:ovh.ext |
|---|---|---|---|---|
| ovh.at | endcaps 130 | · | · | · |
| ovh.below | one endcap 125 | 1 | 1 | 1 |
| ovh.zero | poly ends at the diff edge | 2 | 2 | 1 |
| ovh.inside | poly ends inside the diff | · | · | · |

**Verdict: `exact`.**

- A poly that ends inside the diffusion (ovh.inside) is not an overhang
  error in Magic. poly.7 flags it instead.
- The recipe agrees, because that gate edge faces source/drain.

## extend

**Syntax.** `extend types1 types2 d "why"`.

- Where types1 abuts types2, types1 must reach `d` beyond the shared edge.
- types1 alone is legal.

**Rule tested.** Line 4084: `extend *psd *ndiff 290 "Butting tap length < %d (diff/tap.4)"`

**Recipe.**
```ruby
((psd.edges & ndiff.edges).extended_in(0.29) - psd)  # Edges#& keeps psd's orientation, so "in" is into psd
```

| case | geometry (nm) | magic:diff/tap.4 | magic.manh:diff/tap.4 | kl:ext.in |
|---|---|---|---|---|
| ext.at | psd 290 deep against ndiff | · | · | · |
| ext.below | 285 | 1 | 1 | 1 |
| ext.alone | psd 285, no ndiff | · | · | · |
| ext.step | psd 290 for half the shared edge, 200 for the rest | 1 | 1 | 1 |
| ext.corner | psd touches ndiff at a corner | · | · | · |
| ext.tall | psd 290 deep, taller than ndiff | · | · | · |

**Verdict: `exact`.**

## edge4way, cornerDist 0

**Syntax.**
`edge4way types1 types2 d OKTypes cornerTypes cornerDist "why" [plane]`.

- At every edge with types1 on one side and types2 on the other, the area
  `d` deep on the types2 side may hold only OKTypes.
- It is checked in all four directions.
- With `cornerDist` 0 there is no corner extension.

**Rule tested.** Line 4153: `edge4way (*pdiff)/a (*nsd)/a 400 ~(*pdiff)/a 0 0 "NSDM width < %d (diff/tap.5)"`

**Recipe.** The general form is the shared edges, extended `d` toward
types2, `&` the types outside OKTypes:
```ruby
((nsd.edges & pdiff.edges).extended_in(0.4) & pdiff)
```

| case | geometry (nm) | magic:diff/tap.5 | magic.manh:diff/tap.5 | kl:e4.in |
|---|---|---|---|---|
| e4.at | pdiff | nsd 400 | pdiff | · | · | · |
| e4.below | nsd 395 | 2 | 2 | 2 |
| e4.single | pdiff | nsd 200 | nothing | · | · | · |
| e4.beyond | pdiff | nsd 200 | 150 gap | pdiff | 1 | 1 | 1 |
| e4.corner | pdiff | nsd 300; pdiff diagonal past nsd's corner | · | · | · |

**Verdict: `exact`.**

- pdiff anywhere in the 400, even beyond the nsd and a gap, is flagged by
  both tools (e4.beyond).
- Nothing outside the edge's own span is checked (e4.corner).

## edge4way with corner extension

**Rule tested.** Lines 4134–4135: `edge4way (*psd)/a ~(*ndiff,*psd)/a 125 ~(*ndiff)/a (*ndiff)/a 125` / `"N-Diffusion to P-tap spacing < %d across butted junction (psd.5b)"`

**How Magic's corner extension behaves.** It is added at an end of the edge
only when cornerTypes (here ndiff) is next to that end on the types1 side,
that is at a butted junction.

- Diagonal ndiff near a free corner of the psd is not checked (e4c.diag80,
  113 nm).
- ndiff that steps up past the psd beside the junction is flagged
  (e4c.step50, e4c.step300).

**Recipe:**
```ruby
butt = psd.edges & ndiff.edges                       # types1 edges against cornerTypes
free = psd.edges - ndiff.edges                       # types1 edges against types2
(free.extended_out(0.125) & ndiff) +                 # the edge's own area
((butt.extended(0.125, 0.125, 0.125, 0) - butt.extended_out(0.125)) & ndiff)   # d x d past each end of a junction
```

| case | geometry (nm) | magic:psd.5b | magic.manh:psd.5b | kl:e4c.edge |
|---|---|---|---|---|
| e4c.flush | ndiff | psd butted, flush | · | · | · |
| e4c.step50 | ndiff 50 higher than psd | 1 | 1 | 1 |
| e4c.step300 | ndiff 300 higher | 1 | 1 | 1 |
| e4c.psdup | psd 300 higher | · | · | · |
| e4c.gap100 | psd 100 from ndiff | 1 | 1 | 1 |
| e4c.gap130 | 130 | · | · | · |
| e4c.diag100 | corners dx = dy = 100 | · | · | · |
| e4c.diag80 | dx = dy = 80 | · | · | · |

**Verdict: `exact`.**

- This recipe covers the sky130 pattern, where cornerTypes are the types
  across a butted edge.
- A general cornerTypes would need the end boxes taken where cornerTypes
  touches the edge's end. That case is not measured.

## edge

- Not used by sky130A.tech, so not measured.
- Magic checks `edge` rules in two directions only: left-to-right and
  bottom-to-top, meaning types1 on the left or bottom side. The corner
  extension goes to one side only.
- The recipe would be the `edge4way` one, restricted to edges with that
  orientation (`with_angle` and the polygon's clockwise orientation). It
  stays `unsupported` until a PDK that uses it is measured.

## area

**Syntax.** `area types minarea minedge "why"`.

- Each connected region must have at least `minarea`.
- `minedge` only bounds Magic's search.

**Rule tested.** Line 4426: `area allm1,*obsm1 83000 140 "Metal1 minimum area < %a (met1.6)"`

**Recipe.**
```ruby
DRC::DRCLayer::new(self, met1.data.merged(true, 0)).raw.with_area(nil, 0.083)
```

- Magic does not join two shapes that touch at one corner; area.kiss flags
  both squares.
- KLayout's merge joins them by default, so `with_area` alone (area.with) is
  **permissive** there.
- `Region#merged(min_coherence = true, 0)` keeps them apart. The DRC
  layer's `merged` takes at most one argument, which was measured, hence the
  `RBA::Region` call.

| case | geometry (nm) | magic:met1.6 | magic.manh:met1.6 | kl:area.coherent | kl:area.with |
|---|---|---|---|---|---|
| area.at | 200 × 415 = 0.083 | · | · | · | · |
| area.below | 200 × 410 | 1 | 1 | 1 | 1 |
| area.L | L of 0.083 | · | · | · | · |
| area.L_below | L of 0.082 | 2 | 2 | 1 | 1 |
| area.touch2 | two 0.05 halves abutting | · | · | · | · |
| area.kiss | two 0.0625 squares, one common corner | 2 | 2 | 2 | · |

**Verdict: `exact`.** At-limit area passes in both tools: `<`, as phase 0
found.

## angles

**Syntax.** `angles types 90|45 "why"`. Only 90°, or 45° and 90°, edges are
allowed.

**Rules tested.**

- Line 4433: `angles allm1,m1fill 45 "Only 45 and 90 degree angles permitted on metal1 (x.3a)"`
- Line 4407: `angles *locali,rli 90 "Only 90 degree angles permitted on local interconnect (x.2)"`

**Recipe.**
```ruby
met1.edges.without_angle(0).without_angle(90).without_angle(45).without_angle(-45)   # 45
li.edges.without_angle(0).without_angle(90)                                          # 90
```

| case | geometry (nm) | magic:x.3a | magic:x.2 | kl:ang.x3a | kl:ang.x2 |
|---|---|---|---|---|---|
| ang.m1_45 | m1 with a 45° edge | · | · | · | · |
| ang.m1_22 | m1 with a 21.8° edge | 1 | · | 1 | · |
| ang.m1_tip45 | m1 45° wedge | · | · | · | · |
| ang.li_45 | li with a 45° edge | · | 1 | · | 1 |
| ang.li_90 | li square | · | · | · | · |

**Verdict: `exact`.**

- A 45° wedge (two legal edge angles, an acute tip) is not an angle error in
  either tool.
- Magic's x.3a count on the 21.8° wedge varies with its tile fracturing (see
  width). The flagged case does not.

## widespacing

**Syntax.** `widespacing types1 wwidth types2 d touching_ok "why"`. It is a
spacing of `d`, starting from types1 material that is at least `wwidth`
wide in both directions.

**Rule tested.** Lines 4436–4437: `widespacing allm1 3005 allm1,*obsm1,m1fill 280 touching_ok` / `"Metal1 > 3um spacing to unrelated m1 < %d (met1.3b)"`

**Recipe.**
```ruby
wide = met1.sized(-1.502).sized(1.502) & met1        # width >= 3005 on the 5 nm grid
wide.separation(met1 - wide, 0.28, euclidian, without_touching_edges)
```

- **The threshold.** A 3005 plate triggers (wsp.w3005) and 3000 does not.
  So the trigger is "≥ wwidth", although Magic's manual says the default is
  strictly larger. That fits the tech's choice of 3005 for a ">3 µm" rule.
  - For other values, the writer opens by half of wwidth less one grid step
    (half of 3005 − 5 here, rounded down to 1502 nm). That turns "≥" into an
    opening.
- **Undocumented behaviour, measured.** `separation` between overlapping
  layers returns nothing: `wide.separation(met1)` gave 0 pairs, against 13
  with `met1 - wide`.
- **`without_touching_edges`** drops the zero-distance pair where `wide` and
  the rest of met1 abut. Without it wsp.arm is flagged, and Magic does not
  flag it.

| case | geometry (nm) | magic:met1.3b | magic.manh:met1.3b | kl:wsp.sep | kl:wsp.square |
|---|---|---|---|---|---|
| wsp.at | 3010 plate, bar 280 away | · | · | · | · |
| wsp.below | 275 | 1 | 1 | 1 | 1 |
| wsp.w3005 | 3005 plate, 275 | 1 | 1 | 1 | 1 |
| wsp.w3000 | 3000 plate, 275 | · | · | · | · |
| wsp.arm | 3010 plate with a 300 arm; bar 275 from the arm, 290 from the plate | · | · | · | · |
| wsp.diag200 | square at dx = dy = 200 (283) | · | 1 | · | 2 |
| wsp.diag195 | dx = dy = 195 (275.8) | 1 | 1 | 2 | 2 |

**Verdict: `exact`** (and square against `magic.manh`).

- Not covered: a notch inside the wide shape itself, which `wide.space` would
  add.

## cifspacing

**Syntax.** `cifspacing layer1 layer2 d touching_ok|touching_illegal "why"`.

- It is a spacing on layers of the `cifstyle` output style (`drc`), not on
  tile types.
- It exists only in `drc(full)`.

**Rule tested.** Lines 4445–4446: `cifspacing m1_large_halo m1_large_halo 280 touching_ok` / `"Spacing of metal1 features attached to and within 0.28um of large metal1 < %d (met1.3a)"`. Its cifoutput layers (1710–1717):

```
templayer m1_huge allm1        shrink 1500  grow 1500
templayer m1_large_halo m1_huge  grow 280  and-not m1_huge  and allm1
```

**Recipe.** Compose the cifoutput layer, then use the ordinary spacing
recipe:
```ruby
huge = met1.sized(-1.5).sized(1.5)
halo = (huge.sized(0.28) - huge) & met1
halo.space(0.28, euclidian, transparent)
```

| case | geometry (nm) | magic:met1.3a | magic.manh:met1.3a | kl:csp.space | kl:csp.square |
|---|---|---|---|---|---|
| csp.at | 3010 plate, two fingers 280 apart | · | · | · | · |
| csp.below | 275 apart | 2 | 2 | 1 | 1 |
| csp.small | 2990 plate, 275 | · | · | · | · |
| csp.diag200 | fingers on two sides, corners dx = dy = 200 | · | 2 | · | 2 |
| csp.diag195 | dx = dy = 195 | 2 | 2 | 2 | 2 |

**Verdict: `exact`.** `cifspacing` follows `drc euclidean`, the same as the
edge rules: csp.diag200 is flagged only by `magic.manh`, which `square`
matches.

## cifmaxwidth … bend_illegal

**Syntax.** `cifmaxwidth layer w bend_illegal|bend_ok "why"`.

- It is a maximum width on a cifoutput layer.
- sky130 uses it only with `w` = 0: any material left on the derived layer
  is an error. The recipe is that layer composed in KLayout and output as
  is.
- No `bend_ok` occurs, so `bend_ok` is not measured.

**Rule 1: met1.7.** Lines 4442–4443: `cifmaxwidth m1_hole_empty 0 bend_illegal` / `"Min area of metal1 holes > 0.14um^2 (met1.7)"`. Its layers (1698–1702):
`templayer m1_small_hole allm1,obsm1,obsmcon close 140000`,
`templayer m1_hole_empty m1_small_hole and-not allm1,obsm1,obsmcon`.

- **Magic 8.3.629 never flags it.** Holes of 0.14 µm² ± 2 % are below.
- A scratch run tried 0.0004–400 µm², as polygons with holes and as four
  rectangles. Nothing was flagged, while met1.2 did flag the narrow holes.
- So the `close` step leaves no holes to report, whatever the unit of its
  argument.
- The foundry's intent, `met1.holes.with_area(nil, 0.14)`, is therefore
  **conservative** (cmw.below). An exact translation emits nothing.
- The writer should flag such rules as `conservative` with the reason "Magic
  rule never fires".

| case | geometry (nm) | magic:met1.7 | kl:cmw.holes |
|---|---|---|---|
| cmw.at | m1 hole 0.140 µm² | · | · |
| cmw.below | hole 0.138 | · | 1 |
| cmw.above | hole 0.142 | · | · |

**Rule 2: licon.16.** Line 4162: `cifmaxwidth tap_missing_licon 0 bend_illegal "All taps must be contacted (licon.16)"`. Its layers (1649–1654):
`templayer tap_with_licon bloat-all allpactivetap psd,mvpsd bloat-all allnactivetap nsd,mvnsd`,
`templayer tap_missing_licon allnactivetap,allpactivetap and-not tap_with_licon`.

- The seeds `allnactivetap` include every `*nsd` (line 367), so
  `tap_with_licon` covers every nsd and psd tap, contacted or not.
- What remains is the tap types that are not nsd or psd: `var`, `varhvt`,
  `mvvar`, and `corenvar`/`corepvar` under COREID.
- Measured: a bare tap is not flagged (cmw2.bare), and a contacted tap with
  poly across it is (cmw2.var). The same holds on cok.cross and cok.end.

**Recipe:**
```ruby
var.output("licon.16")              # = (tap & poly & nsdm & nwell), the tap types outside nsd/psd
```

| case | geometry (nm) | magic:licon.16 | magic.manh:licon.16 | kl:cmw2.var | kl:cmw2.tap |
|---|---|---|---|---|---|
| cmw2.bare | nsd tap, no licon | · | · | · | 1 |
| cmw2.contact | tap with licon | · | · | · | · |
| cmw2.joined | second tap abuts the contacted one | · | · | · | · |
| cmw2.kiss | second tap meets it at a corner | · | · | · | · |
| cmw2.var | contacted tap, poly across it | 1 | 1 | 1 | · |
| cmw2.beside | licon next to the tap, not on it | · | · | · | 1 |

**Verdict: `exact`** for what Magic computes.

- The message's intent, "taps without a licon",
  `tap.not_interacting(licon & li & tap)` (cmw2.tap), is **mixed**:
  - it flags cmw2.bare and cmw2.beside;
  - it misses cmw2.var.

## exact_overlap

**Syntax.** `exact_overlap types`. Where tiles of these types from different
cells overlap or abut, they must be identical.

**Rule tested.** Line 4418: `exact_overlap mcon/li`. There are 8 such lines:
mcon, via1–via4, licon contacts, mimcc, mim2cc. Magic's message has no rule
id: "This layer can't abut or partially overlap between subcells".

Cases: cells `xa` and `xb`, each with the same mcon contact (cut, li, met1),
placed over each other.

**Recipe.** Compose the tiles per cell instance, then flag every tile that is
not a whole merged region:
```ruby
by_inst = Hash.new { |h, k| h[k] = RBA::Region::new }
it = RBA::RecursiveShapeIterator::new(ly, source.cell_obj, ly.find_layer(67, 44))
until it.at_end?
  by_inst[[it.cell_index, it.itrans.to_s]].insert(it.shape.polygon.transformed(it.itrans)) if it.shape.is_box? || it.shape.is_polygon?
  it.next
end
tiles = RBA::Region::new
by_inst.each_value { |r| tiles.insert((r.sized(95).sized(-95).sized(-85).sized(85) | r).merged) }
tiles.merged_semantics = false
tiles.not_in(tiles.merged)
```

`RBA::Region#|` does not merge until asked, hence the `.merged`. Without it,
the cell's raw shapes stay beside the composed tile.

| case | geometry (nm) | magic:exact_overlap | magic.manh:exact_overlap | kl:xov.cells | kl:xov.raw |
|---|---|---|---|---|---|
| xov.single | one cell | · | · | · | · |
| xov.exact | two cells, same contact, same place | · | · | · | · |
| xov.partial | second shifted 85 | 1 | 1 | 2 | 2 |
| xov.abut | second shifted 170 (abuts) | 1 | 1 | 2 | 2 |
| xov.flat_abut | two abutting cuts in one cell | · | · | · | 2 |

**Verdict: `exact`.**

- The one-line form `mcon.raw.not_in(mcon.merged)` (xov.raw) is
  **conservative** on xov.flat_abut. Two abutting cuts in one cell are one
  Magic tile.
- The recipe is plain Ruby, not DSL. The writer emits it as a template, the
  way PLAN.md 6 plans for ERC.

## rect_only

**Syntax.** `rect_only types "why"`. The types must be rectangles.

**Rule tested.** Line 4720: `rect_only *mimcap "MiM cap must be rectangular (capm.7)`. The closing quote is missing in the tech file; Magic reads it anyway.

**Recipe.**
```ruby
mimcap.corners(1.0 .. 180.0)        # concave corners
```

- Magic flags L shapes, including a capm rectangle whose mimcap is an L
  because the met3 under it is (rect.m3L).
- It does not flag a 45° chamfered corner (rect.chamfer).
- So the recipe flags concave corners, not "not a rectangle".

| case | geometry (nm) | magic:capm.7 | magic.manh:capm.7 | kl:rect.concave | kl:rect.nonrect |
|---|---|---|---|---|---|
| rect.ok | capm rectangle | · | · | · | · |
| rect.L | capm L | 2 | 2 | 1 | 1 |
| rect.m3L | capm rectangle, met3 L (mimcap L) | 2 | 2 | 1 | 1 |
| rect.chamfer | capm with a 45° corner | · | · | · | 1 |

**Verdict: `exact`.** `non_rectangles` is **conservative** on rect.chamfer.

## maxwidth, cifwidth, off_grid, notch

None of these occurs in sky130A.tech, so none was measured. A writer meeting
them reports `unsupported` until a PDK that uses them is measured.

---

# Options a Magic source needs on the KLayout side

These are the canonical options in PLAN.md 4.2's table, with Magic's measured
value and the KLayout form that matches it.

### `shielded = no` (Magic does not shield): `transparent`

- Magic measures through intervening material. In space.shield, its met1.2
  boxes include C's strip within 140 of A, which is the A–C pair across B.
- `space(0.14, euclidian, transparent)` adds that pair: 3 markers, against 2
  shielded.
- On these fixtures, shielding changes which pairs are reported, not which
  cases. A space between A and C larger than the limit while A–B and B–C are
  smaller cannot be drawn in a line.
- So the evidence is the A–C pair itself. The writer emits `transparent` on
  every check from a Magic source.

### `metric = square` (Magic without `drc euclidean on`): `square`

Every recipe that measures a corner was also run against `magic.manh` with
`square`, and all agree on the flagged cases:

| construct | diagonal cases | magic.manh | KLayout `square` |
|---|---|---|---|
| spacing touching_ok | space.diag100, space.diag135_40 | flagged | flagged |
| spacing touching_illegal | illegal.diag75 | flagged | flagged |
| spacing surround_ok | sok.diag355 | flagged | flagged |
| spacing corner_ok | cok.diag40 | flagged | flagged |
| surround | sur.concave | flagged | flagged |
| widespacing | wsp.diag200 | flagged | flagged |
| cifspacing | csp.diag200 | flagged | flagged |

With `drc euclidean on`, none of these diagonals is flagged, and `euclidian`
matches. sok.diag355 keeps one marker, but that is the clockwise-end region
from the surround_ok section, not the diagonal. Magic's "Manhattan" mode is
KLayout's `square`.

### `corner_touch = measured`: KLayout's default

- Magic flags two met1 squares that share one corner, in met1.1 and met1.2
  (width.touch_point, space.touch_point). It also flags two 0.0625 µm²
  squares sharing a corner in met1.6 (area.kiss), because it does not join
  them.
- KLayout's checks flag them by default.
- KLayout has `without_touching_corners` (layer reference, width/space:
  "touching corners (aka 'kissing corners') will not yield errors").
  Measured, it removes them (width.a45_ntc, space.transparent_ntc). It is
  the form for `corner_touch = ignored`, and it must not be emitted for a
  Magic source.
- For area, `corner_touch = measured` means "do not join", which is
  `Region#merged(true, 0)`.

### `acute = ignored`: `angle_limit(45)`

- Magic's width does not flag a 45° wedge tip (width.acute45). KLayout's
  default `angle_limit` 90 does. `angle_limit(45)` matches Magic there.
- A tip below 45° is illegal on sky130 metal (x.3a). On such a tip, Magic's
  width result depends on unrelated geometry at the same y (width.acute
  against width.acute_iso). KLayout with `angle_limit(45)` flags it in both,
  which is **conservative** at worst.

### `touching_ok`

- **Same type.** Touching material is one region, so `space`/`width` on the
  merged layer is the recipe (space.touch_edge: clean in both).
- **Different types.**
  - `touching_illegal` maps to `separation` plus `&`. `separation` flags
    abutting layers at distance 0 (illegal.touch).
  - So `touching_ok` between different types needs `separation(...,
    without_touching_edges)`. The reference says "coincident edges will not
    yield errors". It is measured here only between `wide` and `met1 - wide`
    (wsp.arm).
- `corner_ok` is `touching_illegal` with the types3 device corners waived:
  `.not_interacting(types3)`.

## Two-set spacing: touching_ok and touching_illegal with A ≠ B

**Syntax.** `spacing A B d touching_ok|touching_illegal` where A and B are
type lists: disjoint (`a` / `b`), nested (`a` / `a,b`, `a,b` / `a`), or
sharing some types (`a,c` / `b,c`).

**Measured** on a minimal technology (`tools/measure/twoset_fixtures.py`,
`twoset.sh`, `twoset_candidates.drc`): types a, b, c on one plane, e on
another, one `spacing` rule per run (Magic merges two rules on the same edge
types, so a technology holding both loses one), `drc euclidean on`, distance
100. 30 cases (gap 90 / 100, abutting, corner contact, partial abutment, b
joining two a's, b between two a's with gaps, c in both lists, two planes).

**What Magic flags** (each case a yes/no per rule):

- `touching_ok`, any relation: a type of A and a type of B facing each other
  across less than d of free space, through other shapes included (a, b, a
  with a gap each side of a thin b: flagged); corner contact of two shapes.
  Not flagged: abutting (also partially), distance d, and an A shape facing
  another A shape *across a B shape* when A is inside B (`a` / `a,b`:
  `b_joins` clean). With A = B = `a` the same case is flagged (the b is no
  member of the list).
- `touching_illegal`: everything above, plus an A shape abutting, partially
  abutting or joined to a B-only shape. With A = B: nothing more (it is the
  same rule: measured identical to `touching_ok`). `a,c` / `b,c`: a abutting
  b is flagged, a or b abutting c is not (c is in both lists). Across planes
  (`a` / `e`): also overlap and one inside the other.

**Recipe** (x = A, y = B, d, `euclidian, transparent`; u = the union):

| relation | `touching_ok` | `touching_illegal` adds |
|---|---|---|
| A = B | `x.space(d, euclidian, shielded)` and `x.space(d, projection, transparent)` | nothing |
| disjoint | `x.separation(y, ..., without_touching_edges)` | `x & y`, `x.edges & y.edges` |
| A inside B | `(x.edges & y.edges).separation(y.edges, d, euclidian)` | `x.edges & (y - x).edges` |
| B inside A | the same with x and y swapped | `(x - y).edges & y.edges` |
| shared types | `(x.edges & u.edges).separation(y.edges & u.edges, d, euclidian)` | `(x - y).edges & (y - x).edges` |

- **Nested and shared lists use edges on the union's outline.** Polygon
  `x.separation(y)` flags `ab.inside_notch` (a contact inside li, 86 from the
  corner of a slot of the li): the contact's edge faces li, which is no edge
  for Magic. 3,000+ markers on clean sky130 cells (`li.c2`).
- **One list uses two checks.** Plain `x.space(d, euclidian, transparent)`
  flags `z.diag`: the corners of two notches of one Z-shaped polygon, 99
  apart across its own bar, which Magic does not. The shielded Euclidean
  check does not flag it, but loses parallel edges through another shape
  (`space.shield`), which the transparent projection check restores.
  (`poly.2` on 105 clean cells.) Both match Magic on all cases but corner
  contact.

The forms (`EDGE`, `SSH+PROJ`, `OK` and `ILL` in `twoset_candidates.drc`) match Magic on all 30
cases for all 11 rules except corner contact (`ab.corner`, `aa.corner`, ...).
Candidates tried and rejected:

- `x.space` for nested or disjoint lists flags `b_joins` (a, b, a with the b
  60 wide): **a false positive**, and misses every a-to-b gap. This was the
  form sky130's `li.c2` (`coreli,... / allli,*obsli`, A inside B) was
  written in together with `x.separation(y - x)`: 4,353 markers on clean
  cells.
- `separation(y - x)` misses `a` to `a` gaps when A is inside B.
- `x & y` as the only touching term is empty for lists on one plane.
- `x.separation(y)` without a touching term does not flag abutting layers
  here (`ab.abut` clean), so the touching term is required for illegal.

**Known difference: corner contact.** Magic flags two shapes of the lists
that touch at one corner, for both flags and every relation (`aa.corner`,
`ab.corner`, `ac.corner`, `cc.corner`). KLayout's `space`, `separation` and
`merged(true, 0)` + `space(1.dbu)` report none of them (tried: `S`, `CS`,
`CSM`). The verdict is **permissive** on corner-touching shapes only.


---

# Facts for verification.md section 1 and PLAN.md

- **KLayout can ignore touching corners.** `without_touching_corners` on
  `width`/`space`/`separation` does it (measured above). So a source whose
  `corner_touch` is `ignored`, Calibre's default, can be written to KLayout
  exactly. It need not be reported `conservative`. That was not measured
  against Calibre here.
- **KLayout can ignore 45° tips.** `angle_limit(45)` does, for width.
- **The `.magicrc` does not give the full rule set.** Magic's default DRC
  style is `drc(fast)`, which does not check the `cif*` rules. The reader
  must record `drc style` with the metric.
- **On non-45° geometry, Magic's DRC result depends on unrelated shapes'
  y coordinates in the same cell.** That comes from tile fracturing: see
  width.acute against width.acute_iso.
- **Two sky130 Magic rules do not do what their message says.**
  - met1.7 never fires.
  - licon.16 flags varactor-type taps, not uncontacted taps.
