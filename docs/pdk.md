# PDK layers and design-rule queries

Use a process role to ask for a layout constraint across PDKs. For example, a generator can look up the GDS pair for the first routing metal, get its minimum width, and report the exact deck statement behind that width.

```python
import layoutrack as lr

sky = lr.pdk("sky130A")
metal = sky.layer(sky.roles["metal1"])
answer = sky.query().width("metal1")
print(metal.gds, answer.nm)            # (68, 20) 140
print(answer.rule_id, answer.file, answer.line)
print(sky.deck("drc", "klayout"))

gf = lr.pdk("gf180mcuD")
print(gf.query().space("metal1").nm)   # 230

ihp = lr.pdk("ihp-sg13g2")
print(ihp.rules_source)                # selected dialect, input path, optional rc
print(ihp.query().width("metal1").nm)  # 160 from the IHP DRC deck
```

## Finding the installation and its layers

`lr.pdk(name, root=None)` accepts the registered name or a manifest alias. An explicit root takes precedence over `PDK_ROOT`, followed by `~/.volare`. SKY130 and GF180 live under the named subdirectory of that root. The IHP manifest also locates the checkout under `~/pdk/IHP-Open-PDK/ihp-sg13g2` and then `~/pdks/IHP-Open-PDK/ihp-sg13g2`. Failed discovery raises `FileNotFoundError` with the paths it tried.

ASAP7 is an OpenROAD-flow-scripts platform directory, not a name under a PDK root. `lr.pdk("asap7", root=None)` takes `root` as that directory (`.../flow/platforms/asap7`, holding `drc/asap7.lydrc`, `lef/`, `KLayout/asap7.lyp`), else the first of `$ASAP7_ROOT`, `$FLOW_HOME/platforms/asap7` and `$ORFS_ROOT/flow/platforms/asap7` whose variables are set; `$PDK_ROOT` does not apply. `Pdk.optional(name)` returns the first existing file among the manifest's `optional` globs, or `None`: `"drm"` (the reference manual `asap7_drm_201207a.pdf`, from `$ASAP7_PDK/docs`, `~/pdks/asap7_pdk_r1p7/docs` or lambdapdk's cache) and `"layermap"` (the Cadence layer map). Neither is needed by anything the package does.

| Member of `Pdk` | Result |
|---|---|
| `name`, `root`, `grid_nm` | Canonical name, selected PDK directory, manufacturing grid in nm |
| `deck(stage, tool)` | Installed path as a string. An unknown pair raises `KeyError` listing the available pairs |
| `magic_cell_paths` | The kit's Magic cell-library directories (the rc's `addpath` lines, `magic_cell_paths` in the manifest), existing ones only. `runs.job("magic", ..., extra={"cell_paths": pdk.magic_cell_paths})` adds them before `gds read` so PDK cells with a Magic view (sky130 `rf_pnp`, `cap_vpp`, the seal ring) load; a cell the GDS also defines is read from the `.mag` |
| `magic_density` | Step, window and layer limits for `runs.job("magic", "density", ..., extra={"density": pdk.magic_density})` (sky130: 700 um windows of 70 um tiles, limits of `check_density.py`), or `None` |
| `rules_source` | Tuple of dialect, path, rc path or `None`, describing the selected reader input |
| `rules()` | Cached `lr.Rules` for that input |
| `layer_names()` | Drawing names mapped to GDS (layer, datatype) pairs for the reader |
| `layers` | Layer names mapped to `PdkLayer(name, gds, purpose, aliases, expr, source)` |
| `layer(name_or_alias)` | A layer, including its GDS pair or `None` for a virtual layer and its defining `file:line` |
| `roles` | Supported role names mapped to layer names for this installation |
| `role_origins` | Origin of each supported mapping, one of `"lef"`, `"rules"` or `"manifest"` |
| `query()` | Role-based access to the canonical checks |

The Magic CIF output style supplies layer/datatype pairs on its `calma` lines. The KLayout layer-properties file names purposes, including drawing, pin and label. Technology LEF routing and cut order supplies the metal and via roles. For example, SKY130 starts at local interconnect and its contact to metal1. They take the `li` and `via0` roles, while `via1` connects metal1 to metal2. The routing stack of GF180 starts at metal1. Derived layers can describe device recognition and polarity even where a single GDS pair cannot.

`lr.ROLES` is a closed tuple. A PDK implements the subset in its `roles` mapping. An unknown role raises `KeyError` listing the vocabulary. A query for a recognized role that this PDK omits returns `None`.

The derived cut roles `diff_contact`, `tap_contact` and `poly_contact` are the contact layer on diffusion, on a tap and on poly. A manifest `roles` value may be a list of layers (SKY130's Magic types: `ndiffc`+`pdiffc`, `nsubdiffcont`+`psubdiffcont`, `polycont`); `roles` then names the first and `role_members` lists all. A role matches an operand on any of its layers. `contact` stays the generic cut: `space("contact", "ndiff")` is `licon.14`, while `space("tap_contact", "ndiff")` is `licon.5b` (60 nm, sky130A.tech:4322). SKY130 and gf180 define them (gf180: `ndiffc`+`pdiffc`, `nsubdiffcont`+`psubdiffcont`, `polycontact`); IHP's deck has no such layers, so those roles are absent. `Pdk.report` lists a row for each cut role (`contact`, `viaN`) whose layer has no GDS pair in the layer table; it is empty for all three kits.

```text
diff tap ndiff pdiff ntap ptap gate nwell pwell dnwell poly contact li via0
metal1 metal2 metal3 metal4 metal5 metal6 metal7 metal8 metal9
via1 via2 via3 via4 via5 via6 via7 via8
nimplant pimplant npc hvi poly_res urpm rpm mim_bottom mim_top mim_cut varactor boundary
```

## Query API

```python
q.width(role, *, device=None)
q.space(role, role2=None, *, width=None, device=None)
q.enclose(outer, inner, *, sides="all", device=None)
q.extend(role, over, *, device=None)
q.area(role)
q.notch(role)
q.cut_array(cut_role)
q.device(name)
q.connects(role=None)
```

The first six return an `Answer` or `None`. The public record types are exported from `layoutrack`.

```python
Answer(nm, rule_id, file, line, condition, options, candidates, approximated, source_kind="primary")
CutArray(size, space, border, source, candidates=())
DeviceLimits(min_w, min_l, source)
```

`Answer.nm` measures a distance in nm or an area in nm². An exact integer stays an integer. A fractional result is an exact decimal string in the same units. The answer identifies the governing check, including its one-based source line, options and switch condition. Its `candidates` tuple contains individual answers in deck order. Among applicable minimum rules the largest value governs, with the first check winning ties. The search considers guarded checks across switch values, including SKY130's full DRC variant. A query with no applicable canonical check in the primary source returns `None` unless a secondary source answers.

`source_kind` says where an answer came from. `"primary"` is `pdk.rules()` and always wins. Without an applicable primary check, `query()` searches the kit's other DRC sources in a fixed order: the `("drc","klayout")` deck (a `.drc` file other than the primary, read with the manifest's `secondary_rd` switches) as `"klayout"`, then the tech LEF as `"lef"`. Both are read lazily and cached. A layer that does not map to a role through `pdk.layer()` and its aliases never matches. Last, the manifest's `documented` rows (`kind`, `roles` in call order, optional `device` and `sides`, `nm`, `rule_id`, `source`) supply values that no kit file states but the kit's published rule table does, as `"documented"`; `file` is then the documentation URL and `line` is 0. SKY130 documents `varac.5` (150 nm), `nwell.5` (400 nm) and `licon.15` (100 nm, `enclose("npc", "poly_contact")`). `extend("nwell", "dnwell")` reads a deck rule that encloses the holes of the first layer by the second (`nwell.6`, 1030 nm, KLayout).

A role can match a named operand, a drawn input reached through its canonical layer expression, or the principal type of a Magic type list. For example, `*m1,rm1` identifies metal1 by its first type. `space(a, b)` also reads Magic `edge_rule` checks (`edge4way`) whose from-types and to-types are the two roles in either order; the far-side `ok_types` of such a rule name the gates it applies to, so `space("ptap", "gate")` is `poly.6` (300 nm, sky130A.tech:4615). The answer has `approximated=True` unless the edge rule is exactly a spacing: it has no `ok_types` exemption, no `corner_types` exception and no `overhang`. A device argument selects the recognition layers of the matching canonical devices from their seeds and terminals. This permits a generator to request a transistor dimension or a spacing to a recognized gate. With a device, `ndiff` and `pdiff` also match the device's own diffusion type of the same implant polarity, so `enclose("ndiff", "contact", device="diode")` selects the diode-contact statements (`licon.5a` at :4317, `licon.5c` with `sides="one"` at :4332); without `device`, the first applicable statement in file order governs (:4312, :4327).

Single-layer spacing and spacing between a pair are distinct queries. A pair can match in either order. `width` is the wire width in nm for a spacing query. A wide-spacing threshold must be at most that width. Enclosure takes the enclosing layer first. Use `sides="all"` for all-side enclosure and `sides="one"` or `"end"` for a directional enclosure. For instance, SKY130 Magic marks `met1.5` and `licon.8a` with `directional=True`. LEF uses the same canonical flag on the larger of two opposite-side enclosure distances.

`cut_array` returns three `Answer` records for cut size, spacing and border. Source `"implied"` identifies the cut arrays a Magic tech states as `squares` or `squares-grid` lines in its GDS export style (the first `cifoutput` style) or its drc `cifstyle`; each is checked on the layer its `calma` pair names, so sky130 answers all six cut roles from the `gdsii` style. Where the reader produces no implied group, source `"fallback"` identifies width, same-layer spacing and the all-side enclosure by the layer below. Several lines for one cut (gf180: large arrays, vias over MIM caps) are separate definitions: the answer takes all three components from one, the first whose input is the cut layer itself rather than a MIM or marker layer, and `candidates` holds the other definitions as `CutArray`s. A missing required component leaves the result `None`. Magic DRC enclosure is measured around Magic's contact shape. The fallback leaves `contact` unresolved where its lower conductor could be diffusion, a tap or poly. Add the CIF border when translating that distance to an enclosure of the physical GDS cut. `device(name)` returns the minimum width and length as separate answers with their own deck locations, or `None` if a complete pair is unavailable.

The KLayout reader represents a rectangular enclosure exception with the `rect_filter` option. The `one_side`, `two_sides`, `two_connected_sides` and `two_opposite_sides` tokens identify directional rows in these queries. Both directional selectors retain the original options so callers can check the exact geometry covered.

### Connectivity by role

`q.connects(role=None)` returns a tuple of `RoleConnect(lower, upper, cut, rule_id, file, line, source_kind)`, one per joint the canonical `Rules.connects` states: `lower` and `upper` are the conductors (lower first, by stack order: poly/diffusion, `li`, `metal1`...), `cut` the contact or via between them. Each layer maps to a role with the same identity machinery as the rules (`_matches`); the preferred role wins when several match (`met3` is `metal3`, not `mim_bottom`; `ndiffc` is `contact`). **A layer with no role keeps the deck's layer name** (`obsli1`, `padl`, `ldndiff`), so a caller tests `row.lower in ROLES`. `rule_id` is always `None`: connectivity statements carry no rule id. `file` and `line` locate the statement (`source_kind` as for `Answer`); `connects(role)` keeps the rows whose lower, upper or cut equals `role` exactly.

`runs.job(tool, "antenna" | "density", deck, ...)` plans the antenna and density checks and `runs.results` returns the same `Marker`s as DRC. KLayout runs the kit's own deck (`pdk.deck("antenna", "klayout")`, gf180mcuD; sky130 ships none; markers carry the deck's rule ids, e.g. `ANT.16_i_ANT.2`, `M1.4`; no density value). Magic takes the tech file as `deck`: `antenna` is `antennacheck` after `extract do local; extract all` (rule `antenna.<plane>`, boxes of the net's gate and wires), `density` is `cif list cover` per tile with the kit's `magic_density` (rule `MET1.density.min|max`, the window's value in the message; a layout smaller than a window is one window).

Sources, in order: the primary rules' `connect`s (Magic `connect`/`contact` sections, or KLayout `connect()` calls in a primary KLayout deck), then, only if those yield nothing, the `("lvs","klayout")` deck. Same-layer merges, global and label connects are skipped. A Magic row names its cut directly (`pc poly locali`: `poly -contact- li`). A KLayout `connect(a, b)` chain (IHP) has no explicit cut: a layer that maps to a cut role is a node, and its neighbours split into lower (rank below the highest) and upper conductors, giving `metal1 via1 metal2` at the line of the lower link. Chains: SKY130 `poly/ndiff/pdiff/ntap/ptap -contact- li -via0- metal1 -via1- ... -via4- metal5` (Magic `contact`, `mcon` is `via0`); gf180mcuD `poly/ndiff/pdiff/ntap/ptap -contact- metal1 -via1- ... -via4- metal5` (Magic); IHP sg13g2 `... -contact- metal1 -via1- ... -via6- metal7` (KLayout DRC deck `connect`s).

### Rule ids with several statements

A rule id may label several statements (SKY130 `diff/tap.19` is a spacing, 760 nm at :4098, and an enclosure, 330 nm at :4110). Each statement is its own check with the same `id`; a query never looks up by id. Every check is a candidate, the operand and kind match picks which apply, and among the applicable ones the largest (strictest) value answers, the first in file order winning ties, with all applicable ones in `candidates`. The same holds for two spacing statements under one id. Selecting a statement by its operand (rla's `where="allnwell"`) is picking the check whose operands include that layer.

## Package manifest

Each UTF-8 JSON file in `python/layoutrack/pdks/` describes one installation. Deck and layer-source paths are relative to the selected PDK directory.

| Field | Content |
|---|---|
| `name`, `aliases`, `grid_nm` | Canonical name, list of accepted names, manufacturing grid in nm |
| `probes` | Ordered path templates using `{root}` and `{name}` |
| `env_probes` | Optional. Marks a kit that is a platform directory: path templates whose `{VAR}` environment variables must all be set, tried when `root` is not given. `probes` then expands `{root}` from the argument only |
| `dbu_nm`, `optional` | Optional. Database unit of the layouts a KLayout deck runs on, replacing the reader's 1 nm for `Ndbu` terms; files outside the kit directory, by name, as lists of globs |
| `default_probes` | Optional probes checked before `probes` when neither an argument nor the environment specifies a root |
| `decks` | Nested object mapping stage to tool to path. A runner entry can identify a PDK-provided script |
| `rules_sources` | Reader alternatives in preference order, each a three-item list of dialect, path and Magic rc path or JSON `null` |
| `cifoutput`, `lyp`, `lef` | Magic output definition, KLayout layer properties and technology LEF |
| `roles`, `local_interconnect` | Role-to-layer assignments and optional LEF routing layer preceding metal1 |
| `derived`, `layer_aliases` | Additional named expressions and alternative layer names used across sources |
| `drawn_as` | CIF layer emitted for a recognition type that shares a mask with another type |
| `rule_aliases` | Cross-deck correspondences. Each row keeps the Magic ID, KLayout ID and its evidence |

The installed IHP checkout is at revision `e73adb40`. Its KLayout DRC entry point reads rule definitions from included files and values from the default JSON. Answers identify the included rule file and line. If the reader cannot produce any checks for that entry point, the next alternative is `libs.ref/sg13g2_stdcell/lef/sg13g2_tech.lef`, which describes routing and cuts. The final alternative, `sg13g2_tech_default.json`, contains named values without typed layer operands. A typed query requires a check that states its kind and operands.

## ASAP7 (KLayout DRC and LEF only)

The open ASAP7 kit has no Magic tech file, no Netgen setup and no open LVS deck (its sign-off decks are Calibre and are not in the ORFS platform), so `asap7` offers `("drc", "klayout")` and the technology LEF. `Pdk.rules()` is the platform's KLayout macro `drc/asap7.lydrc` (laurentc2's port of the reference manual's rules, BSD-2), with `lef/asap7_tech_1x_201209.lef` as the fallback source. Layers come from `KLayout/asap7.lyp`, whose names (`19 / 0 M1 drawing`) are read as `M1`, `M1.pin`, and the roles from the LEF order: `metal1`..`metal9`, `via1`..`via8` (V1..V8), `contact` (V0, M1 down to LISD/LIG) and, from the manifest, `diff` (ACTIVE), `poly` (GATE), `nwell`, `nimplant` (NSELECT), `pimplant` (PSELECT). The LEF's tenth routing layer (`Pad`) and `V9` are outside the role vocabulary and have none. FIN, GCUT, SDT, LIG, LISD and the vt layers are reachable by name with `layer()`.

Units: the ORFS GDS files are drawn at 1x (M1 is 18 nm wide, 72 database units) with a database unit of 0.25 nm (`KLayout/asap7.lyt`, the GDS UNITS record), and the "1x" LEF has `DATABASE MICRONS 1000`. The deck states nanometres (`18.nm`) and `1.dbu` terms, so rule values are true nm and `dbu_nm` is 0.25 (the manifest). `grid_nm` is 1, the LEF `MANUFACTURINGGRID`; the DRM gives rules on a 0.5 nm basis (13.5 nm) but states no layout grid. A 4x-scaled asap7 GDS (the older release) would not be checked by this deck.

Rule rows the deck states for one direction (`WELL.W.1` horizontal, `WELL.W.2` vertical, `GATE.W.2`...) are `with_angle` filters on a width or spacing; `rules().table()` gives their number (108, 54, 40) and `query().width("nwell")` returns `None`, since neither direction is the width. Rows built from a derived layer (`FIN.S.1` and `GATE.S.1`, exact pitches; the M1 spacing rules selected by edge length) have no single value and read `None`. The deck's own typos are kept: ids such as `LIG.LISD.S.6LIG.LISD.S.6 : Min. spacing...` (a missing comma joins id and message), a rule named `"  "` (`M1.S.2`) and `V0.S.1`, `V1.S.1`, `V2.S.1` used twice; KLayout names the categories the same way.

The KLayout writer writes 34 of the deck's checks (34 rule ids); the rest are `unsupported` rows (`with_angle` filters, derived layers, `interacting` selectors, selection by edge length). On the four standard-cell libraries (`gds/`, wrapped under one top cell) the original deck flags 68 markers each, all on rules the translation does not write; on the rules it does write both decks flag nothing, and on a layout with a 10 nm M1 and two V0 12 nm apart both flag the same `M1.W.1` and `V0.S.1` boxes (`python/test_asap7.py`). Writing the deck's `enclosing(..., one_side_allowed)` as plain `enclosing` flagged 1,684 `V0.LISD.EN.3` markers that the original does not: the writer now keeps the `rect_filter` option, and no longer adds Magic's "inner shape outside the outer one" line for a source whose `outside` is `ignored` (KLayout's own `enclosing`).

## PEX values: Magic extract and ITF

`layoutrack.pex` reads and rewrites the numbers of a Magic tech file's `extract` section and maps them to and from an ITF stack. It carries values only: it does not derive capacitance from a stack (that needs a field solver) and reads no xRC file.

| Function | Result |
|---|---|
| `read_magic(text)` | One `Row(kind, words, nums, line, variants)` per statement that ends in numbers, with its line and the `variants` selector in force |
| `write_magic(text, rows)` | `text` with each row's numbers written back to its line. A number that did not change keeps its spelling; a row whose line moved raises `ValueError` |
| `to_itf(rows, technology=)` | ITF text of the default variant `()`: a `CONDUCTOR` per `height` row (`THICKNESS` in um, `RPSQ` in ohm/sq from the `resist` row of the same types), a `VIA` per `contact` row (`RPV` in ohm) |
| `read_itf(text)` | The `CONDUCTOR` and `VIA` blocks of an ITF as dicts; other blocks and keys are skipped |
| `from_itf(rows, itf)` | The rows with the thickness, sheet resistance and contact resistance the ITF states |

The capacitance rows (`defaultareacap`, `defaultoverlap`, `defaultsidewall`, `defaultperimeter`, `defaultsideoverlap`) and `planeorder`, `lambda`, `step` have no ITF form and pass through unchanged. Magic states `height` as an elevation and a thickness; an ITF has no elevation (it is the sum of the dielectrics below), so `from_itf` changes only the thickness. On sky130A the 506 numeric rows round-trip to the same file byte for byte, and a file written with `RPSQ=0.5` for metal1 and metal2 makes Magic's extraction (`runs.job("magic", "pex", ...)`) report 500 mohm/sq in its `resistclasses` where it reported 125, with every other class unchanged (`python/test_pex.py`). Reading an xRC rule file is not done.

`runs.job("magic", "pex", tech, layout=, top=, workdir=, extra={"conly": True})` extracts with resistance and coupling capacitance, or with capacitance to ground only; `layoutrack.extract.caps(netlist_text)` counts and sums the capacitors, to ground and between nets (Magic's unlabelled `w_<x>_<y>#` substrate counts as ground). Two 20 um met1 wires 140 nm apart: 3 capacitors, 8.7 fF in total with coupling (one between the wires, 2.26 fF); ground only, 2 capacitors of 1.74 fF.

## Installed-PDK coverage

The matrix uses the calls in `python/test_pdk.py`, including dynamic ViaStack lookups. All result cells are in nm except areas (nm²). A cut triple gives size/space/border and the varactor pair gives minimum W/L. “Absent role” means the process has no mapping for an operand. `None` means the query ran and found no applicable complete answer.

A check mark in the rla column records agreement with the independent SKY130 input table. The operands after a rule ID identify the selector rla passes to its `rule` function. The six CIF rows compare cut geometry with the table’s GDS export squares. The reader currently emits implied rules from a different CIF style, and the DRC checks alone do not supply a complete equivalent fallback.

| rla lookup | Role query | SKY130A | GF180MCU-D | IHP SG13G2 |
|---|---|---:|---:|---:|
| `licon.1` ✓ | `width('contact')` | 170 | 230 | `None` |
| `licon.2` ✓ | `space('contact')` | 170 | 240 | 180 |
| `licon.11` on `nfet,nfetlvt` ✓ | `space('contact', 'gate', device='sky130_fd_pr__nfet_01v8')` | 55 | `None` | `None` |
| `licon.8` ✓ | `enclose('poly', 'contact')` | 50 | 65 | 70 |
| `poly.8` on `allfetsstd` ✓ | `extend('poly', 'diff', device='mos')` | 130 | 220 | `None` |
| `diff/tap.8` ✓ | `enclose('nwell', 'pdiff')` | 180 | `None` | `None` |
| `diff/tap.2` on `allfetsstd` ✓ | `width('diff', device='mos')` | 420 | 220 | `None` |
| `poly.1a` ✓ | `width('poly')` | 150 | 180 | 130 |
| `li.1` ✓ | `width('li')` | 170 | Absent role | Absent role |
| `met1.2` ✓ | `space('metal1')` | 140 | 230 | 180 |
| `li.5` ✓ | `enclose('li', 'contact', sides='one')` | 80 | Absent role | Absent role |
| `licon.7` ✓ | `enclose('tap', 'contact', sides='one')` | 120 | `None` | `None` |
| `diff/tap.10` ✓ | `enclose('nwell', 'ntap')` | 180 | `None` | `None` |
| `nwell.1` ✓ | `width('nwell')` | 840 | 860 | `None` |
| `licon.1b + 2 * li.5` ✓ | `width('rpm', device='sky130_fd_pr__res_xhigh_po')` | 350 | Absent role | Absent role |
| `licon.1c + li.5` ✓ | `extend('rpm', 'poly_res', device='sky130_fd_pr__res_xhigh_po')` | 2160 | Absent role | Absent role |
| `licon.8a` ✓ | `enclose('poly', 'contact', sides='one')` | 80 | `None` | `None` |
| `capm.3` ✓ | `enclose('mim_bottom', 'mim_top')` | 140 | 600 | `None` |
| `capm.4 - via3.4` ✓ | `enclose('mim_top', 'mim_cut')` | 80 | 390 | `None` |
| `capm.1` ✓ | `width('mim_top')` | 1000 | 5000 | `None` |
| `licon.5a` on `ndic` ✓ | `enclose('ndiff', 'contact')` | 40 | 65 | `None` |
| `licon.5c` on `ndic` ✓ | `enclose('ndiff', 'contact', sides='one')` | 60 | `None` | `None` |
| `licon.5a` on `ndic` ✓ | `enclose('diff', 'contact')` | 40 | 65 | 70 |
| `licon.5c` on `ndic` ✓ | `enclose('diff', 'contact', sides='one')` | 60 | `None` | `None` |
| `li.6` on `allli,*obsli,coreli` ✓, `li.6` ✓ | `area('li')` | 56100 | Absent role | Absent role |
| `licon.10` on `nsc` ✓ | `space('contact', 'varactor', device='varactor')` | 250 | `None` | `None` |
| `licon.14` ✓ | `space('contact', 'diff')` | 190 | 165 | `None` |
| `diff/tap.9` on `*ndiff` ✓ | `space('ndiff', 'nwell')` | 340 | 430 | `None` |
| `dnwell.2` ✓ | `width('dnwell')` | 3000 | 1700 | `None` |
| `diff/tap.3` ✓ | `space('diff')` | 270 | 280 | 210 |
| `met1.4` ✓ | `enclose('metal1', 'via0')` | 30 | Absent role | Absent role |
| `met1.5` ✓ | `enclose('metal1', 'via0', sides='one')` | 60 | Absent role | Absent role |
| `via.5a - via.4a` ✓ | `enclose('metal1', 'via1', sides='one')` | 30 | `None` | `None` |
| `met2.5 - met2.4` ✓ | `enclose('metal2', 'via1', sides='one')` | 30 | `None` | `None` |
| `via2.4a - via2.4` ✓ | `enclose('metal2', 'via2', sides='one')` | 45 | `None` | `None` |
| `met3.4` ✓ | `enclose('metal3', 'via2')` | 25 | `None` | `None` |
| `met1.1` ✓ | `width('metal1')` | 140 | 230 | 160 |
| `met1.6` ✓ | `area('metal1')` | 83000 | 144400 | `None` |
| `met2.1` ✓ | `width('metal2')` | 140 | 280 | 200 |
| `met2.6` ✓ | `area('metal2')` | 67600 | 144400 | `None` |
| `met3.1` ✓ | `width('metal3')` | 300 | 280 | 200 |
| `met3.6` ✓ | `area('metal3')` | 240000 | 144400 | `None` |
| `var.2` / `var.1` ✓ | `device('varactor')` | 1000/180 | `None` | `None` |
| `CONT` 170/170/0 | `cut_array('contact')` | 170/170/0 (implied) | 220/250/5 (implied) | `None` |
| `MCON` 170/190/0 | `cut_array('via0')` | 170/190/0 (implied) | Absent role | Absent role |
| `VIA1` 150/170/55 | `cut_array('via1')` | 150/170/55 (implied) | 260/260/0 (implied) | `None` |
| `VIA2` 200/200/40 | `cut_array('via2')` | 200/200/40 (implied) | 260/260/10 (implied) | `None` |
| `VIA3` 200/200/60 | `cut_array('via3')` | 200/200/60 (implied) | 260/260/10 (implied) | `None` |
| `VIA4` 800/800/190 | `cut_array('via4')` | 800/800/190 (implied) | 260/260/10 (implied) | `None` |
| — | `width('urpm')` | `None` | Absent role | Absent role |
| — | `enclose('nwell', 'varactor', device='varactor')` | `None` | `None` | `None` |
| — | `enclose('nwell', 'dnwell')` | `None` | `None` | `None` |
| — | `enclose('npc', 'contact')` | `None` | Absent role | Absent role |
| — | `space('contact', 'tap')` | `None` | `None` | `None` |

## Rule values that differ between a PDK's own files

Where two files of one PDK give different values for what looks like one rule, the outcome is
recorded here (and, for an installed PDK, in its manifest under `audits`).

| PDK rule | Files | Outcome |
|---|---|---|
| sky130A `met3.4` / `m3.4` | `sky130A.tech:4497` says 25 nm, `sky130A_mr.drc:583` says 65 nm | One rule, two reference shapes. The published table has m3.4 = 0.065 um and via2.4 = 0.040 um, and Magic's via2 type already includes the 40 nm surround (`squares-grid 40 200 200`, line 1231), so 65 - 40 = 25. Both values are right. The tech file's message names `met3.4` where its neighbours write `via2.4a - via2.4`; worth an upstream note. |
| FreePDK45 `Metal1.4` | `rules.txt:39` is a minimum area of 0.00845 um2, `calibreDRC.rul:192` an enclosure of 0.035 um of via1 on two opposite sides | `rules.txt` is the older file. The kit's own release notes (`doc/FreePDK45_Release_Notes.txt`, "Design Rule Changes in this release") say the minimum area rules for metal straddling a contact or via (METAL1.4, METALINT.4, ...) were removed and the metal enclosure of contact and via became an enclosure on two opposite sides (METAL1.3-4, ...). The Calibre deck follows the notes; `rules.txt` still lists the removed rule. |
| FreePDK45 `Poly.6` | `rules.txt:17` 0.05 um, `calibreDRC.rul:96` 0.075 um | Not settled. The kit's release notes do not mention Poly.6, and the kit holds no rule table text beyond these two files (the DRC test layouts are binary OpenAccess). The Calibre deck is the later of the two files (the notes say its rules were updated in this release; `rules.txt` still lists rules the notes say were removed), so 0.075 is the likelier value. The NCSU design-rule wiki page could not be fetched here, so this stays open until someone reads it: if it says 0.075, `rules.txt` is stale; if 0.05, the Calibre deck is wrong and is a bug to report to NCSU. |
