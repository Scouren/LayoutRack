# What was measured

Each row is a fact about a tool's output on geometry LayoutRack generates,
not a reading of documentation. Phase 0, 2026-11-28.

Tools:

- KLayout 0.30.8 and Magic 8.3.629 from `nix develop .#check`.
- Calibre 2026.1 on a licensed host. Only its default check forms are
  listed here; option variants are recorded privately (`docs/dev/PLAN.md`
  section 9).
- Reproduce with `nix develop .#check -c tools/measure/run.sh OUT`. It runs
  `tools/fixtures.py` through every tool and gives `OUT/matrix.tsv`.

## 1. DRC semantics on the fixtures

Limits: width and space 140 nm, enclosure 60 nm, area 0.083 µm², on sky130
met1 (68/20) and two neutral layers. ✓ = flagged, · = not flagged.

| case | geometry | KLayout default | KLayout `square` | KLayout `projection` | Magic (tech only: Manhattan) | Magic + `drc euclidean on` (the PDK's rc) | Calibre default | Calibre `<=` |
|---|---|---|---|---|---|---|---|---|
| w.at / s.at / s.hier.at | exactly at the limit | · | · | · | · | · | · | ✓ |
| w.below / s.below / s.hier.below | 10 nm under | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ |
| s.diag.100 | corners dx = dy = 100 (Euclid 141.4) | · | ✓ | · | ✓ | · | · | · |
| s.diag.90 | corners dx = dy = 90 (127.3) | ✓ | ✓ | · | ✓ | ✓ | ✓ | ✓ |
| s.diag.exact | corners 84, 112 (exactly 140) | · | ✓ | · | (grid) | (grid) | · | ✓ |
| s.runlen0 | gap 130, projections meet at a point | ✓ | ✓ | · | ✓ | ✓ | ✓ | ✓ |
| s.touch_point | two squares touching at one corner | ✓ (width and space) | ✓ | · | ✓ | ✓ | · | · |
| s.notch.below | slot of 130 in one polygon | ✓ (`space`, `notch`; not `isolated`) | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ |
| s.shield | A, thin B, C in a row; A–C 130 | 2 pairs (shielded); 3 with `transparent` | | | measures A–C through B | same | 3 pairs (A–C measured) | |
| w.rot45.fail / s.rot45.fail | 45° rectangle 134.4 wide / apart | ✓ | ✓ | ✓ | · | · | ✓ | ✓ |
| w.acute | 21.8° wedge tip | ✓ (width) | ✓ | ✓ | angle rule `x.3a` only | same | · | · |
| e.below | enclosure 50 | ✓ | ✓ | ✓ | n/a | n/a | ✓ | |
| e.zero | inner flush with outer | ✓ | ✓ | ✓ | n/a | n/a | · | |
| e.cross / e.disjoint | inner sticks out / lies outside | · (only `not_inside` flags) | · | · | n/a | n/a | · | |
| e.concave | inner 45, 45 off a concave vertex (Euclid 63.6) | · | ✓ | · | n/a | n/a | · | |
| a.at / a.below | area exactly / under 0.083 | · / ✓ | | | (grid) / ✓ | (grid) / ✓ | · / ✓ | ✓ / ✓ |

What follows from it:

- **Every tool uses `<`.** A value exactly at the limit passes. KLayout's
  `with_area(0..0.083)` is half-open in the same way.
- **The metric.** KLayout and Calibre measure Euclidean by default, and
  `square` agrees between them. Magic's metric is not in its tech file:
  - with the tech file alone, Magic measures Manhattan;
  - sky130's `.magicrc` sets `drc euclidean on`.

  A Magic deck is therefore its tech file plus its rc script.
- **Shielding.** KLayout shields by default, and `transparent` turns that
  off. Calibre's default and Magic do not shield.
- **Touching corners.** KLayout and Magic flag two shapes touching at one
  point. Calibre's default does not.
- **Zero enclosure.** KLayout's `enclosing` flags a flush inner shape.
  Calibre's default does not. Neither flags an inner shape that sticks out
  or lies outside; that is a separate `not_inside` check.
- **Acute tips.** KLayout's width check flags a wedge tip. Calibre's default
  does not. Magic catches it only through its 45/90-degree angle rule.
- **45° geometry.** Magic measures distances along x and y even on 45° edges.
  A 45° bar of normal width 134.4 nm is clean in Magic, in both metric modes,
  and flagged by KLayout and Calibre.
- **Grid.** Magic snaps GDS input to the sky130 tech's 5 nm grid
  ("Input off lambda grid ... snapped"). Fixture cases with 1 nm offsets
  (s.diag.exact, a.at) do not measure Magic.
- **Projection.** KLayout `projection` flags nothing where edges do not
  overlap in projection (s.diag.*, s.runlen*).
- **Hierarchy.** Shapes placed through instances, one rotated by 180°, give
  the same result as flat shapes in all three tools.

## 2. The sky130 decks against each other

44 standard cells (`sky130_fd_sc_hd`, every 10th), each 20 µm from the next:

- **KLayout:** `sky130A_mr.drc` with FEOL and BEOL reports nothing.
- **Magic, tech file only (Manhattan):** about 1,400 markers. `poly.1a`,
  `poly.2`, `li.1`, `li.3`, `licon.14` and `mcon.2` come from corner
  measurements. The same markers appear when the cells are loaded from
  Magic's own `.mag` views, and they vanish with `drc euclidean on`.
- **Magic with `drc euclidean on`, as the PDK sets it:**
  - only `LU.2`, `LU.3` and `nwell.4` remain, on 42–43 of the 44 cells;
  - these are tap and latch-up rules for a cell standing alone;
  - KLayout's deck does not implement them.
- **No disagreement on any rule both decks have.**
- **Re-measured after the audit corpus fixed the Magic driver.** `drc listall why`
  on a hierarchy drops errors found inside subcells, and the driver now checks a
  flat copy. The result was unchanged:
  - `drc(full)`: the same `LU.2` (507 on 42 cells), `LU.3` (502) and `nwell.4` (47);
  - `drc(fast)`: clean;
  - KLayout: no markers.
- **Rule ids:** Magic's deck names 168 rule ids and KLayout's 221. Only 62
  are spelled the same (`diff/tap.1` vs `difftap.1`, `met1.2` vs `m1.2`).

## 3. Reading decks by running them

**KLayout DRC decks run in mruby 4.0:**

- `sky130A_mr.drc` ran with a stub prelude of about 70 lines.
  - 930 recorded calls, all 224 `.output` rules, each with its source line.
  - That covers the reopened `DRC::DRCLayer` class with its per-polygon
    block, `drc(...)` expressions, `$switch` globals and
    `if backend_flow = AL`.
- **The same run in a sandboxed mruby:**
  - an amalgamation with no io, dir, socket or process gems;
  - its source has no `fopen`, `popen`, `system`, socket or `exec` call;
  - built with `zig cc` 0.17.1, it gives the same 930/224;
  - so does the Windows build, run under Wine.
- **mruby's float reader is not correctly rounded.** The literal `0.3` and
  `"0.3".to_f` differ from `3.0/10` by one unit in the last place, and
  mruby's `%.17g` shows it.
  - Rounding to 15 significant digits gives back every literal in the
    deck: 179 float arguments, all exact, as counted by the phase 4a tracer.
    (An earlier count of 290 also matched numbers inside message strings
    such as `"... : 0.14um"`; corrected.)
  - The 14 other values are computed (`1.dbu`, `0.2 + 1.dbu`). They depend
    on the layout's database unit, not just on the deck.

**Netgen setups run in Tcl 8.6.16:**

- `sky130A_setup.tcl` ran in a safe child interpreter.
  - 1,285 recorded calls (89 `permute`, 934 `property`, 87 `equate`), each
    with its line.
  - The one query about Netgen's state (`model blackbox`) was run both
    ways.
- The setup is partly a program over the design: 16 `regexp` tests on
  standard-cell names decide what applies to which cell. With a symbolic
  cell in `cells list`, they come out as 16 pattern rules, such as
  `sky130_fd_sc_*__decap_N` cells getting `property parallel enable`.
- The safe interpreter refuses `exec` (`invalid command name`).

**Calibre TVF:**

- A recording stub of about 30 lines in a safe Tcl interpreter was tried on
  a TVF file with loops, procs, rule checks built in a proc, an inline
  `expr`, a verbatim block and a branch on the TVF argument.
- It gave the same SVRF as Calibre's own TVF expansion, line for line after
  whitespace and comments are normalised, for both argument values.

## 4. Building the interpreters

| | Linux x86-64 / arm64 (glibc 2.28) | macOS x86-64 / arm64 | Windows x86-64 | wasm32-wasi |
|---|---|---|---|---|
| mruby 4.0 amalgamation, `zig cc` | ✓ | ✓ | ✓ after one line: mruby picks `__builtin_setjmp` for MinGW when clang reports GCC 4; excluding `__clang__` fixes it | ✗: needs setjmp, which needs the WebAssembly exception-handling proposal |
| libtcl 8.6.16 static, `zig cc`, its own configure | ✓ | arm64 ✓ | ✓ (`libtcl86.a`; only the tclsh resource step fails, which is not needed) | not tried |

- Generating the amalgamation needs Ruby and rake once. After that it is
  two files: `mruby.c` (2.5 MB) and `mruby.h`.
- Tcl needs its script library (`init.tcl` and the rest) embedded, since no
  install path exists.

## 5. ERC in KLayout

- **Floating gates.** A floating-gate check written as a loop over the
  extracted netlist flagged the two transistors whose gates are unconnected,
  and not the one whose gate is wired to another drain. Its markers are the
  gates' polygons, in a report database.
- **Soft connections, same net name.** With `soft_connect(contact, nwell)`,
  `connect_implicit("VDD")` and `top_level(true)`, two VDD pieces joined only
  through an n-well stop extraction with a must-connect error that names the
  shape.
- **Soft connections, different net names.** Two differently named nets
  (VDD, X) joined only through one n-well produce no log entry and no error.
  That case needs its own check.

## 6. KLayout recipes for Magic rules

For each Magic DRC construct in sky130A.tech, a KLayout DSL recipe is
compared with Magic on generated cases. Magic runs with the tech file,
`drc euclidean on` and style `drc(full)`. Each recipe starts from GDS layers
and composes the Magic type through `cifinput` where that matters: mcon
arrays merged, via2 grown 40, mimcap = met3 and capm.

- Reproduce with `nix develop .#check -c tools/measure/recipes.sh OUT`,
  which writes `OUT/recipes.tsv`.
- Recipes, case tables and quoted tech lines are in
  `docs/dev/klayout-recipes.md`.
- Verdicts compare which cases are flagged.
  - `exact` = the same cases.
  - `conservative` = KLayout flags more, on the cases named.
  - `permissive` = KLayout flags fewer.

| construct | rule tested (tech line) | recipe (core) | verdict |
|---|---|---|---|
| `width` | met1.1 (4424) | `width(d, euclidian, angle_limit(45))` | conservative: 45° shapes and tips under 45° only |
| `spacing touching_ok` | met1.2 (4425) | `space(d, euclidian, transparent)` | conservative: 45° shapes only |
| `spacing touching_illegal` | capm.8 (4724) | `a.separation(b, d)` + `a & b` | exact |
| `spacing surround_ok` | capm.11 (4726) | `separation` from capm edges with no met3 beyond, plus the first d of the next edge clockwise | exact; the KLayout deck's `not_interacting` form is conservative and permissive |
| `spacing corner_ok` | poly.5 (4606) | `separation(...).not_interacting(types3)` | exact |
| `surround absence_illegal` | met1.4 (4428) | `enclosing(d, euclidian)` + `inner - outer` | conservative: 45° shapes only |
| `surround directional` | met1.5 (4430) | `inner.enclosed(outer, d, projection, one_side_allowed, two_opposite_sides_allowed)` | exact |
| `surround absence_ok` | rdl.3 (4584) | `enclosing` + `inner.interacting(outer) - outer` | exact |
| `overhang` | poly.8 (4192) | `(gate.edges - sd.edges).extended_out(d) - poly` | exact |
| `extend` | diff/tap.4 (4084) | `(a.edges & b.edges).extended_in(d) - a` | exact |
| `edge4way`, cornerDist 0 | diff/tap.5 (4153) | `(t1.edges & t2.edges).extended_in(d) & not_OK` | exact |
| `edge4way` with corner extension | psd.5b (4134) | the edge area plus d × d boxes past each end of a butted edge | exact |
| `area` | met1.6 (4426) | `with_area` on `Region#merged(true, 0)` (corner-touching shapes kept apart) | exact |
| `angles` | x.3a (4433), x.2 (4407) | `edges.without_angle(...)` | exact |
| `widespacing` | met1.3b (4436) | `open(wwidth/2)`, then `separation(m1 - wide, d, without_touching_edges)` | exact |
| `cifspacing` | met1.3a (4445) | the cifoutput layer composed, then `space` | exact |
| `cifmaxwidth bend_illegal` (width 0) | licon.16 (4162) | the cifoutput layer composed, output as is | exact |
| `cifmaxwidth bend_illegal` (width 0) | met1.7 (4442) | `holes.with_area(nil, 0.14)` | conservative: Magic never flags met1.7 |
| `exact_overlap` | mcon/li (4418) | tiles composed per cell instance, `not_in(merged)` (Ruby template) | exact |
| `rect_only` | capm.7 (4720) | `corners(1.0 .. 180.0)` (concave corners) | exact |
| `edge`, `maxwidth`, `cifwidth`, `off_grid`, `notch` | not in sky130A.tech | | not measured |

What follows from it:

- **Options.** Magic's options map onto KLayout as follows:
  - unshielded is `transparent`;
  - Manhattan is `square` (all seven diagonal cases agree);
  - corner touching is KLayout's default;
  - 45° wedge tips need `angle_limit(45)`.
- **Touching corners can be ignored.** KLayout's `without_touching_corners`
  does it, so section 1's Calibre default has an exact KLayout form.
- **The default style is not the full rule set.** Magic's default is
  `drc(fast)`, which leaves out every `cif*` rule. sky130's rc does not
  change it.
- **Tile fracturing reaches across a cell.** A 21.8° tip fails met1.1 or
  passes depending on whether another shape in the same cell has a vertex at
  its height.

## 7. Magic → KLayout translation audit

Magic 8.3.629 runs sky130A.tech with style `drc(full)` and `drc euclidean on`
(read from the PDK's `.magicrc`, as `runs.job` now does). KLayout 0.30.8 runs
the deck `layoutrack translate --from magic --to klayout sky130A.tech --switch
drc_variant=full` writes. Both run on one GDS of 153 cases: every
`recipe_fixtures.py` case and every met1 case of `fixtures.py` (`p0.*`) on the
5 nm grid, built by `tools/make_audit_fixture.py`.

- Reproduce with `nix develop .#check -c tools/measure/audit_magic_klayout.sh OUT`.
  It writes `OUT/audit.tsv`: one row per rule × case that either tool flags,
  with both marker counts, a verdict, and the translation report row that
  explains a disagreement.
- Verdicts are by case, as in section 6: `agree` means both tools flag the
  case.

| verdict | rule × case rows | where |
|---|---|---|
| agree | 163 | 33 rules on 99 cases: width, every spacing form, all three surround forms, overhang, extend, edge4way, area, angles, rect_only, the `cif*` rules |
| conservative | 10 | met1.1 on width.diag45, width.rot45, width.acute_iso and p0.w.{diag45.fail, rot45.fail, acute}; met1.2 on space.rot45, p0.s.rot45.fail; met1.4 on sur.chamfer (45° geometry or a tip under 45°); met1.7 on cmw.below (Magic's `close` fills no hole) |
| approximated / unexplained | 0 | |

Each conservative row matches a `conservative` report row of the translation
for that rule. exact_overlap is the one construct not written: its 8 rules are
`unsupported` rows. Magic flagged xov.partial and xov.abut in one of three runs
on this fixture (and in every run on `recipes.gds`), so whether its subcell
overlap check fires is not stable here.

**The deck.** Both variants are one deck with the `cif*` rules under `if
["full"].include?($drc_variant)`. Of 245 checks under `fast`, 237 are written
and 8 (exact_overlap) are unsupported. Under `full`, 259 of 276 are written.
The 9 more that are not are the rules whose layers need `bridge` (nwell.8 ×2,
diff/tap.21), `grow-min` (the three rpm rules), `mask-hints` (hvi.5 ×2) or
`boundary` (tunm.8). Both run on the fixture with exit status 0 and no log
warning, in about 8 s.

**Undefined CIF names in `cifinput`.** sky130's input style names CORELI,
pfetexpand, mvpfetexpand and mvrdpioedge in `and`/`and-not` lines, and no line
of the style defines them. A GDS with ndiff (DIFF+NSDM, which has `and-not
CORELI`), psd (`and-not pfetexpand`), mvpdiff (`and mvpfetexpand`) and pdiff
was read, and `what` was probed in each:

| probe | Magic's types there |
|---|---|
| diff + nsdm | `pwell ndiff` |
| tap + psdm | `pwell psubdiff` |
| diff + psdm + hvi in nwell (`and mvpfetexpand`) | `nwell mvpdiff` |
| diff + psdm in nwell | `nwell pdiff` |

So Magic ignores an operation whose only operand is an undefined name. `and X`
is not "and nothing": mvpdiff still forms. The Magic reader now drops such an
operation, with an `assumed` warning. Before, it made ndiff, psd and every type
built on them `unsupported`. The recipes, which leave CORELI out, were already
exact on ext.* and e4c.*.

**`bloat-all`.** Magic's manual (opencircuitdesign.com/magic/techref/maint2.html,
cifoutput) says it "takes all tiles of types _layers_, and grows to include all
neighboring tiles of types _layers2_", and the result is or'ed with the CIF
layer. The reader lowers it to `or(layer, interacting(layers2, layers))`. The
seeds are only selectors: tiles of the seed types that are not in `layers2` are
not added.
- That is what makes licon.16's `tap_missing_licon` the varactor tiles
  (klayout-recipes.md licon.16).
- The audit has licon.16 agreeing on cmw2.var, cok.cross and cok.end, and clean
  on every other case.

KLayout's `interacting` also selects a polygon that meets the other layer at a
single corner point. Measured: 2 of 2 selected, one meeting at an edge and one
at a corner. The canonical `interacting` takes area or an edge only, so the
writer emits `a.overlapping(b) | a.interacting(a.edges & b.edges)`.

**`grow-min`, `bridge`.** The manual's `grow-min` "looks for geometry where the
width or height is less than _amount_, and expands in that direction". The
expansion depends on each shape's own extent, which no canonical operation
says. So the rules on `rpm_generate` and `mvnwell` stay unsupported. They are
`drc(full)` rules only, and `mvnwell` also needs `bridge`.

**Magic's `area` skips regions of contacts alone** (found by this audit:
met1.6 on sur.absent).

| geometry | met1.6 flagged |
|---|---|
| a lone mcon | · |
| mcon with met1 exactly over the cut | · |
| mcon in a 230 × 230 met1 | ✓, boxes on the met1 tiles only |
| a 200 × 200 met1 | ✓ |

The reader now lowers `area L` to `area(interacting(L, L without its contact
types))`. The writer checks the area first, with corner-touching shapes kept
apart, and then selects. A contact with met1 exactly over it still differs:
Magic paints the contact over the metal, and the reader does not model paint
order. The reader says so in a warning row.

**`overhang`** is written as the edge rule Magic's `drcOverhang` builds (Magic
`drc/DRCtech.c`): `edge4way layers1 space/p2,layers2 d layers1,layers2
space/p2,layers2 d`. The corner extension is left out, because its corner types
are the far side. Agree on ovh.* and cok.* for poly.7, poly.8 and var.4.

**KLayout facts the writer depends on** (each found as a disagreement, then
fixed):
- A bare integer is database units: `extended_in(1)` is 1 nm. Every length is
  written with a point (`1.0`).
- `a + b` concatenates without merging, and `space` on it flags the gap
  between two touching pieces: the 150 nm gate between two ndiff arms, in
  diff/tap.3. Unions are written `a | b`.
- With `*met1` holding the cut type mcon, `enclosing` of a lone cut measures
  zero on every side. The `directional` form takes only cuts that have outer
  material beyond them (`a.interacting(b - a)`), as Magic does (sur.absent:
  met1.4 flags, met1.5 does not).

**The test fixture.** `python/fixtures/sky130_drc_cases.gds` is 123 of the
cases. `make_audit_fixture.py` lists the other 30 in `EXCLUDED`, with reasons:
- 10 cases on 45° geometry or acute tips: the 9 conservative ones, and width.acute, whose
  Magic result depends on the other shapes at its height;
- 8 cases where Magic boxes the missing surround outside the cut and the deck
  marks the cut, which `compare` cannot pair;
- 9 diagonals at the limit, because `test_layoutrack.Audit` translates the tech
  text without its rc and so measures `square`;
- met1.7 and the two exact_overlap cases.

On the rest, Magic as `runs.job` runs it by default (`drc(fast)`, Euclidean
from the rc) and the default `fast` deck agree marker for marker under
`compare`.
- Between two tools, `compare` now matches a marker to any intersecting marker
  of the other run, because Magic draws one box per tile and KLayout one edge
  pair per violation.
- Runs of one tool are still matched one to one.

## 8. SVRF: measured Calibre behaviour and translation audits

Calibre 2026.1, run through `layoutrack.runs` (`job("calibre", "drc", ...)`,
`remote_run`, `calibre -drc -hier`) on the licensed host. Reproduce with
`nix develop .#check -c tools/measure/audit_svrf.sh OUT` (needs
`LAYOUTRACK_CALIBRE_HOST` and `LAYOUTRACK_CALIBRE_SETUP`). It writes
`OUT/options.tsv` (the rule variants below, marker counts per fixture case)
and `OUT/audit.tsv` (the two translation audits). Fixtures: `tools/fixtures.py`
(section 1's cases, layout dbu 1 nm) and `tools/measure/svrf_fixtures.py`
(`x.*`: two neutral layers A, B and an inner layer C; `fp.*`: FreePDK45).

### 8.1 The defaults the SVRF reader fills in

Each is what the plain form flagged; the reader writes it into every check it
lowers, and the writer leaves the keyword out only where this is the target's
meaning.

| option | plain form | measured |
|---|---|---|
| `metric` euclidean | `EXT M1 < 0.14` | flags s.diag.90 and s.diag.exact-1, not s.diag.100 or s.diag.exact |
| `cmp` as written | `EXT`, `INT`, `AREA` with `<` | nothing at the limit (w.at, s.at, s.hier.at, s.notch.at, a.at) |
| `shielded` false | `EXT M1 < 0.14` | s.shield: 3 pairs, A to C measured through B |
| `scope` both | `EXT M1 < 0.14` | flags s.notch.below (one polygon) and s.below (two) |
| `corner_touch` ignored | `INT`, `EXT M1 < 0.14`; `EXT A B < 0.1` | s.touch_point and x.corner not flagged |
| `acute` ignored | `INT M1 < 0.14` | w.acute not flagged; w.diag45.fail flagged once (its width), not at its tips |
| `zero_enclosure` ignored | `ENC INNER OUTER < 0.06` | e.zero not flagged |
| `outside` ignored | `ENC INNER OUTER < 0.06` | e.cross and e.disjoint not flagged |
| two-layer touching not a violation | `EXT A B < 0.1` | x.abut, x.corner and x.cross not flagged; x.gap (50 nm) flagged |
| a layer is every datatype | `LAYER M1 68` | reads 68/20 |
| `LAYER MAP` moves a datatype | `LAYER MAP 68 DATATYPE 20 1068`, `LAYER M1 68`, `LAYER M1M 1068` | M1 flags nothing, M1M flags what `LAYER M1 68` alone flags |
| a grid in database units | `OFFGRID M1 5 5`, layout dbu 1 nm | flags the cases with 1 nm offsets (a.at, s.diag.exact, s.diag.exact-1) |
| `LAYOUT USE DATABASE PRECISION YES` | with `PRECISION 200`, a 1 nm layout | compiles and runs (the sky130 translation below) |

### 8.2 What each option keyword adds

| written | adds, over the plain form | canonical option |
|---|---|---|
| `SINGULAR` | s.touch_point (`INT` and `EXT`), x.corner (two layers); not w.acute, not e.zero | `corner_touch` measured |
| `ABUT < 90` | `INT`: w.acute and the acute ends of w.diag45.*; `ENC`: e.zero; `EXT` one layer: nothing on these fixtures | `acute` measured (and, for `ENC`, `zero_enclosure` flagged) |
| `ABUT == 0` | `ENC`: e.zero; `EXT A B`: x.abut | `zero_enclosure` flagged; `touching_illegal` |
| `ABUT > 0 < 90` | `ENC`: not e.zero | `acute` measured without the flush edge |
| `EXCLUDE SHIELDED 4` | s.shield drops to 2 pairs | `shielded` true |
| `NOTCH` / `SPACE` | only s.notch.below / everything but s.notch.below | `scope` intra / inter |
| `SQUARE` | s.diag.100, s.diag.exact | `metric` square |
| `OPPOSITE` | only pairs whose edges project onto each other (s.below, s.hier.below, s.notch.below, s.rot45.fail, s.shield) | `metric` projection |
| `<=` | every at-limit case | `cmp` le |
| `OUTSIDE ALSO` | e.cross (3 edges), e.disjoint (4) | `outside` flagged |
| `RECTANGLE ENCLOSURE INNER OUTER GOOD 0 0.06 0 0.06` | none of e.* (each has 60 nm above and below; e.cross is not flagged either); flags x.lshape, an L-shaped inner shape well inside its outer | `enclose` `directional`, reported `approximated` |
| `A AND B` in a rule | x.cross | region output |

### 8.3 Reading FreePDK45

`calibreDRC.rul` (1,097 lines) reads with no error row: 195 layers, 156
checks (66 space, 24 width, 18 enclosure, 26 off-grid, 22 region rules), 12
connections. Its report: 22 `deferred` (the antenna `NET AREA RATIO` rules
and their accumulations, phase 7), 2 `skipped` (`DRC INCREMENTAL CONNECT`,
`GROUP`), 7 `approximated` (6 `RECTANGLE ENCLOSURE`, which also flags
non-rectangles; the first `SIZE`, whose corner cuts on spikes under 45° the
canonical square corner does not say), 1 `assumed` (`LAYOUT USE DATABASE
PRECISION YES`: the off-grid rules' 5-unit grid is kept as `5dbu`).
`calibreLVS.rul` reads with no error: 34 `deferred` (devices, macros, LVS
settings, labels: phase 6), its `INCLUDE $PDK_DIR/.../layer.inc` read as the
`layer.inc` beside it (`assumed`), `EXTENT` and five `CONNECT ... MASK`
reported `approximated`.

Written back (`translate --from svrf --to svrf`), both read as the same
canonical rules, and writing the rewrite again gives the same bytes.

### 8.4 Audit (a): sky130 Magic to SVRF, Calibre against Magic

`sky130A.tech` written with `--switch drc_variant=full`, run on Calibre;
Magic 8.3.629 with `drc(full)` and `drc euclidean on`; the cases of
`tools/fixtures.py` and `tools/measure/recipe_fixtures.py`. A row is a rule
and a case where either tool flagged something.

| rule kind | agree | conservative | approximated | unsupported | off grid |
|---|---|---|---|---|---|
| angle | 5 |  |  |  |  |
| area | 19 |  |  |  |  |
| edge_rule | 13 |  |  |  |  |
| enclose | 22 | 9 |  |  |  |
| extend |  |  |  | 5 |  |
| max_width | 39 | 1 |  |  |  |
| rect_only | 2 | 1 |  |  |  |
| space | 39 | 9 |  | 5 | 1 |
| width | 14 | 4 | 1 |  |  |

- Every disagreement has a report row the writer emitted: `conservative` where
  Calibre flags more (45° shapes, which Magic measures along x and y; a
  chamfered rectangle `rect_only` writes as `NOT RECTANGLE`; met1.7's hole
  fill; poly.5's `corner_ok`, written with touching shapes flagged, which
  also flags poly crossing or ending on diffusion), `approximated` (a width
  tip under 45°, which Magic flags depending on other shapes in the cell), or
  `unsupported` (rules not written: edge rules, extensions, `surround_ok`,
  exact overlap).
- s.diag.exact is off Magic's 5 nm grid (section 1) and is listed, not
  counted.
- The deck compiles and runs with no error. Measured forms: `width` as
  `INTERNAL ... SINGULAR`; one-layer `spacing` as `EXTERNAL ... SINGULAR`;
  spacing between nested type lists as the inner list's spacing plus
  `EXTERNAL inner (outer NOT inner)`; `widespacing` as
  `EXTERNAL wide (layer NOT wide)` with `wide = (SIZE layer BY w/2
  UNDEROVER) AND layer`; `surround absence_illegal` as `ENCLOSURE ... ABUT
  < 90 SINGULAR` (the options Magic leaves unset written to flag at least as
  much) plus `inner NOT outer`; `surround` otherwise plus `(inner
  INTERACT outer) NOT outer`; `surround directional` as `RECTANGLE
  ENCLOSURE inner outer GOOD 0 d 0 d`; `area` as `AREA`; `angles` as
  `ANGLE`; `cifmaxwidth` width 0 as `COPY`.

### 8.5 Audit (b): FreePDK45's deck against its SVRF rewrite

`calibreDRC.rul` and its rewrite, both on Calibre, on `svrf_fixtures.py`'s
`fp.*` cases (one per rule kind the reader lowers, at the limit and 5 nm
under, on FreePDK45's layers).

| rule | kind | case | source | rewrite |
|---|---|---|---|---|
| Active.4 | not | fp.enc.at | 1 | 1 |
| Active.4 | not | fp.enc.below | 1 | 1 |
| Active.4 | not | fp.not.inwell | 0 | 0 |
| Contact.3 | not | fp.rect.at | 1 | 1 |
| Contact.3 | not | fp.rect.below | 1 | 1 |
| Grid.6 | off_grid | fp.offgrid.off | 2 | 2 |
| Grid.6 | off_grid | fp.offgrid.on | 0 | 0 |
| Metal1.2 | space | fp.space1.at | 0 | 0 |
| Metal1.2 | space | fp.space1.below | 1 | 1 |
| Metal1.3 | enclose | fp.rect.at | 0 | 0 |
| Metal1.3 | enclose | fp.rect.below | 1 | 1 |
| Metal1.5 | space | fp.wide.at | 0 | 0 |
| Metal1.5 | space | fp.wide.below | 1 | 1 |
| Poly.1 | width | fp.width.at | 0 | 0 |
| Poly.1 | width | fp.width.below | 1 | 1 |
| Poly.3 | enclose | fp.enc.at | 0 | 0 |
| Poly.3 | enclose | fp.enc.below | 1 | 1 |
| Well.1 | and | fp.and.clean | 0 | 0 |
| Well.1 | and | fp.and.flag | 1 | 1 |
| Well.2 | space | fp.space2.at | 0 | 0 |
| Well.2 | space | fp.space2.below | 1 | 1 |

Every row agrees: each target rule flags its case one grid under the limit and not at it, in both decks; the rules that fire on every case (Active.4, Contact.3) fire alike.

### 8.6 Magic's edge4way in SVRF

The 13 `edge_rule` rows of 8.4 (diff/tap.5 ×2, psd.5a/b, nsd.5a/b, the mv variants, poly.7/8 and var.4 as
`overhang`) had no SVRF form. The forms follow `klayout-recipes.md` edge4way and were measured on Calibre
on the same fixtures (`recipe_fixtures.py`: `e4.*` for diff/tap.5, `e4c.*` for psd.5b):

| Magic | SVRF |
|---|---|
| `edge4way t1 t2 d OK 0 0` | `(EXPAND EDGE (t1 COINCIDENT EDGE t2) OUTSIDE BY d) AND bad`, `bad` = the types that are not `OK` |
| the same with corner types `K` and distance `c` | `((EXPAND EDGE (t1 COINCIDENT EDGE t2) OUTSIDE BY d) AND bad) OR (((EXPAND EDGE (t1 COINCIDENT EDGE K) OUTSIDE BY c EXTEND BY d) NOT (EXPAND EDGE (t1 COINCIDENT EDGE K) OUTSIDE BY c)) AND bad)` |

| case | Magic | Calibre (`COIN EDGE`, inside from t2 and outside from t1) | KLayout recipe |
|---|---|---|---|
| e4.at, e4.single, e4.corner | none | none | none |
| e4.below | 2 | 2 | 2 |
| e4.beyond | 1 | 1 | 1 |
| e4c.step50, e4c.step300, e4c.gap100 | 1 each | 1 each | 1 each |
| e4c.flush, e4c.psdup, e4c.gap130, e4c.diag100, e4c.diag80 | none | none | none |

Calibre's syntax, found as compile errors: a rule statement must be an operation (`A AND B`), not one
group (`(A AND B)`), and an operand is a layer name or one group, never `((...))`; an edge layer may be an
expression (`(t1 COINCIDENT EDGE t2)`) inside `EXPAND EDGE`. A rule whose minimum is 0 (a `squares-grid`
border of 0 gives `ENCLOSURE a b < 0`) is an error in Calibre (`NUM3`, the value must be positive) and flags
nothing, so the writer skips it with a `skipped` row. A corner type that is the first type itself would be
`COINCIDENT EDGE` of a layer with itself (`INP5`, identical input layers): the corner extension is not
written, with an `approximated` row.

Audit (a) re-run on the deck the writer now emits (`audit_svrf.sh`): the `edge_rule` row of 8.4 is 13 agree,
0 unsupported. The `plane`-limited form and Magic's two-way `edge` rule stay unsupported (neither is in
sky130A.tech). The audit lists 211 rows, 0 unexplained. Seven of the `enclose` rows (9 `calibre_more`: 2 conservative, 7
below) are `VIA2.implied.border`, the cut border of the implied via2 rules, flagged by Calibre on the `illegal.*`
mimcap cases: Magic never checks that border (it draws the cut with it), and the rule has no message, so the
audit could not name it; `svrf_fixtures.py` now keys such rules by id and counts an implied rule that Calibre
alone flags as explained. The implied rules are written by code this work did not change; the `ENCLOSURE ... < 0` it emits for a
border of 0 (mcon) is what stopped the deck compiling on Calibre, and is skipped now.

## 9. Magic writer: round trip and foreign rules

The Magic writer (`src/dialects/magic_write.zig`) writes canonical rules as
the base tech file with its `drc` section replaced, plus a cifoutput style
`lrdrc` when a rule needs a derived layer. Magic 8.3.629 from
`nix develop .#check`, run through `layoutrack.runs` with
`drc euclidean on`. Reproduce with
`nix develop .#check -c tools/measure/magic_roundtrip.sh OUT` (it runs
`python/test_magic_write.py`, which prints the counts below).

**Round trip, structural.** `translate --from magic --to magic sky130A.tech
--base sky130A.tech --rc-out OUT.magicrc`, then `read` of the result with
that rc:

- 279 checks and 440 layers, connections, devices and the three switches
  read back equal: ids, stages, expressions, options and conditions.
- The 8 `exact_overlap` rules are the only difference. Magic's
  `exact_overlap` takes no message, so their ids are line numbers
  (`magic.4375`, ...) and change with the line. Each has an info row.
- The write's report has 9 rows, all info: those 8, and "requires
  `drc euclidean on` in the Magic rc".
- Writing twice gives identical bytes, and writing the rules read back gives
  the same bytes again. Every section but `drc` is the base's own bytes.

**Round trip, behavioural.** Magic with the original and with the written
tech file, each in `drc(full)` and in the default style (`drc(fast)`):

| layout | style | markers | rules | agree |
|---|---|---|---|---|
| `tools/fixtures.py` | `drc(full)` | 35 | 4 | yes |
| | default | 36 | 4 | yes |
| `tools/measure/recipe_fixtures.py` | `drc(full)` | 296 | 32 | yes |
| | default | 242 | 26 | yes |
| 20 `sky130_fd_sc_hd` cells (every 20th by name, the first 20, 20 µm apart) | `drc(full)` | 412 | 3 | yes |
| | default | 0 | 0 | yes |

Two facts were found on the way, each a fix:

- **A plane qualifier names a different Magic layer.** `surround mcon/m1
  *met1 60 directional` (met1.5) written as `surround viali *met1 60
  directional` flagged 23 more markers on the recipe fixtures. The Magic
  reader now keeps a plane-qualified type list (`mcon/m1`) as a layer of
  that name instead of the type's own layer.
- **Magic keeps one of two identical rules.** Two `spacing` lines that
  differ only in their message reported the first one's markers only. The
  writer therefore writes one line naming both ids (`(m1.s, m1.s.sh)`) and
  says so in an info row.

**Foreign rules.** `python/fixtures/foreign_sky130.rules.json` holds
GDS-level checks a KLayout or SVRF deck would contain, written with
`--to magic --base sky130A.tech`:

- Operands become Magic type lists by inverting the base's cifinput. GDS
  68/20 (met1) is `*metal1,rmetal1` and 69/20 (met2) is `*metal2,rmetal2`.
  These are the types cifinput reads from that layer, proved by truth table.
- That proof assumes two things, stated in a warning row: the layer's other
  datatypes (68/5, 68/16, 68/13, 68/15) lie inside it, and the contacts `*`
  adds lie on it.

Magic ran on `tools/fixtures.py` plus three cases of its own for the
met1 & met2 rule:

- `x.and.below` and `x.and.at`: the two metals overlap 130 and 140 wide.
- `x.met1only`: met1 130 wide with no met2.

34 cases were compared with their known answers. Three cases have
coordinates off Magic's 5 nm grid (`a.at`, `s.diag.exact`,
`s.diag.exact-1`); Magic snaps them, so they are not compared.

| rule | canonical | written as | rows | cases where Magic differs from the known answer |
|---|---|---|---|---|
| m1.w | width 0.14, Euclidean, `angled = normal`, `acute = measured` | `width *metal1,rmetal1 140` | permissive: 45° edges; permissive: acute tips | w.diag45.pass, w.acute (tips), w.diag45.fail, w.rot45.fail (45°): missed |
| m1.s | space 0.14, unshielded | `spacing ... 140 touching_ok` | permissive: 45° | s.rot45.fail: missed |
| m1.s.sh | space 0.14, shielded | the same line as m1.s | conservative: Magic shields nothing; permissive: 45° | s.rot45.fail: missed |
| m1.a | area 0.083 µm², `corner_touch = measured` | `area *metal1,rmetal1 83000 140` | none | none |
| via.enc | via (68/44) enclosed by met1 0.055 | not written | unsupported | cifinput grows via1 into contact tiles (`grow 5`, `grow 50`), so no type is read from the cut alone, and Magic has no CIF-level enclosure rule |
| m12.w | width 0.14 of `met1 & met2` | `templayer lr_1 *metal1,rmetal1` / `and *metal2,rmetal2` in `lrdrc`, `cifwidth lr_1 140` | permissive: 45° | none |
| m1.ang | edges at multiples of 45° | `angles *metal1,rmetal1 45` | none | none |

What follows from it:

- **The non-exact rows are accurate.** Every case where Magic differs from
  the known answer is a 45° edge or an acute tip, which the rules' rows
  name. The rules with no row agree on every case.
- **The shielded rule errs the way its row says.** On these cases,
  shielding changes which pairs are measured, not which cases are flagged.
- **The writer's choices that are not measured here:**
  - An `area` rule with no horizon gets Magic's `minedge` from the smallest
    width rule on the same operand (140 here), else one drc unit.
  - A two-layer spacing with no adjacency word is written `touching_illegal`
    (conservative row).
  - An enclosure with no presence word is written `absence_ok`
    (conservative row), or `absence_illegal` when `outside = flagged`.
- **What Magic cannot be given, as written:**
  - a GDS layer that cifinput sizes, such as a via cut grown into contact
    tiles;
  - a derived layer checked by anything but width, spacing, area or
    maxwidth;
  - `cmp` other than `lt`;
  - lengths off the drc units or with a dbu term;
  - `xor`, `holes`, `with_area`, `gds_any`, `extent` in a derivation;
  - a rule under two switches.

## 10. TVF: capture against Calibre

LayoutRack's own TVF decks (`exec/tests/tvf/`) expanded by Calibre 2026.1's TVF
preprocessor on the licensed host (`exec/tests/tvf/calibre.sh`), against
`exec.captureTvf` (`cd exec && nix develop .. -c zig build test`):

- **Equal on every deck.** 14 expansions of 13 decks (loops, rule checks built in
  procs, layer assignments with `expr`, verbatim text, the TVF argument absent,
  `fast` and `full`, `namespace import tvf::*`, a `source`d helper, the
  global-variable table across two files, a Tcl error, an unknown and a
  runtime-only command): line for line, after trimming blanks and dropping empty
  lines. Calibre's text is recorded beside each deck.
- **Header.** First lines `#!tvf`, `#! tvf` and `#!TVF` are TVF; a blank line before
  `#!tvf` is refused. `tvf::set_disclaimer S` writes S in place of the 14-line header.
- **Statements.** `tvf::KW words` (and `tvf::kw`, except for SOURCE, TRACE, UNIT,
  VARIABLE) writes `KW` and the words joined by one space, Tcl's quoting gone
  (`"a b.gds"` → `a b.gds`); an empty word writes nothing. There is no OPTION or
  DBCLASSIFY family. `tvf::SVRF MESSAGE x {}` writes `SVRF MESSAGE "x "`.
- **Rule checks.** The RULECHECK body runs in the caller's scope, its lines indented
  four spaces (`set_rule_check_indentation` changes it). `@`, COMMENT and OUTLAYER
  outside a RULECHECK, and a RULECHECK inside one, are errors. SETLAYER returns the
  name; `-getnames` lists names in Tcl array order, `-local` including the global ones.
- **Raw text.** VERBATIM writes its body as Tcl left it (backslash-newline is one
  space); `output_to_svrf` and `echo_to_svrf_file` write raw text, `do_echo_svrf`
  writes nothing, `block_transcript` drops what follows until `unblock_transcript`.
- **Two files.** `tvf::INCLUDE f.tvf` writes only `INCLUDE f.tvf`. `f.tvf` runs after
  the whole first file, in its own interpreter: none of the first file's Tcl
  variables, every global variable it set, even after the INCLUDE line.
  `name(i, j)` and `name i j` are one global key.
- **Errors.** A Tcl error, an unknown `tvf::` command and a runtime-only one
  (`tvf::sys_var`) all end the run as `invalid command name` errors; the SVRF written
  before stays. Tcl is 8.6.16; `expr {010}` is 8.
- **Not reproduced.** `run_as_encrypted` (Calibre writes its SVRF encrypted, the
  capture in the clear); the comment lines `switch_conflict_check` writes between
  its guards; `open` for reading (refused by the sandbox).

## 11. Audit corpus: native and translated

Mutated sky130 standard cells through two deck pairs, 2026-11-28. Reproduce
with `nix develop .#check -c tools/audit_gate.sh OUT`, which builds the
corpus (`tools/mutate.py`), runs `tools/audit.py` per pair and writes
`OUT/<pair>/audit.tsv`.

- **Corpus:** all 438 cells of `sky130_fd_sc_hd`, each as a control and once
  per mutation kind: an edge moved out or in by 5 nm, out by the layer's min
  space or in by its min width (from `sky130A.tech` through `Rules.value`), one
  shape deleted, one contact or via cut deleted, a shape split in two, two
  neighbours joined across their gap, the cell flattened into the top, the
  cell nested one level deeper (inner placement R90, outer R270). 4,814 cases
  (4 fill cells have no neighbours to join), 81 batches of 60, cells 20 µm
  apart. Every mutant differs from its control (asserted by the generator).
- **Wall time** on this machine (16 cores, 8 runs in parallel): corpus
  28 s, native pair 77–88 s, translated pair 10–15 min (its KLayout deck
  takes about 50 s a batch); the gate 12–17 min.
- **Comparison:** markers are attributed to a mutant by their centre;
  per mutant and rule, KLayout ids are mapped to Magic's
  (`tools/rule_aliases/sky130A.tsv`: 41 by normalisation, 31 by hand, each
  with both decks' messages) and the two marker sets agree when every marker
  of each lies within 200 nm of one of the other's. Magic boxes the tiles of
  a violation, which reach up to the rule distance from the edges KLayout
  reports. Native semantic rows by tolerance: 978 at 5 nm (one grid), 850 at
  100, 849 at 200, 847 at 1300.

**Native** (sky130 Magic, `drc(full)`, Euclidean; sky130A_mr.drc, `feol=1
beol=1`), rows of (mutant, rule):

| kind | rows | what |
|---|---|---|
| agree | 775 | both decks, same places |
| coverage | 15,805 | one deck only: LU.2, LU.3, nwell.4 on nearly every cell (as in section 2), then poly.7/8/11, licon.5a/5c/7/8/8a/11/14, diff/tap.2/8/9/11, hvi.5, li.c1/c2 (Magic), licon.17 and ct.4 (KLayout) |
| semantic | 849 | same rule, different markers; 546 mutants; all explained by the 28 classes in `tools/audit-baseline.tsv` |

- Controls, splits, flattened and re-nested cells and deleted cuts add no
  semantic row: hierarchy and fragmentation change nothing in either deck,
  and a missing cut is for LVS to find. Two controls (`tapvgnd_1`,
  `tapvgnd2_1`) fail met1.6 in both decks.
- 838 of the 849 rows are Magic flagging where KLayout does not. The
  classes, by cause:
  - **Magic's layers are more than the drawing purpose.** li is 67/20 plus
    the pin purpose 67/16 plus every licon and mcon contact type; metal1 is
    68/20 plus 68/16 plus mcon and via; nwell is 64/20 plus 64/16 plus every
    pfet area grown 180 nm. Moving or deleting a drawn shape leaves those as
    slivers, notches and islands: li.1, li.3, li.6, met1.2, met1.5, met1.6,
    nwell.1, nwell.2a. In the other direction, a shrunk li that KLayout
    finds under li.6 keeps its area in Magic.
  - **Magic's contacts are compositions.** A licon type is the cut AND li
    AND the layer below; an edge moved into a licon narrows it below
    licon.1. KLayout measures the drawn cut.
  - **Magic's diffusion and device types come from the implants.** A diff
    joined or grown across the n/p boundary fails diff/tap.3 between nfet
    and p-active types; a new or changed fet leaves a poly type narrower than
    poly.1a. KLayout measures the merged 65/20 and 66/20 polygons.
  - **li.5 is defined differently:** Magic flags poly-contact overlap below
    80 nm in one direction, KLayout a licon with two adjacent edges under
    80 nm.
- No native semantic disagreement is left unexplained.

**Translated** (sky130 Magic vs `lr.translate("magic", "klayout")` with the
rc and `drc_variant=full`, the phase 2 writer in this tree on 2026-11-28): 16,261 agree, 153
coverage (hvi.5, which the writer leaves out), 6,520 semantic in 100 classes,
none in the baseline: they are open translation errors, and the gate fails on
them. LU.2, LU.3 and nwell.4 now agree. The largest classes flag unmutated
controls: li.c2 on 401 of 438 cells, poly.2 on 105, diff/tap.3 on 5. Then
licon.7 (Magic only) and licon.16 (KLayout only) on deletes, met1.6 on
deletes (KLayout only), nwell.1 and nwell.2a on joined diffs (Magic only).
With the corpus unchanged, a fix shows as classes leaving this list.

Found while building it, fixed in `layoutrack.runs`:

- Magic's `drc listall why` from a hierarchy leaves out errors found inside
  subcells that no top-level check area covers: 22 cells 25 µm apart listed
  nwell.4 for 15 of them, 20 when checked flat. A third of the corpus lost
  all its Magic markers this way. The Magic driver now checks a flat copy.
- `drc check` misses a violation on the edge of the area it checks: a
  160 nm li bar whose right edge is the layout's is not flagged. The driver
  now checks 1 µm past the cell.
- KLayout deep-mode reports put an item in the cell it was found in; its
  references place it in the top (`results` now does, once per reference).

## 12. Value sources: LEF, IHP, FreePDK45

Measured by `python/test_sources.py` (12 tests) and `tools/measure/value_crosscheck.sh`
(the TSV: key, each side's values in nm or nm², verdict, the `file:line` each side
states it on). LEF semantics are the Si2 LEF/DEF 5.8 reference's, LEF Syntax, "Layer
(Routing)" and "Layer (Cut)".

**Tech LEFs read.** No `unknown_construct` row in any; every other statement is a
`deferred` or `skipped` row (one per kind, first line and count), and each layer with
no `layer_names` entry an `assumed` row.

| input | layers | statements lowered → checks | rows (statements) |
|---|---|---|---|
| sky130 `sky130_fd_sc_hd__nom.tlef` | 13 | 41 → 50 | deferred 17 (128), skipped 8 (25) |
| IHP `sg13g2_stdcell/lef/sg13g2_tech.lef` | 19 | 46 → 100 | deferred 21 (203), skipped 6 (24) |
| gf180 lambdapdk `gf180mcu_5LM_1TM_9K_9t_tech.lef` | 13 | 37 → 45 | deferred 19 (158), skipped 14 (28) |
| FreePDK45 lambdapdk `freepdk45.tech.lef` | 22 | 39 → 227 | deferred 9 (107), skipped 6 (33) |

Deferred: `VIA`, `VIARULE GENERATE`, `SITE`, `PROPERTYDEFINITIONS`/`PROPERTY`, `ANTENNA*`,
density, current density, electrical data, `SPACING ... ADJACENTCUTS`, `MINIMUMCUT`,
`ARRAYSPACING`, `PREFERENCLOSURE`. A `SPACINGTABLE PARALLELRUNLENGTH` becomes one
`space` per cell (a row past the first `wide_width = w + 1dbu`, a column past the first
`min_projection = l + 1dbu`: the reference's lookup is strict, `>`); all four PDKs'
tables are monotone, so the cells equal the lookup. IHP's `TopMetal2` states
`SPACING 2` and a table whose first cell is 2: one check.

**Round trip.** LEF → canonical → LEF → canonical is structurally equal (the rules
JSON, messages blanked: the reader's name their line) for sky130 and IHP, and the
second LEF is the first byte for byte; writing twice gives the same bytes.

**Magic → LEF.** `sky130A.tech` with SpiceRack's `sky130A.json` layer table: LEF
layers from the connections (li1, mcon, met1, via, ... met5, glass); met1 comes out
`WIDTH 0.14`, `SPACINGTABLE` rows `0 0.14` and `3 0.28` (Magic's `wide_width 3.005` on
its 5 nm grid is LEF's `> 3`), `AREA 0.083`, mcon `ENCLOSURE ABOVE 0.03 0.06`: Magic's
met1.1, met1.2, met1.3b, met1.6, met1.4/.5. Each check on a derived operand
(`*m1,rm1`, `interacting(allm1,*obsm1, ...)`) is `permissive` (43); each Magic option
LEF cannot state (metric, angled, shielded, ...) is `unsupported` naming who can
(987); 34 checks under other switch values are left out (one row).

**IHP rule values.** `libs.tech/klayout/tech/drc/rule_decks/sg13g2_tech_default.json`
(the file IHP's KLayout deck reads; 378 entries, not ~900): 377 values, each exactly as
written; `LBE_h: "No value"` is a row (line 345). No entry names its kind, so none is a
width or space check: `value()` finds nothing.

**FreePDK45 `rules.txt`.** 40 `drc` rows become checks with the published values; 7
`saveDerived` rows (layer derivations) are `unsupported`, 2 commented-out rules
(`com` with a value: Well.3, Contact.7; Calibre has neither) are `skipped`.

**Cross-checks.**

- sky130 LEF vs Magic (by kind and layer): 21 equal (li1, mcon, met1-met5 width,
  space with the wide-spacing row, area), 4 LEF only (mcon/li1 enclosure 0,
  `MINENCLOSEDAREA` met1/met2, via4/met4 enclosure), 15 different: every via layer's
  width, spacing and enclosure. Magic's via types are drawn with their surround, and its
  own ids say so: `width via` 150 (tlef:130) vs 260 "via.1a + 2 * via.4a"
  (sky130A.tech:4453), `space via` 170 (tlef:131) vs 60 "via.2 - 2 * via.4a" (4454).
- FreePDK45 `rules.txt` vs its Calibre deck (by id): 38 equal, 116 Calibre only, 2
  different: Poly.6 0.05 (rules.txt:17) vs 0.075 (calibreDRC.rul:96); Metal1.4 is a
  0.00845 µm² area rule in rules.txt (39) and a 0.035 enclosure in Calibre (192).
- IHP JSON vs IHP's KLayout deck: waits. The KLayout reader stops on
  `ihp-sg13g2.drc` (line 90, `Pathname` not stubbed; `# %include` not expanded).

**Layer map.** The sky130 LEF with layer names gives 12 drawn layers; `pwell` has no
GDS number in the table and is an `unsupported` row. KLayout 0.30.8 in batch mode
(`klayout -b`, `pya.LayoutView().load_layer_props`) loads the `.lyp` with every layer's
name and `layer/datatype`.

## 15. Netgen setup writer

The sky130A Netgen setup round-trips through Python with all 576 compare settings,
their order, conditions and the `blackbox` switch intact. The comparison ignores only
the source line of each setting.

`python/test_lvs_netgen.py` sorts the 438 top-cell names in `sky130_fd_sc_hd.gds`
and takes the 40th, 80th and subsequent multiples of 40. The ten selected cells
and the inverter control give 11 library cells. Magic extracted each cell once and Netgen
compared it to `sky130_fd_sc_hd.spice` using each setup in a separate work directory.
Names below omit the common prefix `sky130_fd_sc_hd__`.

| Cell | Original setup | Written setup |
|---|---|---|
| `a22o_2` | Clean | Clean |
| `and2b_2` | Clean | Clean |
| `clkdlybuf4s50_2` | Clean | Clean |
| `dlrtn_1` | Clean | Clean |
| `fill_1` | No devices | No devices |
| `lpflow_lsbuf_lh_hl_isowell_tap_1` | Clean | Clean |
| `nand4bb_2` | Clean | Clean |
| `o21ai_2` | Clean | Clean |
| `o32a_2` | Clean | Clean |
| `sdfrtn_1` | Clean | Clean |
| `inv_1` (control) | Clean | Clean |
| `inv_1` (poly contact deleted) | Mismatch | Mismatch |

Both setups returned `clean=None` on the filler. The test checks Netgen's
diagnostic in each run. Deleting the inverter's licon on poly disconnects the input
from its gates and produces `clean=False` with both setups.

The literal Python slice `sorted(top_cell_names)[::40]` starts at index 0.
It selects 11 different cells and excludes the inverter control. The same test
also compares every cell in this slice using the original and written setups.

| Cell | Original setup | Written setup |
|---|---|---|
| `sky130_ef_sc_hd__decap_12` | No reference cell | No reference cell |
| `a22o_4` | Clean | Clean |
| `and2b_4` | Clean | Clean |
| `clkinv_1` | Clean | Clean |
| `dlrtn_2` | Clean | Clean |
| `fill_2` | No devices | No devices |
| `lpflow_lsbuf_lh_hl_isowell_tap_2` | Clean | Clean |
| `nand4bb_4` | Clean | Clean |
| `o21ai_4` | Clean | Clean |
| `o32a_4` | Clean | Clean |
| `sdfrtp_1` | Clean | Clean |

Netgen returned `clean=None` for the decap, absent from the reference SPICE, and
for the empty filler. The test checks the corresponding diagnostic from both runs.

## 14. LVS through Calibre

Calibre 2026.1 (`calibre -lvs -hier`), run through `runs.job("calibre", "lvs", ...)` and
`remote_run`. Everything below was observed on LayoutRack's own fixtures; the SVRF
statements and what they become are in the header of `src/dialects/svrf_lvs.zig`.

### 14.1 The run

The job writes a wrapper rule file in the work directory: `LAYOUT PATH/PRIMARY/SYSTEM`,
`SOURCE PATH/PRIMARY/SYSTEM SPICE`, `LVS REPORT "lvs.rep"`, then `INCLUDE` of the deck.

- A deck that also states `LVS REPORT` stops the run (a superfluous specification
  statement). The deck must leave the report to the wrapper: `calibreLVS.rul` states
  one and is run with that line removed; the written deck never states it.
- A rule file whose `PRECISION` differs from the layout's database unit stops the run
  (`calibreLVS.rul` says `precision 2000`, so its layout has a 0.5 nm unit).
- The report's verdict is the box under "OVERALL COMPARISON RESULTS": `CORRECT`,
  `INCORRECT` or `NOT COMPARED`; the transcript ends `LVS completed. <verdict>.`. The exit
  status is 0 for `CORRECT` and `INCORRECT` alike, 4 for a deck error.
- A mismatch is listed as `Error:` lines in the box and, per object, as rows under
  `DISC#` (`INCORRECT NETS`, `INCORRECT INSTANCES`, `PROPERTY ERRORS`, each row with a
  layout side and a source side). `results()` returns `clean` from the box and
  `mismatches` from those lines and rows.

### 14.2 FreePDK45 inverter

`tools/measure/fp45_inv.py` draws the inverter (layers of `calibreLVS.rul`; sizes at or
above the minimums of `calibreDRC.rul`; labels A, Y, VDD, GND on metal1);
`tools/measure/fp45_inv.sp` is the reference, with the device names the DEVICE statements
give (`PMOS_VTL`, `NMOS_VTL`). `mutant=1` leaves the NMOS drain contact out.

| Deck | Inverter | Drain contact deleted | NMOS `W` 0.25 in the reference |
|---|---|---|---|
| `calibreLVS.rul` (layer.inc inlined, its `LVS REPORT` removed) | `CORRECT` | `INCORRECT` (nets 5 and 4, instances) | `INCORRECT` (property errors) |
| the same deck read and written by LayoutRack | `CORRECT` | `INCORRECT` | `INCORRECT` |

- The report's instance and net counts of the written deck equal the original's. Gate
  recognition is on by default (`LVS RECOGNIZE GATES ALL` is printed for the written
  deck, which does not state it): both recognise the pair as one `_invv` gate.
- Deleting every `LVS COMPONENT`, `RECOGNIZE`, `REDUCE`, `FILTER`, `IGNORE` statement
  from the original leaves the inverter `CORRECT`.
- The `TRACE PROPERTY` lines (absolute `4e-9`) compare `W` and `L` in micrometres (`0.2 u`
  against `0.25 u`, error `0.05 u`).
- Read, `calibreLVS.rul` gives 18 hard connects, 10 labels, 3 supply names, 8 devices
  (`mos4`, with `element` `mp`/`mn`), 16 tolerances, 3 reductions and `require_pins`;
  no `deferred` row. The zero-area fallbacks of `AS AD PS PD` are one `approximated` row
  per device; the rest are `skipped` rows for settings with no canonical form.

### 14.3 What the run measured about SVRF

- A `CONNECT a b c BY v` joins `a` with `b` and with `c` through `v`; written pairwise it
  gives the same result. `CONNECT a` alone joins a layer's touching shapes.
- Two layers made of the same polygons are not joined by overlap: the gates of the sky130
  inverter sat on their own net (`9`) until the poly family was connected to the gate
  layer. Layers that overlap only through a shared member (`met2` and `met3` families
  share `via2`) joined to each other put every net of the cell into one (`Short circuit -
  Different names on one net`); only a layer made wholly of another is joined to it.
- A DEVICE pin layer must itself carry nets (a CONNECT names it, directly or through a
  layer it is joined to); otherwise the run stops (`cannot establish connectivity`).
- One DEVICE per seed and set of pin layers; one per element and model unless their pins
  swap alike (`different pin swappabilities in multiple device definitions`).
- A `TRACE PROPERTY` needs a DEVICE of that element and model, and a property that
  DEVICE's program computes; a property named like an SVRF keyword (`area`) is quoted.
- `LAYER MAP l TEXTTYPE t n` followed by `TEXT LAYER n`, `PORT LAYER TEXT n` and
  `ATTACH n conductor` takes the text of one text type as labels and ports: the six
  ports of `inv_1` were found. Two nets under one label give `Ambiguous label
  attachment`; two names on one net give `Short circuit`.
- A source netlist that calls a subcircuit it does not define (the library's PDK
  devices, `X0 ... sky130_fd_pr__nfet_01v8`) is `Source could not be read`, verdict
  `NOT COMPARED`. As an `M` element with the model name it is read.
- The library writes lengths as `w=650000u` with `.option scale=1e-6`. Calibre reads
  650000 u against the layout's 0.65 u: `PROPERTY ERRORS`, 100%. Divided by a million
  in the reference they agree.

### 14.4 sky130 on Calibre

The deck is `lr.read_file("magic", sky130A.tech, layer_names=...)` (connects and devices)
with the compare settings of `lr.read_file("netgen", sky130A_setup.tcl)`, written with
`stages=("lvs",)`, run on `sky130_fd_sc_hd__inv_1` of the library GDS against the
library's SPICE with the two changes above, made by `layoutrack.refnet.calibre`
(SpiceRack reads the library in its ngspice dialect, turns each call of an undefined PDK
subcircuit into an `M` device and multiplies `w` and `l` out to metres, and writes the
netlist). The verdicts below are the same as with the two regular expressions that did this
before.

| Layout | Calibre | native Netgen (Magic extraction) |
|---|---|---|
| `inv_1` | `CORRECT` (6 ports, 6 nets, 2 devices) | clean |
| `inv_1`, poly contact deleted | `INCORRECT` (nets differ, `Connectivity errors`) | not clean (`disconnected node: A`) |

The verdicts agree. The writer's report for the whole deck has 451 `unsupported` rows,
each with its line and "Dialects that can:"; by cause:

- 277 `parallel`/`series` settings: 203 merge by a property rule (SVRF states enable or
  disable), 74 name a class that is neither a built-in type nor a written device.
- 46 `permute`, 2 `ignore_class` and 1 switch-conditional `equate_pins`: SVRF swaps the
  pins of its built-in devices itself and has no statement written for the rest.
- 83 `tolerance`: 36 for a name that is no extracted device (library cells), 46 for a
  property the written program does not compute, 1 with both a relative and an absolute
  part.
- 21 device property programs not written (capacitor, diode and bipolar: only MOS and a
  resistor's sheet resistance have an SVRF form) and 20 DEVICEs not written (SVRF takes
  one per seed and pin set, and one pin layout per model).
- 1 `global` connect (Magic joins the well types globally); the p-well family is
  connected through its tap diffusion instead.

None bears on `inv_1`: both verdicts above are the native Netgen's. The Magic reader gives
no labels, so the writer takes every original layer of a connected layer as a text layer
attached to it (one `assumed` row), as Magic does.

## 13. LVS through KLayout

Measured by `python/test_lvs_klayout.py` (3 tests, run in the check shell after `zig build py`).
Each cell is verified against the library's own netlist: `native` is the PDK's verdict, `translated`
the verdict of the deck LayoutRack wrote. A cell with `-cut` has one cut (contact) removed from the
layout; both sides must reject it.

**sky130A.** Native: Magic extracts the cell, Netgen compares it with `sky130_fd_sc_hd.spice` using the
Netgen setup. Translated: the Magic tech's LVS rules and the Netgen compare settings, written as one
KLayout LVS deck. Names omit the prefix `sky130_fd_sc_hd__`; the 10 cells are the 40th, 80th, ... of the
438 top cells, plus the inverter.

| Cell | Native (Magic + Netgen) | Translated (KLayout) |
|---|---|---|
| `inv_1` | clean | clean |
| `inv_1-cut` | mismatch | mismatch |
| `ef_sc_hd__decap_12` | clean | clean |
| `a22o_4` | clean | clean |
| `and2b_4` | clean | clean |
| `clkinv_1` | clean | clean |
| `dlrtn_2` | clean | clean |
| `fill_2` | no circuits compared | no circuits compared |
| `lpflow_lsbuf_lh_hl_isowell_tap_2` | clean | clean |
| `nand4bb_4` | clean | clean |
| `o21ai_4` | clean | clean |
| `o32a_4` | clean | clean |

**IHP sg13g2 and gf180mcuD.** Native: KLayout runs the PDK's own deck (`sg13g2.lvs`, `gf180mcu.lvs`).
Round trip: LayoutRack reads that deck and writes a KLayout deck, which KLayout runs on the same cell.
IHP cells are `sg13g2_*`, gf180 cells `gf180mcu_fd_sc_mcu7t5v0__*`.

| Cell | IHP native | IHP round trip | gf180 native | gf180 round trip |
|---|---|---|---|---|
| `inv_1` | clean | clean | clean | clean |
| `buf_1` | clean | clean | clean | clean |
| `and2_1` | clean | clean | clean | clean |
| `nand2_1` | clean | clean | clean | clean |
| `nor2_1` | clean | clean | clean | clean |
| cut mutant (IHP `nand2_1`, gf180 `inv_1`) | mismatch | mismatch | mismatch | mismatch |

**Decks read** (`layoutrack read --from klayout`; the Zig tests in `src/root.zig` pin these counts and
that no row is `unknown_construct`). Error rows before and after the reader learned the DSL calls the
stub prelude records generically (`forget`, `count`, `with_bbox_*`, `with_angle(.., absolute)`,
`select { }`, `projecting`, string corner modes, ...):

| Deck | Read | Error rows before | after |
|---|---|---|---|
| IHP `ihp-sg13g2.drc` | 543 checks, 25 connects | 944 | 38 |
| IHP `sg13g2.lvs` | 121 connects, 19 devices, 6 compare | 14 | 14 |
| gf180mcuD `main.drc` (tables joined as `run_drc.py`) | 574 checks, 18 connects | 1060 | 148 |
| gf180mcuD `gf180mcu.lvs` | 102 connects, 92 devices, 15 compare | 0 | 0 |
| sky130A `sky130A_mr.drc` | 224 checks (beol, feol, offgrid, seal, floating_met) | 0 | 0 |

Re-measured with `tools/measure/deck_rows.py` after this change: IHP `ihp-sg13g2.drc` 547 checks, 30 error rows
(was 38); gf180mcuD `main.drc` 607 checks, 73 error rows (was 148). What is left, by call: gf180 `with_length(.., both)` 9,
`centers` 6, `sized` 3, `nets` 3, `not_in` 2, `props_eq` and `props_ne` 4, `with_area` 1, `corners` 1, `in` 1,
`overlap` inside a `drc()` expression 1, and 42 rules that need one of those; IHP `props_ne` 5, `nets` 4,
`without_touching_edges` 3, `props_eq` 2, `with_angle` 1, and 15 rules that need one of those.

`overlap(other, d)` (a two-layer check, as `overlap` of the canonical rules already was for Magic) and
`extended_in(d)`, `extended_out(d)` (the new canonical `extended`, with `inward`, `outward`, `at_start`, `at_end`;
written for KLayout as `extended` and for SVRF as `EXPAND EDGE ... INSIDE BY ... OUTSIDE BY ... EXTEND BY`) are
read now; each has a unit test in `klayout_read.zig`. What the next list calls `extended_in` and `overlap`
is that count before this change. The calls that stay unsupported, and why:
`nets` needs a connectivity extraction, not a geometry rule; `in` and `not_in` select by polygon identity between
layers, which no other dialect says; `corners` and `centers`/`start_segments`/`end_segments` build shapes from
parts of edges and need a canonical edge-part op that nothing writes yet; `with_length(.., both)` filters edge
pairs by both edges; `sized(.., diamond_limit)` is a L1 grow with no canonical corner word.

Every remaining error row is `unsupported` (none `unknown_construct`). Its cause is a construct with no
canonical form, or a rule that needs one:
`interacting`/`covering` with a count range (IHP DRC 5, IHP LVS 14, gf180 28); `with_length(.., both)` on
edge pairs (gf180 9); `extended_in` (10), `centers` (6), `overlap` (5), `not_in` (2), `in` and `corners` (1 each)
in gf180; `nets` (IHP 4, gf180 3); check options `props_eq`, `props_ne`, `without_touching_edges` (IHP 10,
gf180 4); `sized` with `diamond_limit` (gf180 3); `with_area(10_000, nil)` (an integer is dbu², gf180 1).
The rest (IHP 19, gf180 77) are rows that name the call above that their layer needs.

## 17. ERC through KLayout

Each ERC check of PLAN 4.4 is a fixed Ruby template (`src/dialects/klayout_erc.rb`, called from
`klayout_erc.zig`) appended to the LVS script that `klayout_lvs.zig` writes. A template walks
`netlist.each_circuit`/`each_net`/`each_device`, takes shapes from `l2n_data.shapes_of_net`, and writes one
report-database category per rule id. Every marker carries its anchor (PLAN 7.3) as a text value:
`labels=A|B` for a labelled net, `point=x,y` (nm, on one of its shapes) for any other net, `region=l,b,r,t`
for a device. `runs.job("klayout", "erc", ...)` runs the deck with no reference netlist
(`-rd erc_report=`), `results()` fills `Marker.anchor`, and `compare()` matches ERC markers by rule and
anchor (label sets equal, a point inside the other marker, regions intersecting).

Measured while building it:

- **Device extraction edits the layers.** `extract_devices` adds the device's terminal shapes to the layers
  it names (a pMOS gate polygon lands in the n-well layer). A geometry check (`floating_well`, `well_tie`,
  `soft_connect`) that read the n-well layer flagged every cell. The writer copies each check input
  with `.dup` before the first `extract_devices`; geometry reads the copy, `shapes_of_net` the layer.
- **Soft connections.** With `soft_connect(ntap, nwell)` two taps on different nets in one n-well stay two nets
  and extraction reports nothing; the `soft_connect` template finds the island (n-well shape) that more than
  one net reaches through the tap layer. With a hard `connect(ntap, nwell)` the two nets are one and
  `label_short` flags it instead.
- **Net classes.** A net with labels of two classes (`VPWR`, `VGND` on one rail) satisfies a tie to either
  kind, so a supply short is flagged by `supply_short` and not again by `well_tie` or `bulk`. A body net
  with no label and no terminal but B belongs to `floating_well`, not `bulk`. A well tied only to nets with
  no class is a marker in `<rule>.unknown`, never a silent signal.

Fixtures (`tools/measure/erc_fixtures.py`, sky130 layers, one inverter with taps and rails, twins differ
in one thing; `python/test_erc.py::Fixtures` runs all 22 through `klayout -b`):

| fault | flagged by | twin |
|---|---|---|
| input poly with no contact or label | `floating_gate` (1) | clean |
| n-tap deleted | `floating_well` (1) | clean |
| n-tap wired to VGND (pMOS body on ground) | `bulk` (the pMOS), `well_tie` (the well): one fault, two views | clean |
| input labelled `VDD33` (3.3 V class), 1.8 V devices | `overvoltage` (2: the nMOS and the pMOS gate) | `VDD18`: clean |
| second label `B` on the input net | `label_short` (1) | clean |
| label `A` also on a separate li1 island | `label_open` (2, one per net) | `Z`: clean |
| unlabelled li1 island | `floating` (1) | clean |
| label over no shape | `label_off_shape` (1) | clean |
| `VGND` label on the VPWR rail | `supply_short`, plus its consequences `label_short` and `label_open` | `VPWR` twice: clean |
| lone nMOS whose S and D reach no supply | `path_to` (2 nets) | source on VGND: clean |
| two n-taps on different nets in one n-well (soft deck) | `soft_connect` (1) | one n-well each: clean |

Standard cells: `sky130_fd_sc_hd`, every tenth cell of the GDS's sorted cell list, 40 cells
(`test_erc.StandardCells`). Each is extracted on its own, with the fixture deck (poly, diffusion,
tap, n-well, li1 and met1 connectivity; devices `nfet_01v8` and `pfet_01v8`). **All 40 have exactly one finding, `floating_well`**, and
no other check flags anything. The cause is the library's layout style: a cell has an n-well and no
n-tap (the taps are in separate `tapvpwrvgnd_1` cells placed along each row), and the test checks that
on the layout itself: a cell is flagged exactly when it has n-well and no n-tap shape inside it.
`tapvpwrvgnd_1` alone is clean. Because the wells are untied, `well_tie` and `bulk` have nothing to test in
these cells (their findings need a tied well): they are exercised by the fixtures only.

Net facts (manifest keys `nets` and `device_ratings`, read with `Pdk.nets(library)` and
`Pdk.device_ratings()`; each row's `source` names the PDK file):

| PDK | net classes | device ratings |
|---|---|---|
| sky130A | `sky130_fd_sc_hd` (`tt_025C_1v80.lib` `voltage_map` and `pg_type`): VPWR, VPB, KAPWR, LOWLVPWR, VPWRIN power 1.8; VGND, VNB, VSS ground 0. `sky130_fd_sc_hvl` (`tt_025C_3v30.lib`): VPWR, VPB, LOWHVPWR power 3.3 | 19 `sky130_fd_pr__nfet`/`pfet` models, from the voltage tag in the model name: `01v8` 1.8/1.8, `03v3_nvt` 3.3/3.3, `05v0_nvt` 5/5, `g5v0d10v5` gate 5 drain 10.5, `g5v0d16v0` 5/16, `20v0` drain 20 (gate not stated) |
| gf180mcuD | `gf180mcu_fd_sc_mcu7t5v0` (`tt_025C_5v00.lib`): VDD, VNW power 5; VSS, VPW ground 0 | `nfet`/`pfet` `03v3`, `05v0`, `06v0` (gate = drain = tag), `10v0_asym` drain 10 |
| ihp-sg13g2 | `sg13g2_stdcell.lef`: VDD power, VSS ground, voltage not stated (null) | `sg13_lv_*` drain 1.5 (`moslv_parm.lib`, "Maximum drain-source voltage"), `sg13_hv_*` 3.3 (`moshv_parm.lib`); gate not stated |

`tap_distance(diff, tap, value)` (phase 7b) is the one geometric check: the part of the diffusion that is not
inside the taps grown by `value` with square corners (`sized(d, 2)`), a marker per polygon with a point anchor.
Its fixture (`tap_distance`: an n+ island 7.3 µm from the p-tap, limit 5 µm) is flagged by it alone and its
twin (1.8 µm) by nothing; the other fixtures and the 40 standard cells (which keep their taps in separate
cells, so the check is left out of that run) are unchanged. Written for SVRF as `diff NOT (SIZE tap BY d)`;
run on Calibre over the same two fixtures it marks the island (9000, 0 to 9500, 420 nm: the diffusion
itself) once and the twin not at all, as KLayout does.

`esd_path(pad, device, net_kind)` (phase 7b): every net with shapes of the pad layer has a clamp, a device named
`device` with one channel end (S or D) on the net and the other on a net of `net_kind`. A KLayout ERC template; its
fixture puts a met1 pad on the drain of the lone nMOS: flagged (with `path_to`) when the nMOS's source floats, clean
when it is tied to VGND. Not written for SVRF (below).

`domain_crossing(device)`: a signal net that drives gates is flagged when the supply of the devices driving it (the
highest power net on the other channel end of those devices) is above the gate rating of a device it drives
(`device_ratings`), and none of its drivers is a `device` (a level shifter; a PDK's own level-shifter cells are
not in the manifests, so the name is a parameter). This is narrower than "another supply domain": a driver
below the rating of the gates it drives is not a crossing. Its fixture runs the inverter from VDD33 and puts a
1.8 V nMOS gate on its output: flagged (with `overvoltage`, the inverter's own pMOS being over its drain-source
rating); the twin runs it from VDD18 and is clean. Antenna is section 19. Calibre PERC and SVRF ERC statements are not read or written: SVRF
has no ERC statement this repository has measured, and PERC rule files are arbitrary Tcl (PLAN section 12,
decision 5); the only ERC run on Calibre is the `tap_distance` form as a DRC rule.

Reproduce: `nix develop .#check -c python3 -m unittest test_erc -v` from `python/` (11 tests, about 70 s);
the fixtures alone: `klayout -b -r tools/measure/erc_fixtures.py -rd out=DIR`.

## 18. Magic CIF operations: grow-min, bridge, mask-hints, boundary

`sky130A.tech` builds some of its DRC layers with four `cifoutput` operations that had no canonical
form: nine rules of the `full` variant (nwell.8 ×2, diff/tap.21, the three rpm rules, hvi.5 ×2,
tunm.8) were left out of the KLayout translation. Magic's own source (`cif/CIFgen.c`) says what
each does; the measurements below are Magic 8.3.629 as `runs.job` runs it (the PDK's rc, so the
layout grid is lambda/2 = 5 nm) against the canonical forms.

Reproduce: `nix develop .#check -c tools/measure/cif_ops.sh OUT`. `tools/measure/cif_probe.py` adds
a cifoutput style `probe` to a copy of the tech file, lets Magic write the GDS for a fixture of
rectangles on met1 and prints the polygons per case; `tools/measure/cif_helpers_check.py` runs the
KLayout helpers (`src/dialects/klayout_cif.rb`) on the same GDS and prints the same table.

| operation | canonical form | KLayout | SVRF |
|---|---|---|---|
| `grow-min d` | `grow_min(value, unit, grid)` | `lr_grow_min`, Magic's integer arithmetic on the rectangles | unsupported: a tile grows about its own centre by an amount that depends on its own size, and no SVRF operation sizes by a per-shape amount |
| `bridge s w` | `bridge(spacing, value, unit, grid)` | `lr_bridge`, the fill box between corner pairs | unsupported: the box is a function of the two shapes' corners (a `sqrt` of their gap and overlap), which no SVRF operation takes |
| `mask-hints N` | `empty`, with an `assumed` row | `polygon_layer` | `(EXTENT) NOT (EXTENT)` |
| `boundary` | `boundary(abutment layer)` | `layer.extents`, with a `permissive` row | the layer itself, with a `permissive` row (a layer operation does not see cells; one rectangle per cell is its own bounding box) |

**`grow-min`.** Magic walks its tiles (maximal horizontal strips, joined vertically when two have the
same x range). A tile narrower than `d` grows in x about its centre, a tile shorter than `d` in y;
the box is then moved out to the style's `gridlimit` (`SetMinBoxGrid`, `SetBoxGrid`). The
arithmetic is C integer arithmetic in the layout unit (5 nm): `(d - w) / 2` truncates, the box is
recentred when that falls short, and every side moves outward to a multiple of `gridlimit` units.
`gridlimit 5` in the `gdsii` style is 25 nm; the `drc` style has none, so its results are not
snapped. The grid scales with the layout unit and the limit, not with the shape: with `gridlimit` 1,
2, 5 and 10 the snapped sides were multiples of 5, 10, 25 and 50 nm. A tile that is both narrower
and shorter than `d` grows toward the side where the tile above or below is solid (`cifGrowMinFunc`'s
bordering-tile branch); the canonical form does not say that.

| fixture | pairs | same polygons |
|---|---|---|
| rectangles 1000 long and 300..410 nm wide, and 1000 wide and 300..410 nm tall, at offsets 0 and 5 nm, limit 400 | 92 | 92 |
| rectangles 700..845 nm wide at offsets 0..20 nm, limits 840, 1270, 410, grid 25 nm | 225 | 225 |
| the same, no grid (as the `drc` style) | 225 | 225 |
| fifteen shapes (thin, wide, odd width, bar, square, twin bars, bars beside a wider shape, L, T, step, ring), limits 400 and 1000 | 30 | 25 |

The five that differ are the L, T, ring and step at limit 1000 and the ring at limit 400: each has a
tile that is both narrower and shorter than the limit. The writer says so in an `approximated` row, and the
deck counts shapes that are not rectangles at run time.

**`bridge s w`.** Magic fills a box between two tiles that are at an outside corner of each other
(`cifBridgeFunc1`): a tile whose NE (or SE) corner has another tile's SW (NW) corner within `s`
across the gap and overlapping its side by less than `w`. The box is `GetExpandedAreaGrid`: the
corners' span grown so that the diagonal of the join is at least `w`, with `sqrt` and `ceil` in the
layout unit, then moved out to the grid. The first argument only gates (the results for
`bridge 380 600` and `bridge 700 600` are the same), the second sets the size. The layer is kept.

| fixture | pairs | same polygons |
|---|---|---|
| two 500 × 2000 boxes, gap 100..370 nm, overlap 0..370 nm, five (s, w) pairs, grid 25 nm | 180 | 180 |
| the same, no grid | 180 | 180 |
| eighteen cases of gaps, overlaps, corners and L shapes of boxes, three (s, w) pairs | 54 | 54 |
| fourteen cases of boxes overlapping at a corner, an L, a T, a chain, at (380, 380), (380, 200), (270, 270) | 42 | 42 |
| the same at (700, 600) | 14 | 3 |

The bridge now works on Magic's whole tile plane: the solid tiles of the layer and the space tiles around them
(strips, cut at every vertex, joined when two have the same x range), the corner tests of `cifBridgeFunc1` (over
solid tiles) and `cifBridgeFunc2` (over space tiles, for two shapes that overlap at a corner by less than the
width) with the neighbours looked up on that plane. With it the sweeps agree on all 180 + 180 pairs and the
18 corner, gap and L cases on all 54 pairs (the L case was the three that differed before). For tiles that
overlap at a corner (`bridge_overlap`: 11 overlaps from 0 to 590 nm, an L with a box, a T, a chain of three; 14
cases), the results agree on all 42 pairs of the widths (380, 380), (380, 200) and (270, 270), and differ on 11
of the 14 cases at `bridge 700 600`, the width sky130A's `mvnwell` uses (the facing cases at that width agree, in
the sweeps). The cause for the overlap cases at 600 nm is not understood; the writer
says so in its `approximated` row.

**`mask-hints N`.** Magic adds the rectangles stored in the cell property `MASKHINTS_N`. They are
stored only when `gds read` is told to make hints (`gds maskhints`), for a layer that has a
`mask-hints` operation in the output style; or when a cifinput layer has a `mask-hints` line, which
`sky130A.tech` has none of. A GDS with a rectangle or an L-shaped polygon on HVI (75/20) gave an
empty `mask-hints HVI` layer in the `drc` style, both alone and or'ed into met1 (`hints` set of
`cif_probe.py`). So the canonical form is `empty`; hvi.5 is then a spacing rule on the n-wells alone,
as Magic runs it.

**`boundary`.** The cell's `FIXED_BBOX` property, set when the GDS is read: the cifinput line
`boundary` on `BOUND,STDCELL,PADCELL` stores the last tile of those layers in the cell. The `drc`
style's `boundary` paints that box. The canonical `boundary` takes the cifinput layer; KLayout has
no per-cell view of a flat run, so `layer.extents` stands for it. A shape in a cell with no box
under a cell that has one is flagged by Magic and not by that form, so the writer says `permissive`.

## 19. Antenna ratios and density

**Antenna.** `antenna(gate, metal)` is a canonical check: on every net, the area of `metal` over the area
of `gate` must not exceed `value` (a whole number); a net with area `a` of `diode` (µm²) may reach
`value + diode_credit * a`. The nets are the rule set's `connect` statements. Written for KLayout as
`antenna_check(gate, metal, value[, [diode, credit]])` after `connect()` calls (a via is two), for SVRF as
`NET AREA RATIO metal gate [diode] > value [AREA(metal) / AREA(gate) - credit * AREA(diode)]` after the
`CONNECT` lines. Read from KLayout (`antenna_check`, stage `antenna`). The SVRF form needs the gate, metal
and diode to be drawn layers (`AREA()` names layers). Not read: Magic's `antenna` lines, SVRF
`NET AREA RATIO` (free-form formulas; FreePDK45's are cumulative and use `* !AREA(diode)`), LEF `ANTENNA*`.

Fixtures (`tools/measure/antenna_fixtures.py`, neutral layers; a gate is 0.25 µm², the metal a 1 µm strip, the
limit 100, so 25 µm² of metal is the limit), KLayout 0.30.8 and Calibre 2026.1 on the deck written from one
rule set (`test_antenna.py`); the same cases are flagged by both:

| case | metal µm² / gate µm² | ratio | flagged |
|---|---|---|---|
| below, at, above | 24.75, 25, 25.25 / 0.25 | 99, 100, 101 | above only: the test is `>` |
| far_below, far_above | 10, 60 / 0.25 | 40, 240 | far_above |
| two_gates_80, two_gates_120 | 40, 61.2 over two gates, 0.5 | 80, 122 | the second: the gate areas of a net add (80 would be 160 per gate) |
| no_gate | 60 / none | | not flagged |
| two_levels_20_20 | metal1 20 µm² and metal2 20 µm² over one gate | 80 | not flagged: the checked metal is the one named |
| diode_on_metal, diode_apart | 60 over 0.25, diode of 1 µm² on / off the net | 240 | credit 130 flags the first, credit 150 does not (240 - 150 = 90); a diode off the net never relieves |

KLayout's marker values give the arithmetic: `ratio` is the net's metal over gate area and `max_ratio_eff`
is `ratio + credit * diode area` (110 for credit 10 and a diode of 1 µm²); the marker is the metal of the net.
Calibre's formula `AREA(m)/AREA(g) - credit * AREA(d)` against the same limit flags the same cases for
credits 10, 130, 150 and 1000. Cumulative antenna rules (a metal's ratio including the lower metals) are
written by naming the union as the metal layer in KLayout; the SVRF form needs a named layer.

**Density.** `density(layer)` is a canonical check: `value` (basis points, 2000 is 20%), `cmp` (`lt`, `le`,
`gt`, `ge`), `window` and `step` (`step` divides `window`, which Calibre requires: `DEN2`). The windows are the
squares of side `window` at `step`, anchored at the lower left of the layout's extent and wholly inside it; the
markers are the windows that compare. Written for KLayout (`lr_density` in `klayout_cif.rb`, `with_density`)
and SVRF (`DENSITY layer cmp value WINDOW w STEP s`), read from SVRF; not read from KLayout (no deck here
calls `with_density`; gf180mcuD's `density.drc` compares whole-die area ratios in Ruby).

What was measured (`tools/measure/density_fixtures.py`: a layout from (-30, -20) um, 16 windows of 50 um,
window (0, 0) of exactly 20.0%, (0, 1) of 19.9%, (0, 2) of 20.1%; and a 200 um layout with windows of 50
and 60 um at steps 20 to 50):
- Calibre's windows are anchored at the lower left of the bounding box of the layers its DENSITY statements use
  (a layer that only the layout has does not count; a second statement on a larger layer moves the windows of
  the first, which the writer does not model), only whole windows are checked, and the flagged region is the union of the flagged windows: the xor against windows
  computed by hand is empty for 50/50 and 60/20. A STEP that does not divide the WINDOW is an error.
- Calibre's `<` leaves the 20.0% window out, `<=` flags it; `>` leaves it out.
- KLayout's `with_density(lo..hi, tile_size, tile_step, tile_origin, tile_count)` closes the range at both
  ends (a 20.0% window is in `0.0..0.2` and in `0.2..1.0`, and `...` makes no difference), so a strict bound
  is written as the bound moved by 1e-6 (1e-12 is within KLayout's own tolerance and still flags a window of exactly
  the bound). Its tile is a step cell with the window centred on it, so the
  origin is the lower left of the layer's bounding box moved by (window - step) / 2, and the count is
  floor((box - window) / step) + 1 in each direction; with that, the flagged region equals Calibre's for
  50/50, 60/20 and 60/50 (the last has a STEP Calibre refuses).
- The two tools' flagged regions agree on a finer grid too (50/25) in `test_density.py`.

Not covered: a layout with `INSIDE OF LAYER`, hierarchy (the fixtures are one cell), and the BACKUP option.

**Magic's antenna lines.** Not read. `sidewall` is a perimeter times the layer thickness over the gate area, not an
area ratio: on the sky130A tech, a met1 plate on a 0.063 um2 gate (`antenna m1,m2,m3 sidewall 400 ...`) is
flagged by `antennacheck` from a side of 18 um and not at 17: the perimeter (about 70 um) times a thickness
of about 0.36 um over 0.063 um2 is 400, while the area at that point (about 300 um2) over the gate is 4,800. The canonical `antenna` has area only; the `surface`
lines (contacts and vias) are not measured against Magic's `antennacheck` and `model partial`.
