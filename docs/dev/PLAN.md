# LayoutRack plan

How LayoutRack gets from interface-only to translating rule decks between
Magic, KLayout and Calibre, and proving each translation. Read with
`README.md` (what it is) and SpiceRack's `docs/dev/ARCHITECTURE.md` (the design
this one copies).

Status of this file: proposal. Phase 0 is measured: `docs/verification.md`
holds the measurements, and section 13 says what they changed here.
Decisions marked **open** need the owner.

---

## 1. What is being converted

A "layout engine" here is a physical-verification tool, and what moves between
them is its **rule deck**:

| Stage | Magic | KLayout | Calibre |
|---|---|---|---|
| layer mapping (GDS to tool layers) | `cifinput` / `cifoutput` sections | `input(l, d)` | `LAYER`, `LAYER MAP` |
| derived layers | `cifinput` ops, `templayer` | Ruby method chains | layer operations (`AND`, `SIZE`, `INTERACT`, ...) |
| DRC | `drc` section, on Magic tile types | `width`, `space`, `enclosing`, ... | rule checks `name { ... }` |
| connectivity | `connect`, `contact` sections | `connect(a, b)` | `CONNECT a b BY c` |
| devices | `extract` section `device` lines | `extract_devices(mos4(...), {...})` | `DEVICE` |
| LVS compare settings | Netgen setup Tcl | `same_device_classes`, `tolerance`, ... | `LVS ...` statements |
| ERC | little: `extract` warnings (labels shorted or split), antenna check | LVS scripts: `soft_connect`; net and device checks written as Ruby over the extracted netlist | ERC statements in SVRF (path checks, soft-connection checks); Calibre PERC (Tcl rule files) for topology ERC |
| PEX | `extract` coefficients | (resistance only) | xRC / xACT rule files |

Not in scope, and why:

- **Layout geometry** (GDS, OASIS, `.mag`, LEF/DEF macros). KLayout's
  `strm2*` and Magic's `gds read`/`gds write` already convert it. The one piece
  LayoutRack adds is the layer mapping, which it has anyway (Magic's
  `cifinput`/`cifoutput` are a layer mapping). A `layermap` writer for `.lyp`,
  `.map` and Magic `cifinput` is in phase 7. **Open:** confirm geometry
  conversion stays out.
- **Running checks.** LayoutRack plans tool runs and reads their results. It
  never computes a DRC itself.

## 2. What is hard (the rest of the plan is about these)

1. **The same words mean different things.** The sky130 decks show it:
   - Magic `spacing ... 140 touching_ok "(met1.2)"` and KLayout
     `non_huge_m1.space(0.14, euclidian).output("m1.2")` are the same rule,
     with different names (`met1.2` and `m1.2`), on different layers (Magic
     types, GDS layers). Measured (verification.md 1), the metric is not
     even in Magic's tech file: Magic measures Manhattan unless an rc
     script says `drc euclidean on`, which sky130's `.magicrc` does.
   - Measured to differ between the three tools' defaults:
     - shielding: KLayout shields, Calibre and Magic do not;
     - corner-touching shapes: KLayout and Magic flag them, Calibre does
       not;
     - zero enclosure: KLayout flags it, Calibre does not;
     - acute tips: KLayout's width check flags them, Calibre does not;
     - 45° edges: Magic measures along x/y and misses a 134 nm-wide 45° bar
       that the others flag.
   - Measured to agree: every tool uses `<`, so a value at the limit
     passes; and Euclidean, square and projection mean the same in KLayout
     and Calibre.
   - A translation that gets one of these wrong passes a layout the foundry
     deck fails. In verification that is the worst outcome. Every semantic
     choice must be stated, measured, or reported.
2. **Magic does not check GDS.** Its DRC runs on tile types (`ndiff`, `mcon`,
   `*m1`), which `cifinput` derives from GDS layers. A contact is one tile.
   The cut array is made by `cifoutput` (`squares-grid 0 170 170`). So:
   - Magic DRC to KLayout means composing each type with its `cifinput`
     expression.
   - Via-array rules (cut size, cut spacing, enclosure) are not `drc` lines
     at all. They sit in the `squares` parameters and must be read from there
     as implied rules.
   - `edge4way` is a general edge rule with no one-to-one form elsewhere.
3. **Decks are programs.**
   - KLayout decks are Ruby. `sky130A_mr.drc` has `$feol` switches, `if`
     blocks, helper methods with Ruby blocks (line 225), and
     `if backend_flow = AL`, which is an assignment and so always true.
   - Netgen setups, Calibre TVF and PERC rule files are Tcl.
   - Parsing a subset of either language would read little of real decks.
     So they are **run, not parsed** (section 5.1): an embedded interpreter
     executes the deck against stub DSL commands that record what it asks
     for.
4. **Calibre is licence-gated** (section 9). A licensed Calibre 2026.1 is
   available for audits: a one-rule DRC run there gave the expected results.
5. **ERC has no common form.** DRC is geometry in, edge pairs out, and all
   three tools say it the same way. ERC is not:
   - It is about nets and devices: a floating gate, a missing well tie, a
     thin-oxide gate on a 3.3 V net.
   - It needs connectivity and device recognition first, so it sits on top
     of LVS.
   - It needs facts no deck holds: which net is a supply, at what voltage,
     and what each device is rated for.
   - Where it is written down, it is mostly code: Calibre PERC is Tcl, and
     KLayout's net checks are Ruby loops over the netlist.
   - Magic and Netgen have almost none.

   So ERC is mostly *written* into KLayout, from a canonical description,
   rather than translated line for line.
6. **Rule ids are not shared.** Two native decks name the same rule
   differently, so comparing them needs an id map. Translated decks keep the
   source ids, so translation audits do not need one.

## 3. Principles carried over from SpiceRack

- **One canonical vocabulary.** Every reader produces it and every writer
  consumes it. There are no pairwise converters.
- **Nothing is dropped in silence.** Every loss is a report row with the
  reason and the dialects that can say it, and the exit status is 1.
- **Numbers are exact.** `0.14` is the digits `14` and the exponent `-2`
  (µm), never a float. Off-grid values are an error.
  - A length can also carry a database-unit term: KLayout decks write
    `0.2 + 1.dbu`, whose value depends on the layout checked, not on the
    deck.
  - So a canonical length is `decimal µm + integer dbu`, and the writer
    keeps the `dbu` term symbolic where the target allows it.
- **Every claim is checked.** Each claim about a tool's semantics has a
  measurement in `docs/verification.md`.

New, specific to verification:

- **Every approximation says which way it errs.**
  - `conservative` (warning): the target flags everything the source flags,
    and perhaps more.
  - `permissive` (error): the target may miss a violation the source catches.
  - A permissive translation is never a warning.

## 4. The canonical vocabulary

The interface today has `Check(kind, layers, value, options)`. That cannot
hold rules whose check output feeds more operations. sky130 `m1.5` does this:
`m1.enclosing(...).second_edges.width(...)`, then `interacting`, then
`output`. So the truth is a **typed operation graph**, and `Check` becomes an
output of that graph plus a summary view.

### 4.1 Value types

| type | is | made by |
|---|---|---|
| `region` | polygons | inputs, booleans, sizing, selections |
| `edges` | edges | `edges`, edge filters, `pairs.first/second` |
| `pairs` | edge pairs (a measured violation) | dimensional checks |
| `texts` | labels | text inputs |

### 4.2 Operations (closed list; each row of `src/core/schema.zig`)

| group | ops | notes |
|---|---|---|
| input | `input(layer, datatype)`, `texts(layer, datatype)`, `extent`, `empty` | drawn layers keyed by GDS pair, not name; `datatype` may be any or a range (KLayout `input(68)`) |
| grid | `snap(grid)`, `transform(t)` | sky130 KLayout snaps derived layers (`.snap(0.005)`) |
| boolean | `and`, `or`, `not`, `xor`, `merge(min_count)` | n-ary `and`/`or` flattened and sorted |
| sizing | `size(dx, dy, corner)`, `open(d)`, `close(d)` | `open`/`close` = under-over / over-under; corner mode: square, octagon, round, acute-kept |
| select | `interacting`, `inside`, `outside`, `overlapping`, `touching`, `enclosing`, `covering`, each with optional count range and a `negate` flag | one op and a flag, not `not_interacting` beside `interacting`, so every selector has its negation |
| filter | `with_area`, `with_width`, `with_perimeter`, `with_holes`, `with_bbox`, `rectangles`, `squares`, `with_angle` | each with a comparison (`lt le gt ge eq ne in`) |
| shape | `holes`, `hulls`, `bbox`, `corners`, `squares_grid(border, size, space)` | the last is Magic's contact cutting, needed for implied via rules |
| tile | `grow_min(value, unit, grid)`, `bridge(spacing, value, unit, grid)`, `boundary(layer)` | Magic's tile operations, measured in verification.md 18; KLayout only |
| edge | `edges`, `edge_filter(angle, length)`, `inside_part`, `outside_part`, `extended(at_start, at_end, outward, inward)`, `coincident`, `first`, `second`, `to_region(e)` | `extended` is written for KLayout and SVRF (`EXPAND EDGE`) |
| check | `width`, `space`, `notch`, `isolated`, `separation`, `enclosing`, `enclosed`, `overlap` | to `pairs`; options below |
| aggregate | `density(window, step, range)`, `antenna(gate, metal)` | `antenna` is a check with `value` (the ratio), `diode` and `diode_credit`, written for KLayout and SVRF (verification.md 19); `density` is a check with `value` (basis points), `cmp`, `window` and `step`, written for KLayout and SVRF and read from SVRF; the windows agree on both tools on the fixture (verification.md 19) |
| grid | `off_grid(grid)`, `bad_angle(allowed)` | |
| output | `output(id, message)` | a rule: id, stage, message, switch condition |

**Option contract.** Every op declares the option keys a node must carry and the ones it
may carry (`schema.required`, `schema.allowed`), derived from what the readers build; a key
outside the second list, or one missing from the first, is a malformed node. Three places
enforce it and nowhere else: the rules-JSON reader (`error[invalid]` row, the node left
out), the Python builder (`TypeError` naming the allowed keys) and `write.zig`, which first
runs the same check on a rule set made some other way (`invalid` rows, the rules reading the
node left out), then compares every option key in use with the target's `caps`: a key the
target cannot write is one `unsupported` row per rule naming who can (the writer still
writes the rule as far as it can). So a writer unwraps required keys only, and no writer drops an option in silence.
`file` and `line` (where an `opaque` node's text came from) are not compared with caps.

**Check options.** These are the semantics. Each defaults to `unset`, never to
one tool's default. Each reader fills in its tool's default explicitly, and
the table gives the measured defaults (verification.md 1):

| option | values | KLayout default | Magic (sky130 as shipped) | Calibre default |
|---|---|---|---|---|
| `metric` (corners) | euclidean, square, projection | euclidean | euclidean with the PDK's rc; square-like (Manhattan) from the tech file alone | euclidean |
| `angled` (non-Manhattan edges) | normal, axis | normal | **axis**: measured along x/y | normal |
| `cmp` | lt, le | lt | lt | as written |
| `shielded` | yes, no (finer levels in a dialect's table) | yes (`transparent` = no) | no | no |
| `corner_touch` (shapes meeting at a point) | measured, ignored | measured: flagged | measured: flagged | ignored |
| `acute` (wedge tips in width/space) | measured, ignored | measured | ignored (a separate angle rule) | ignored |
| `zero_enclosure` (flush inner edge) | flagged, ignored | flagged | n/a (enclosure is in contact types) | ignored |
| `outside` (enclosure: inner sticking out or outside) | flagged, ignored | ignored (separate `not_inside`) | n/a | ignored |
| `scope` | intra, inter, both | `space` both, `notch` intra, `isolated` inter | both | both |
| `min_projection` / `max_projection` | run length | | | |
| `whole_edges`, `opposite` filters, `rect_filter`, `negative` | | | | |

KLayout recipes for Magic are measured (`docs/dev/klayout-recipes.md`,
`tools/measure/recipes.sh`). Every construct sky130's tech uses has one, and
all are exact except two kinds:

- width, spacing `touching_ok`, absence-illegal surround and `rect_only` are
  `conservative` on 45° geometry, because of Magic's axis measurement;
- Magic's `met1.7` hole-area rule never fires.

KLayout's `without_touching_corners` gives `corner_touch: ignored`, so
Calibre's default has an exact KLayout form too (not yet run against
Calibre).

A writer whose tool cannot take an option, and cannot reach the same result
with a rewrite, reports it.
- `conservative` where the target flags more. Example: Magic to KLayout on
  45° geometry.
- `permissive` where it flags less. Examples: KLayout to Magic on 45°
  geometry, or KLayout's shielded default standing in for an unshielded
  source.

### 4.3 Beyond DRC

| part | contents |
|---|---|
| `connect(a, b, via?)`, `soft_connect`, `global(net)`, `label(region, texts)` | LVS and antenna connectivity |
| `device(spice_name, seed, terminals{}, params{})` | `params` are measurements: `w = width(gate ∩ diff along sd)`, `l = ...`, `area`, `perimeter`, `value = sheet_r × squares`. `spice_name` is SpiceRack's device name |
| `compare` settings | permutable pins, property tolerances, parallel/series merge, ignored classes, black boxes, name equivalences |
| `stack` | per-layer thickness, height, sheet R, eps_r (ITF-like) |
| `extract_coeffs` | per-type area and fringe caps, sheet R (Magic `extract`) |
| `switch(name, values)` | deck variants: Magic `variants`/`style`, KLayout `$feol`, SVRF `#IFDEF` |

### 4.4 ERC

ERC adds two value types to the graph and a set of checks over them.

| type | is | made by |
|---|---|---|
| `nets` | the nets of a connectivity (`connect` rows) with their shapes, labels and ports | `nets(connectivity)` |
| `devices` | recognised devices with their terminal nets | `devices(device rules, nets)` |

**Facts ERC needs that decks do not hold.** Each is a canonical row, filled
from the deck where it says it, from the PDK manifest otherwise:

- `net_class(pattern, kind, voltage)`: kind is power, ground or signal. The
  pattern matches label names (`VPWR`, `VGND`, `vdd*`).
- `device_rating(spice_name, v_gate_max, v_ds_max)`: SpiceRack's manifests
  already tag devices with `vdd` (sky130: `1v8`, `3v3`, `5v0`).
- `domain(region or net set, voltage)`: for designs with more than one
  supply.

**Checks.** Each produces markers tied to a net or a device, not only to a
region.

| group | check | means |
|---|---|---|
| labels | `label_short` | two labels with different names on one net |
| | `label_open` | one name on two nets |
| | `label_off_shape` | a label that touches no shape of its layer |
| floating | `floating(layer)` | shapes on no labelled net and on no device terminal (sky130 `m1.x` does this by geometry today) |
| | `floating_gate` | a gate net with no source/drain connection and no port |
| | `floating_well` | a well with no tap |
| ties | `well_tie(well, tap, net_kind)` | each n-well tied to power, each p-substrate region to ground |
| | `tap_distance(diff, tap, d)` | latch-up: every diffusion within `d` of a tap. Geometric, so it is the DRC part of ERC |
| | `bulk(device class, net_kind)` | nMOS body on ground, pMOS body on power, or the net class named |
| soft connections | `soft_connect(a, b)` | nets joined only through a high-resistance layer (well, substrate) that join different hard nets. Calibre soft-connection checks, KLayout `soft_connect` |
| paths | `path_to(net_kind)` | every net reaches a supply or ground through device channels (Calibre path checks) |
| | `supply_short` | two power nets of different classes merged |
| voltage | `overvoltage(gate, v)` | a device whose gate or channel sees a net above its rating (thin oxide on a 3.3 V net) |
| | `domain_crossing` | a net driven from a supply above the gate rating of a device it drives, with no level shifter device among its drivers (written for KLayout) |
| antenna | `antenna` | already in 4.2. It needs nets, so it is ERC-adjacent and shares this machinery |
| ESD | `esd_path(pad, clamp)` | every pad reaches a clamp device. PERC-level; phase 7 reads and writes it only if the PERC subset allows, otherwise `unsupported` |

Each check has options in the style of 4.2:

- what counts as a port;
- whether a label on a pin purpose counts as a driver;
- whether series resistors count as a path;
- what defines a level shifter (a cell name pattern).

### 4.5 Identity and the summary view

- A node is hash-consed: `(op, inputs, options)` gives one node. Two decks
  that derive the same layer the same way then share a node, and two
  canonical rule sets can be compared structurally. Structural equality
  proves equivalence; inequality proves nothing and falls back to the
  geometric audit (section 7).
- `Check` stays in the Python interface as a view. When an output's root is
  one dimensional check on input-derived regions, `kind`, `layers`, `value`
  and `options` are filled. A new field, `expr`, always holds the graph.
- `Rules.table()` stays as is (ids to values). Add
  `Rules.value("space", "met1")`: the smallest value of a simple check of that
  kind on that layer. `rla` wants this, since it does not care about rule ids.
- Lengths: the README says integer nm. Advanced nodes use sub-nm grids, so
  store exact decimals and give nm in `table()` only when exact. A non-exact
  value is a warning.

### 4.6 Python: a deck you can write, from any deck you have

As in SpiceRack (`sprack.Circuit`, `python -m sprack`), the canonical
vocabulary has a Python builder. It is one more dialect, written in Python:

```python
import layoutrack as lr

d = lr.Deck("sky130", grid="0.005")
met1, via, met2 = d.input(68, 20, "met1"), d.input(68, 44, "via"), d.input(69, 20, "met2")
wide = (met1 & met1.size(dx="-1.5").size(dx="1.5")).named("met1_wide")  # booleans are operators
d.width(met1, "0.14", id="met1.1", message="Metal1 width < 0.14")
d.space(met1, "0.14", id="met1.2", metric="euclidean", shielded=False, touching_ok=True)
d.enclose(via, met1, "0.055", id="via.4a", zero_enclosure="flagged")   # inner, outer
d.connect(met1, met2, via=via)
with d.switch("drc_variant", "full"):                                  # a guarded block
    d.space(wide, met1, "0.28", id="met1.3b")

print(d.deck("klayout"))     # or "magic", "svrf", "rules"; raises lr.Unsupported with the reason, strict=False gives the report
```

- **The vocabulary is closed.**
  - Every op and option of 4.2 is a method or keyword.
  - An unknown keyword is a `TypeError` that lists the valid ones.
  - Options left out stay `unset`, never a tool's default. Writing an
    `unset` option is reported where it matters.
- **Numbers** are strings, or ints in nm. A float is refused, as in
  SpiceRack, because `0.3` is not exact.
- **Any deck becomes a script.** `lr.to_python(text, dialect)` and
  `python -m layoutrack --from magic sky130A.tech` print a flat script of
  builder calls that rebuilds the same canonical rule set.
  - Running it and writing any dialect gives exactly what translating the
    deck directly gives. A test holds that for every dialect.
  - Anything the reader kept as `opaque` (5.1a) becomes a
    `d.code(text, dialect)` block of the source's text, the one thing with
    no call.
- **The builder lives in Python, over the canonical JSON.** The core never
  runs Python: a script is the user's own code, run by Python. There is no
  `--from python` reader.
- **Settled in phase 1b** (`python/layoutrack/builder.py`, from `_core.vocabulary()`):
  - Methods carry the op's own name: `.size(dx=, dy=, corner=)`, `d.enclose(inner, outer, v)`; `gds` is `d.input`, `unsupported` is `d.code`.
  - An unnamed derived layer is inlined in the tree that uses it; no name is made up.
  - Every `schema.Key` is a keyword of every op, as `keyType` and the JSON reader allow;
    a per-op key list in `schema.zig` would narrow the builder with no Python change.
    Name options take `schema.words(key)`; `grid` in µm is `dbu_nm` in nm.
  - Until the `opaque` op exists, `d.code` is an `unsupported` node and its dialect is not kept.
  - `to_python` of Magic text takes `rc=` (the rc script) to equal `read_file`'s rules.

### 4.7 PDKs, layers and roles

The Python registry locates installed decks from a package manifest. Each PDK
exposes its selected rules source, technology grid and deck paths by stage and tool.
Magic CIF output and KLayout layer properties supply the GDS pairs, purposes
and source locations. Technology LEF supplies routing and cut order. The rules
and manifest identify recognition layers and the remaining process roles.

Role queries inspect canonical checks. They select the largest applicable
minimum, keep the first tie in deck order and return all candidates with their
conditions and provenance. Device recognition narrows device-specific queries.
CIF square arrays supply cut dimensions, with canonical width, spacing and
below-layer enclosure as a fallback. Missing constraints return `None`.
See the [PDK API and coverage](../pdk.md).

## 5. Architecture

Same shape as SpiceRack, smaller.

```
bytes ─lex─▶ tokens ─parse(family)─▶ dialect AST ─lower(dialect tables)─▶ canonical graph
                                                                              │ normalise
report ◀── rows from every stage                                              ▼
bytes ◀─emit─ target statements ◀─raise(dialect tables, rewrites)── canonical graph
```

### 5.1 Syntax families, not one grammar language

SpiceRack's `.spgrammar` works because every SPICE dialect has one shape:
line statements with positional and `key=value` slots. Deck languages come in
three shapes:

| family | dialects | front end |
|---|---|---|
| sectioned records | Magic tech | parser: section/`end`, line records, `\` continuation |
| keyword statements | SVRF, LEF, ITF | parser: statements, `{}` blocks, `#IFDEF`/`INCLUDE` |
| Ruby programs | KLayout DRC and LVS | **traced execution** in embedded mruby |
| Tcl programs | Netgen setup, Calibre TVF, PERC | **traced execution** in embedded libtcl 8.6: Netgen is a Tcl 8.6 extension, real rule files use namespaces, TclOO and tcllib, and 8.6's safe child interpreters give the sandbox, which Jim Tcl does not have |

The parser for each family is generic code. What a keyword or method means
(op, slot order, default options, reasons it cannot be written) is a table per
dialect. The engine code names no dialect, and a lint string check holds
that, as in SpiceRack.

**Traced execution.** The interpreter runs the deck with the tool's DSL
replaced by stubs:

- Every stub call appends a node to the canonical graph and returns a
  proxy holding the node id: `input(68, 20)`, `.sized(-1.5)`,
  `.space(0.14, euclidian)`, `.output("m1.2", ...)` in Ruby, and
  `permute`, `property` in Netgen. The caller's line comes from the
  interpreter's backtrace, so report rows keep source lines.
- Loops, helper methods, string building and `if` all just run, so nothing
  needs a parser.
- **TVF** that runs before the rule file is compiled stubs `tvf::VERBATIM`
  and its siblings to collect the SVRF text the script generates. That text
  goes to the SVRF reader.
  - Audit: on the licensed host, the captured SVRF is compared with the SVRF
    Calibre itself produces from the same TVF and arguments.
  - TVF that runs during the check is `opaque`.
- **PERC** set-up procs run with recording stubs. Check procs with condition
  callbacks go through 5.1a.
- **Numbers.** Ruby parses `0.14` as a double, and mruby 4.0's float reader
  is not correctly rounded: the literal `0.3` lands one unit in the last
  place off. So the host reads the double's bits and rounds to 15
  significant digits.
  - Measured on sky130's deck, that gives back all 179 float literals exactly
    (verification.md 3).
  - A computed value that lands off the deck's grid is snapped, with an
    `inexact` warning.
  - `.dbu`, `.um` and `.nm` are stubbed to give the symbolic `dbu` term of
    section 3, not a number.
- **Switches.** Execution takes one path. Switches are found by a lexical
  scan for `$name` globals (Ruby) or `#IFDEF` names (SVRF). The deck runs
  once per switch assignment (the deck's defaults unless `--switch` says
  otherwise). `--all-switches` runs every combination, up to 64, and merges
  them: a node present in every run is unconditional, any other is guarded
  by the switch values it appeared under.
- **Queries about the design.** Netgen setups ask which cells exist
  (`lsearch $cells $dev`) and what state Netgen is in (`model blackbox`).
  - Cell lists are answered with every device the PDK defines (SpiceRack's
    catalogue) plus one symbolic cell.
  - A `regexp` on the symbolic cell becomes a pattern rule, and what the
    branch does applies to every cell matching it. sky130's setup gives 16,
    such as `sky130_fd_sc_*__decap_N` cells getting
    `property parallel enable`.
  - A yes/no query about the tool's state is a decision, run both ways like
    a switch. Measured: 1,285 recorded calls, each with its line
    (verification.md 3).
- **Check-time callbacks.** Some code runs per shape, net or device while
  the check runs, not while the deck is set up. Examples: sky130's own
  `DRCLayer#with_holes`, which loops over polygons testing `p.holes`; a
  PERC proc run per net; a KLayout LVS loop over `netlist.each_device`.
  These are covered under "Callbacks" below.
- **Sandbox.** A deck is untrusted code. The interpreters are built without
  file writes, `exec`, sockets or process control:
  - mruby with no `mruby-io`, `mruby-process` or `mruby-socket` gem;
  - Tcl decks run in a safe child interpreter (`interp create -safe`), with
    only the stubs and the include resolver aliased in.
  - `source`/`load`/`require` go through LayoutRack's include resolver,
    which reads only under the deck's directory and paths the caller names.
  - A run has an instruction and memory budget.

**Do not write a `.lrgrammar` language yet.** Dialect tables start as Zig data
(`src/dialects/magic.zig`, ...). A data-file form is worth making only when
someone needs a dialect without rebuilding. One exception may force it early:
keeping SVRF private (section 9).

### 5.1a Callbacks: Tcl and Ruby meet in a predicate IR, not in each other

LayoutRack never translates Tcl source into Ruby source. A deck's code is one
of three kinds, and each is handled differently.

**1. Set-up code.** Loops that build rules, helpers, switches, includes. This
is almost all of every deck. Tracing flattens it into the canonical graph,
and the target is written fresh from the graph. No source survives, so no
language translation is needed.

**2. Check-time predicates.** A callback is reduced to a **predicate
expression**, a small canonical IR:

- comparisons and arithmetic on properties of shapes (`area`, `perimeter`,
  `holes`, `bbox`, `points`), devices (`w`, `l`, `nf`, model name) and nets
  (`name`, class, voltage, connected device counts);
- `and`, `or`, `not`;
- name matching: glob or regex, kept with its dialect and converted (Tcl
  ARE, Ruby Onigmo and glob differ only at the edges; a pattern that uses
  an edge is `unsupported`).

The IR is reached by running the callback **symbolically**:

- It is called with proxy arguments, and every property read and comparison
  records a node.
- Each `if`, `&&` and `||` on a symbolic value is a decision. Ruby cannot
  overload these, so the callback is re-run once for each assignment of its
  decisions, up to 10 decisions per callback.
- Which outcome (insert, flag, return) happens under which decisions gives
  the predicate.
- Tcl is easier: `if`, `expr` and `while` are commands and can be replaced
  in the interpreter.

Then the predicate is matched against the canonical ops. sky130's
`with_holes(1, nil)` traces to `holes >= 1` and becomes the ordinary
`with_holes(ge 1)` filter, which every target writes natively. A predicate
with no op stays a predicate node. Writers emit it as a fixed template:

- a Ruby block for KLayout;
- a Tcl proc for PERC;
- `unsupported` for Magic and Netgen.

That is the only place Tcl meets Ruby: Tcl to IR to Ruby, and the reverse.

**3. Everything else.** State carried across calls (counters, dicts), loops
whose length depends on the data, recursion, string building, I/O. Each is
an `opaque` node holding its source range, with an `unsupported` row and
the line. Same dialect to same dialect passes it through unchanged.
Aggregates that recur in real decks, such as counting devices on a net, are
promoted to IR ops when a corpus shows them, not before.

The vocabulary also gains **cell filters**: rules scoped to cells by name
pattern. sky130 excludes `*sky130_sram_*kbyte_*` from some rules through
`layout(...).select("-...")`, and SVRF has cell exclusion statements.

### 5.2 Modules

```
src/core/schema.zig     ops, value types, option slots, report codes
src/core/ir.zig         the graph (MultiArrayList of nodes; input and option pools), rules, report
src/core/decimal.zig    exact numbers (port SpiceRack's number lexing)
src/core/normal.zig     hash-consing, flattening, constant folding
src/syntax/records.zig  family parsers
src/syntax/stmts.zig
exec/                   the deck interpreters, a Zig package of its own (built: phase 4a), exported as module `exec`:
  src/                  traceRuby / traceTcl -> call trace (rows: op, recv, file, line, args with exact Decimal and Length{um, dbu})
  src/c/                the C hosts for mruby and Tcl; cap_alloc.c (memory cap for both)
  stubs/                the KLayout DSL prelude (Ruby) and the Netgen stubs (Tcl); the TVF stubs (phase 5b, `src/stubs/tvf.tcl`; PERC's come later)
  vendor/mruby/         the mruby 4.0.0 amalgamation, made by tools/vendor-mruby.sh (+ mruby-4.0.0.patch: MinGW setjmp, allocator guard)
  vendor/tcl/           Tcl 8.6.16 sources + targets.zig (per-target flags from its configure), made by tools/vendor-tcl.sh; script library embedded; unthreaded
src/dialects/<d>.zig    lower and raise tables per dialect
src/read.zig src/write.zig
src/host/main.zig       the CLI
src/host/pyext.zig      CPython limited API, JSON across
```

The deck IR is small (thousands of nodes), so no performance work beyond the
natural SoA. The lint gate already exists.

**Targets.** Measured with `zig cc` 0.17.1 (verification.md 4):

- Both interpreters build for Linux x86-64 and arm64 (glibc 2.28), macOS and
  Windows.
- wasm32 does not build: mruby and Tcl need setjmp, which needs the
  WebAssembly exception-handling proposal. A wasm LayoutRack therefore has
  no deck interpreters. It reads Magic, SVRF, LEF and the rest, writes
  every dialect, and reports KLayout, Netgen, TVF and PERC input as
  `unsupported` with that reason.

### 5.3 What is Python, not Zig

`job`, `run`, `results` and `compare` move to pure Python, using the stdlib
only:

- `.lyrdb` is XML: `xml.etree.iterparse`.
- Calibre ASCII results are text.
- Netgen has `-json` output.
- Magic markers come from the driver script `job` writes (`drc listall why`
  dumped as text).

The interface stub currently routes these through `_core`. Change that. Move
them to Zig only if a full-chip results file measures too slow.

Built (phase 3a: `python/layoutrack/runs.py`, `python/test_runs.py`). The
`tools/measure/run.sh` matrix is unchanged through it, and sky130 `inv_1`
LVS is clean through Magic extraction and Netgen; a copy with one poly
contact deleted fails on its pin `A`. Measured while building it:

- Magic extraction needs nothing from sky130's rc:
  `extract do local; extract all; ext2spice lvs; ext2spice -o F`. The
  defaults are `sky130(vendor)` input and `ngspice()` extraction.
- Netgen exits 0 even when the netlists differ. `clean` is decided from its
  `-json` output, which is named after the report (`lvs.out` gives
  `lvs.json`), and a pin-only failure shows only in the pin lists.
- Left for 3b (done, section 8 row 3b):
  - `remote_run` against a real csh host;
  - KLayout markers in non-top cells are read in that cell's frame, so they
    must be transformed to the top before the mutation corpus uses deep
    hierarchy;
  - Magic jobs take `euclidean` only via `extra`. They should take it from
    the Magic reader's rc result once phase 1 lands.

### 5.4 Command line

```
layoutrack translate --from magic --to klayout sky130A.tech -o sky130.drc [--stages drc] [--switch full]
layoutrack read  --from magic sky130A.tech          # canonical JSON
layoutrack write --to klayout rules.json
layoutrack table --from magic sky130A.tech          # rule values, for rla
layoutrack audit --from magic --to klayout sky130A.tech   # read(write(x)) == x
layoutrack caps | why-not klayout density | dialects
python -m layoutrack --from magic sky130A.tech      # the deck as a Python builder script
```

Exit status as in SpiceRack: 0 clean, 1 report has an error, 2 bad command
line.

## 6. Dialect notes (what each reader and writer must handle)

### Magic tech (read: full; write: limited)

- Sections needed: `tech`, `planes`, `types`, `contact`, `aliases`, `styles`,
  `compose`, `connect`, `cifoutput`, `cifinput`, `drc`, `extract`. Type
  expressions: `*m1` (m1 and the contacts containing it), `allm1` (alias),
  `~(a,b)` (complement), `/a` (plane).
- `drc` rules: `width`, `spacing` (`touching_ok`, `touching_illegal`,
  `surround_ok`), `surround` (`absence_ok`, `absence_illegal`,
  `directional`), `overhang`, `extend`, `exact_overlap`, `rect_only`, `area`,
  `angles`, `edge4way`, `edge`, `widespacing`, `maxwidth`, `cifwidth`,
  `cifspacing`, `cifmaxwidth`, `off_grid`, `variants`, `style`,
  `scalefactor`.
- **The rc script is part of the deck.** sky130's `.magicrc` turns on
  `drc euclidean on`, and without it Magic flags about 1,400 corner
  "violations" on 44 clean standard cells (verification.md 2).
  - The Magic reader takes the tech file and the rc script. The rc runs in
    the Tcl host with stubs that record `drc euclidean`, `drc style`,
    `snap`, `scalegrid` and `cif istyle`.
  - A tech file read without its rc sets the metric to Manhattan, with a
    warning.
- **45° edges.** Magic measures spacing and width along x and y even on 45°
  edges.
  - Magic to KLayout or Calibre, the target flags more on angled geometry:
    `conservative`.
  - The other way is `permissive`, an error, for any check that can see a
    non-Manhattan edge.
- **Grid.** Magic snaps GDS input to the tech's grid (sky130: 5 nm) when it
  reads it. Audits against Magic use fixtures on that grid.
- **DRC style.** Magic's default style is `drc(fast)`, which leaves out
  every `cif*` rule, and sky130's rc does not change it.
  - The reader records the style switch with Magic's default.
  - A translation says which variant it was written for, and the CLI's
    `--switch drc_variant=full` picks the full set.
  - Measured audits ran `drc(full)`.
- **Acute tips depend on context.** On a 21.8° tip, whether Magic's width
  rule fires depends on unrelated shapes in the cell with a vertex at the
  same height. Tips under 45° are reported `approximated` in either
  direction.
- Units. sky130 has `cifoutput scalefactor 10 nanometers` and
  `drc scalefactor 10`, so drc values are nm. Derive this from the file;
  never assume it.
- Rule ids live only in messages: `"Metal1 width < %d (met1.1)"`. The pattern
  is per PDK (the manifest gets `rule_id_pattern`). A message with no id gets
  a generated id and a warning.
- Two lowering modes:
  - `literal` (default) composes each type with `cifinput`, which is what
    Magic actually checks.
  - `intent` maps types to drawn GDS layers through the PDK manifest's
    layer table, which gives a deck that reads like the foundry rule. It is
    reported `conservative`/`permissive` where the two modes differ.
- Implied rules from `cifoutput squares-grid border size space`: cut width
  `eq size`, cut space `ge space`, enclosure `ge border`. Stage `drc`, id
  `<type>.implied.*`, info row.
- Writer. Magic checks only its own types, and only `cifwidth`/`cifspacing`
  reach GDS-derived layers. Anything else from a GDS-level deck needs new
  Magic types and `cifinput` lines. That is out of scope until someone needs
  it, so those checks report `unsupported`.

### KLayout (read: traced execution; write: full)

- Read: traced execution (5.1). The stub prelude defines:
  - every DSL method of the DRC and LVS engines (`input`, `polygons`,
    `labels`, region and edge methods, `connect`, `extract_devices`, ...)
    as recorders;
  - `report`, `source`, `deep`/`flat`/`tiles`/`threads` as recorded and
    otherwise ignored;
  - the `RBA::` objects decks touch (`CellView.active.filename`) as inert
    stubs.

  A call to anything not stubbed is an `unknown_construct` error with its
  line, and the run continues with a poisoned proxy, so the rest of the deck
  still comes through.

  Measured: `sky130A_mr.drc` traced whole, all 224 rules each with its
  line, in a sandboxed mruby built with `zig cc` (verification.md 3).
- Write:
  - `deep` mode;
  - every option explicit (metric, projection limits, `shielded`), never
    relying on KLayout's defaults. In particular, `transparent` when the
    source does not shield (Calibre, Magic); otherwise the translation is
    `permissive`;
  - a flush-enclosure or touching-corner difference (4.2 table) is fixed
    with an option where KLayout has one. Where it has none, it is reported:
    KLayout flagging more is `conservative`;
  - `output(id, message)` with the source id;
  - switches as `$name` with the source default.

### Calibre SVRF (read and write: subset, licence permitting)

- Read:
  - `LAYER`/`LAYER MAP`, `TEXT LAYER`, `ATTACH`;
  - layer operations;
  - rule check blocks with `@` messages;
  - `CONNECT`, `DEVICE`, `LVS` settings, `DENSITY`, `NET AREA RATIO`
    (antenna);
  - `#DEFINE`/`#IFDEF`, `INCLUDE`, `VARIABLE`, `PRECISION`/`RESOLUTION`.
  - TVF runs in the Tcl host, and the SVRF it generates is read as above.
- The public SVRF corpus: FreePDK45's and ASAP7's Calibre decks. Both readers
  are tested on them whole.
- Each option's semantics is specified in the dialect table and measured on
  Calibre (section 9, `docs/verification.md`).

### ERC, per tool

| | read | write |
|---|---|---|
| Magic | the antenna section; `extract` label warnings are results, not rules | `antenna` only; the rest is `unsupported`, with the reason "Magic has no net checks" |
| KLayout | `soft_connect`, `antenna_check`, geometric proxies (`not_interacting` floating checks); Ruby net loops through 5.1a | **the main target.** Each ERC check is a fixed Ruby template in an LVS script: `soft_connect` lines, then loops over `netlist.each_circuit`/`each_net`/`each_device` that write markers to the report database. Templates are tested one by one on fixtures (7.1). Measured (verification.md 5): the `floating_gate` template flags exactly the floating gates; KLayout's own soft-connection check covers one net split by a well (with `connect_implicit` and `top_level`); two different nets joined by a well are reported by nothing built in, so `soft_connect` needs its own template |
| SVRF | ERC statements: path checks, soft-connection checks, `NET AREA RATIO`, label short/open reporting in LVS | the same statements, where a check has one |
| PERC | the declarative subset of `perc::` calls (net and device checks with named functions); arbitrary Tcl is `unknown_construct` | as a later option, built like SVRF (section 9) |
| Netgen | nothing (comparison only) | nothing |

Net classes and voltages come from labels plus the PDK manifest. SpiceRack's
manifest gets `layout.nets` (patterns, kinds, voltages) next to the device
tags it already has.

### Netgen, LEF, ITF, IHP JSON, FreePDK45 rules.txt

- `netgen` is compare settings only.
- `lef` covers routing layers: width, spacing, `SPACINGTABLE
  PARALLELRUNLENGTH` (maps to run-length spacing), via rules, antenna.
- `ihp-json` and `fp45-rules` are value sources: they fill `table()` and
  give simple checks; anything they cannot describe is absent, not guessed.

## 7. Proving translations (the part that makes it trustworthy)

### 7.1 Semantic fixtures: measure each tool, not just translations

For every check op × option, a generator writes a small GDS where the right
answer is known from how it is built:

- at the limit;
- one grid below;
- a diagonal pair exactly at the limit (euclidean flags nothing, square
  does);
- touching;
- same-polygon notch;
- across cells, in arrays, rotated and mirrored instances;
- 45° and acute edges;
- holes;
- a third shape in between (shielding).

Run every tool's native rule for that op on it and record what it flags.
That gives `docs/verification.md`, one claim per row (e.g. "Magic `spacing`
measures corners as squares: fixture `space.diag`, Magic 8.3.x, flagged").
The dialect tables' defaults cite these rows.

Generator: Python with `klayout.db` (in the `check` shell), test tooling only.
The core never depends on it.

### 7.2 Translation audits

1. **Round trip.** `read(dst, write(dst, read(src, x)))` is structurally
   equal to `read(src, x)` after normalisation, or the report explains it.
   No tools needed, so it runs on every build.
2. **Fixtures.** Run the original deck and the translated deck on the
   section 7.1 fixtures. Markers must agree.
3. **Mutation corpus (nightly).**
   - Take DRC-clean sky130 standard cells (`sky130_fd_sc_hd` GDS from the
     PDK).
   - Make mutants: move one edge by ±1 grid, by ±(rule value), split and
     merge shapes, and flatten and re-nest hierarchy.
   - Run both decks and compare.
   - Each known disagreement goes in `tools/audit-baseline.tsv` with its
     cause (as SpiceRack's baselines do), and a new one fails the run.
4. **Native versus native.** Running sky130's own Magic and KLayout decks on
   the same corpus measures how far the PDK's two decks already disagree. It
   is the floor any translation is judged against, and it needs an id map
   (`met1.2` = `m1.2`) kept in the PDK manifest.

   Measured on 44 clean standard cells (verification.md 2), with each deck
   as the PDK runs it:
   - no disagreement on any rule both decks have;
   - Magic's remaining flags are rules KLayout's deck lacks (`LU.2`,
     `LU.3`, `nwell.4`, which a cell standing alone fails);
   - only 62 of 168 and 221 rule ids are spelled alike, so the id map is
     needed from the first audit on.

   The audit therefore splits a disagreement into two kinds:
   - **coverage**: a rule only one deck has. It is listed, and is no error
     of the translation;
   - **semantics**: the same rule, different markers. It is an error unless
     the baseline explains it.

### 7.3 Comparing markers

Markers differ per tool: Magic gives error boxes, KLayout edge pairs,
Calibre polygons or edge pairs. Compare by rule and region:

- convert each marker to a region;
- grow it by a tolerance (default 1 grid);
- markers agree when the regions intersect.

`by="rule+region"` replaces `rule+box`. The diff lists unmatched markers each
way.

ERC markers name a net or a device, and tools name unlabelled nets
differently (`net_17`, `_n42_`), so names cannot be compared. Each ERC marker
carries an **anchor** instead:

| marker is about | anchor |
|---|---|
| a labelled net | its set of label names |
| any other net | a point on one of its shapes |
| a device | its seed region (the gate) |

Two markers agree when the rule matches and the anchors match:

- labels: the sets are equal;
- a point: the point lies on the other tool's net (looked up in the other
  tool's extracted connectivity, which `results` keeps);
- regions: they intersect.

### 7.3a ERC fixtures

ERC fixtures are small circuits laid out with one fault each:

- an inverter with a floating input;
- a cell with its tap deleted;
- a pMOS with its body on ground;
- a 1.8 V device on a 3.3 V labelled net;
- two labels on one net;
- one label on two nets;
- an n-well island joined to another only through the substrate;
- a pad with no clamp.

Each has a clean twin. The mutation corpus adds ERC mutants of real
standard cells: delete one contact, one tap, one well tie, swap two labels.

### 7.4 Status per PDK and stage

Keep the README's ladder: `described`, `translated`, `audited`, `verified`.
A translation from Calibre with no Calibre to run is `translated`, and is
labelled unaudited in every output header.

## 8. Phases

Each phase ends with a done-when test. The order serves the first consumer
(Secular's `rla` item 7: the SKY130 rule table) and then the audit loop.

| # | Phase | Done when |
|---|---|---|
| 0 | **Vocabulary and measurement.** `schema.zig` op list; the fixture generator; semantics measured for width, space, enclose, area (7.1); interpreter and build feasibility | **Measured** for width, space, enclosure and area on KLayout, Magic and Calibre; tracing, sandboxing, cross-builds, TVF capture and one ERC template checked (`docs/verification.md`, `tools/fixtures.py`, `tools/measure/`). Left for the phase that needs it: overlap, extension, run-length tables, density, antenna; `schema.zig` comes with phase 1 |
| 1 | **Magic reader** (types, aliases, cifinput, drc, connect, extract devices), `rules` JSON both ways, `table()`, `value()`, CLI `read`/`table` | `ReadMagic` and `test_rules_json_is_lossless` pass; every line of `sky130A.tech` is understood or reported with its line; Secular can drop `scripts/gen_rules.py` |
| 1b | **Python builder and `to_python`** (4.6), on phase 1's JSON | every check, layer op and option of the vocabulary is reachable through the builder; `to_python` of `sky130A.tech` runs and rebuilds a rule set equal to `read_file`'s; an unknown keyword is a `TypeError` naming the valid ones. **Done**: `python/test_builder.py`; sky130A.tech is an 847-line script with 113 `d.code` |
| 2 | **KLayout writer**, DRC | `WriteKlayout` passes; the translated deck loads in KLayout with no error. **Done** (`src/dialects/klayout.zig`, `src/write.zig`, `src/caps.zig`, verification.md 7): sky130 Magic → KLayout writes 237 of 245 `fast` checks and 259 of 276 `full`; on 153 fixture cases every Magic/KLayout difference is a `conservative` row (45° geometry, met1.7) or an `unsupported` one (exact_overlap; `bridge`, `grow-min`, `mask-hints`, `boundary` layers); `Audit` passes on `python/fixtures/sky130_drc_cases.gds`. Measured: Magic ignores a cifinput op naming no layer; `bloat-all` = `or(layer, interacting(into, seeds))`; Magic's `area` skips contact-only regions; KLayout reads a bare integer as dbu, `+` does not merge, `interacting` takes a lone corner. Open: exact_overlap template |
| 2b | **Magic writer**, DRC: the base tech file with its `drc` section written from canonical rules; operands as Magic type lists (inverting `cifinput`), derived layers as a `lrdrc` cifoutput style for `cifwidth`/`cifspacing`/`cifarea`/`cifmaxwidth`; the rc lines (`drc euclidean`) beside it | sky130A.tech written on itself reads back structurally equal and Magic flags the same markers on the fixtures and 20 standard cells; foreign GDS-level rules flag their known answers or carry a non-exact row. **Done**: `src/dialects/magic_write.zig`, `python/test_magic_write.py`, verification.md 9 |
| 3 | **Audit loop**: Python `job`/`run`/`results`/`compare` for Magic and KLayout; fixtures and mutation corpus; baseline TSV; `nix develop .#check` in CI nightly | `Audit` passes; nightly runs the sky130 corpus; every row of the baseline has a cause |
| 3b | **Mutation corpus and gate** (built: `tools/mutate.py`, `tools/audit.py`, `tools/audit_gate.sh`, `tools/audit-baseline.tsv`, `tools/rule_aliases/sky130A.tsv`, `python/test_audit.py`) | done for native: 438 cells × (control + 10 kinds) = 4,814 cases; native 775 agree, 15,805 coverage, 849 semantic, all in 28 baseline classes with causes (verification.md 11); id map 41 normalised + 31 hand rows; gate 12–17 min. Translated: 6,520 semantic rows in 100 open classes, so the gate fails until the writer fixes them. Fixed on the way: Magic markers inside subcells were lost (checked flat now), markers on the layout edge missed (box grown 1 µm), deep-mode `.lyrdb` items placed in the top; `remote_run` checked on a csh host |
| 4a | **Interpreters** (built: `exec/`): sandboxed mruby and Tcl hosts, KLayout prelude, Netgen stubs, call traces | done: sky130 KLayout deck 930 calls + 1 `def`, 224 rules; Netgen setup 1,285 / 1,024 commands, 16 cell patterns; 14 hostile decks refused in under 5 s; 5 targets cross-compile, Windows trace identical under Wine |
| 4 | **KLayout reader** (4b: traces lowered to the IR): mruby vendored and sandboxed, the KLayout stub prelude; the Tcl host and Netgen stubs; tested on sky130 `_mr.drc`, IHP sg13g2 and gf180mcu KLayout decks and sky130's Netgen setup | each deck reads with every untraced call reported; round trip KLayout to KLayout is structurally equal; a sandbox test deck that writes a file, runs `exec` or loops forever is refused. **4b done** (`src/dialects/{klayout_read,netgen}.zig`, `tools/measure/klayout_values_vs_magic.sh`): sky130 `_mr.drc` with `--rd feol=1 beol=1 offgrid=1 seal=1 floating_met=1`: 934 calls, 224 outputs → 224 checks, 0 error rows; `--all-switches`: 32 runs merged to 246 checks (77 under `offgrid=1`, 57 `feol=1`, 51 `beol=1`, 54 also on `seal`); FreePDK45 `.lydrc`: 133 outputs → 87 checks + 22 connects, 36 rules blocked by `sized(-0.5 * (d - 1.dbu))` (half a dbu: no canonical length), 10 antenna deferred; IHP sg13g2 stops at line 182 (`File.expand_path`/`File.read` of its rule-value JSON; also 38 `# %include` lines not expanded); gf180's `.lydrc` is a GUI launcher (`IO.popen klayout -b -r ...`), refused at line 38. Values vs Magic (ids normalised: `/` dropped, `met`→`m`, `mcon`→`ct`): 44 shared ids, 38 equal, 3 differ (m3.4 65 vs 25 nm; met1.7/met2.7 hole area 0.14 µm² vs Magic's never-firing width 0), 3 with no single value. JSON round trip byte-identical. KLayout → KLayout through phase 2's writer: 63 of 224 rules written; on fixtures + recipe fixtures it misses no marker and adds 50, all from the writer's extra inner-outside-outer line on enclosures. Netgen: 576 settings (245 parallel, 117 tolerance, 87 delete, 78 series, 46 permute, 2 ignore, 1 equate pins under `blackbox=true`); the 16 regexp decisions give 7 pattern rules (each for both netlists) and 2 reported with no action. New canonical: ops `merge snap rectangles squares with_holes with_angle inside_part outside_part first second to_region predicate opaque`, keys `min_count angle_limit whole_edges rect_filter min/max_projection cells language`, `CompareKind` + `ir.Compare` (JSON `compare`); exec: forced decisions for Ruby callbacks (`Options.decide`), `.um` gives a float (KLayout: an integer distance is dbu) |
| 5 | **SVRF** reader and writer (section 9), TVF through the Tcl host; FreePDK45 and ASAP7 decks read whole; Calibre jobs through the remote runner | both decks read with every unread line reported; the 7.1 fixtures run on Calibre and its semantics rows are measured; SVRF to KLayout for FreePDK45 audited against Calibre on the fixtures and the mutation corpus **5a done** (`src/syntax/stmts.zig`, `src/dialects/svrf.zig`, verification.md 8): FreePDK45 `calibreDRC.rul` (156 checks) and `calibreLVS.rul` read with no error row (antenna, devices, LVS settings `deferred`); SVRF→SVRF reads back equal and rewrites to the same bytes; sky130 Magic→SVRF compiles and runs on Calibre, audited against Magic on both fixture sets with every disagreement a writer row; FreePDK45's deck and its rewrite agree on Calibre at and under each limit; `runs.job("calibre", "drc")`. Open: TVF (5b), ASAP7 (no public deck), Magic edge/extend/surround_ok rules to SVRF, the mutation corpus |
| 5b | **Calibre TVF** (built: `exec/src/tvf.zig`, `exec/src/stubs/tvf.tcl`, `src/dialects/tvf.zig`): a `#!tvf` file runs in the Tcl sandbox against recording `tvf::` stubs; the SVRF it writes goes to the SVRF reader, its rows at the TVF file:line | done: 14 expansions of 13 own decks equal Calibre 2026.1's after whitespace normalisation (verification.md 10), recorded and re-run live when `LAYOUTRACK_CALIBRE_HOST` is set; `read --from svrf F.tvf [--tvfarg S]`, `expand-tvf`; 6 hostile TVF decks refused in under 5 s |
| 6 | **LVS**: connectivity, devices, compare settings for Magic/Netgen, KLayout LVS and SVRF; job/results for Netgen and KLayout LVS | a sky130 inverter passes LVS in Netgen with the native setup and in KLayout with the translated deck, against SpiceRack's netlist |
| 6a | **KLayout LVS** | done: the KLayout reader reads the IHP sg13g2 and gf180mcuD decks whole (verification.md 13): IHP DRC 543 checks, gf180 DRC 574 (944 → 38 and 1060 → 148 error rows, each left one `unsupported` or a rule that needs it), IHP LVS 121 connects and 19 devices, gf180 LVS 102 connects and 92 devices; `with_bbox_*`, `with_angle(.., absolute)`, `select { }` and `projecting` lowered. Translated sky130 decks pass 11 cells against native Magic + Netgen, and IHP and gf180 round trips pass 5 cells each, each cut mutant rejected. Open: `interacting`/`covering` count ranges (47 rows), `nets`, `with_length(.., both)` |
| 6b-1 | **Magic substrate, Netgen writer proofs** | done: sky130A has one global connect to `well`. All 576 Netgen settings round-trip. Both setups agree on the 11-cell `[::40]` slice (9 clean, 2 without a verdict) and the one-based sample, pass `inv_1` and reject its deleted-contact mutant (verification.md §15). |
| 6b-2 | **SVRF LVS** | done (`src/dialects/svrf_lvs.zig`, `python/test_lvs_svrf.py`, `tools/measure/fp45_inv.{py,sp}`, verification.md 14): FreePDK45 `calibreLVS.rul` reads whole (18 connects, 10 labels, 3 supply names, 8 devices with their `W L AS AD PS PD` measures, 16 tolerances, reductions, `require_pins`; no `deferred` row) and writes back to the same canonical rules. `("calibre", "lvs")` job with a wrapper and a parsed report. The FreePDK45 inverter is `CORRECT` and its deleted-contact mutant `INCORRECT` on Calibre with the original deck and the rewrite. sky130 `inv_1` from Magic connects and devices plus Netgen settings is `CORRECT` and its mutant `INCORRECT`, as in native Netgen. New canonical `ConnectKind.supply`. |
| 7 | **ERC** | **done** for KLayout (verification.md 17); SVRF ERC statements and Calibre PERC are phase 7b (`tap_distance` is written for KLayout and SVRF; `esd_path`, `domain_crossing` and `antenna` for KLayout, verification.md 17 and 19; Magic's antenna lines are not read, verification.md 19). Built: twelve checks (`label_short`, `label_open`, `label_off_shape`, `floating`, `floating_gate`, `floating_well`, `well_tie`, `bulk`, `soft_connect`, `path_to`, `supply_short`, `overvoltage`) as Ruby templates (`src/dialects/klayout_erc.rb`, `klayout_erc.zig`) in the LVS script, markers by rule id with label, point or region anchors; `net_class` and `device_ratings` rows in the rules JSON and in the sky130A, gf180mcuD and ihp-sg13g2 manifests (`Pdk.nets`, `Pdk.device_ratings`); `("klayout", "erc")` job, anchored markers, `compare` by rule and anchor. Measured: 11 fault/twin fixtures each flagged by its checks (twins clean), 40 sky130_fd_sc_hd cells, every one with one `floating_well` (the library keeps taps in separate cells); Calibre run not done |
| 8 | **Value sources and side formats**: LEF, IHP JSON, fp45 rules, density, `layermap` writer | `table()` for IHP and FreePDK45 matches their published values. **Done** (density left for later: deferred rows): `src/dialects/{lef,lef_write,ihp_json,fp45_rules,layermap}.zig`, `python/test_sources.py`, `tools/measure/value_crosscheck.sh`, verification.md 12. Tech LEFs of sky130, IHP, gf180, FreePDK45 read with no unknown statement; sky130 and IHP round-trip structurally equal and byte-stable; Magic → LEF keeps met1's width, spacing table, area. IHP's 377 values and FreePDK45's 40 rows exact. New canonical: ops `named` (a layer with no GDS number), `named_value` (a value with no stated kind); keys `wide_width_max`, `eol_width`, `eol_within`, `same_net`. `layoutrack write --to lef\|layermap [--format lyp\|map]` |
| 9 | **PEX**: Magic `extract` ↔ ITF ↔ xRC, values only; stack to coefficients needs a field solver and stays `unsupported` | coefficients round-trip; a sky130 RC extraction from Magic is unchanged with the translated values |
| P | **PDK registry** | done: Python discovery, layer and role maps, sourced rule queries and installed-PDK acceptance tests for SKY130A, GF180MCU-D and IHP SG13G2 |

Phases 1–3 make the first useful release: sky130 Magic to KLayout, audited.
The geometric part of ERC (`tap_distance`, floating shapes) needs nothing
from phase 6 and can come with phase 2. The net and device checks need
phase 6's connectivity and devices.

## 9. Calibre: how the SVRF dialect is built and checked

Decided:

- **The SVRF reader and writer (with TVF and, later, PERC) live in this
  repo**, like every other dialect.
- **Nothing in the repo cites or attributes anything to vendor
  documentation.** No references, no "the manual says". The dialect's
  behaviour is stated as LayoutRack's own specification, in the dialect
  table and in `docs/verification.md`, and is backed by measurement.
- **Evidence is measurement.** Calibre 2026.1 runs on a licensed host, named
  by `LAYOUTRACK_CALIBRE_HOST` and never in this repo. Every SVRF default and
  option LayoutRack relies on has a row in `docs/verification.md`: what
  Calibre flagged on fixtures LayoutRack generates. The public Calibre decks
  (FreePDK45, ASAP7) are the reading corpus.
- **Private material stays private.** Working notes, scratch rule files and
  raw results live in `../LayoutRack-private/`:
  - a sibling of this repo, never inside it;
  - its own `.gitignore` is `*`;
  - **never committed, anywhere.**
- Calibre jobs run through the remote runner (`runs.remote_run`): copy the
  inputs over, run `job.argv` there with the site's setup script, copy the
  outputs back. `job` stays pure data.

## 10. Risks

| risk | effect | handled by |
|---|---|---|
| a semantic default is wrong | translated deck passes a bad layout | defaults cite measured rows (7.1); `permissive` is an error; mutation corpus |
| KLayout decks are mostly Ruby | readers get little | partial reads with line-level errors; writing KLayout matters more than reading it |
| Magic `edge4way` and type semantics | big share of sky130 rules approximated | literal lowering through `cifinput`; edge rules lowered to edges + `extended` + not-interacting, measured on fixtures before claimed exact |
| Calibre access is lost (licence, host) | SVRF translations stop being re-audited | measured rows stay valid for the version measured; new translations are labelled unaudited until rerun |
| a deck runs code in the interpreter | file writes, `exec`, endless loops | sandboxed builds of both interpreters, include resolver, instruction and memory budget (5.1); a hostile-deck test in phase 4 |
| mruby is not CRuby | a deck uses a Ruby feature mruby lacks | an `unknown_construct` with the line, like any untraced call; KLayout decks use little beyond core Ruby |
| symbolic runs of callbacks miss a path | a predicate is translated wrong | decisions are enumerated exhaustively up to the bound, and past it the callback is `opaque`, never partial; each predicate template has fixtures where it must and must not flag |
| floats in Ruby decks | mruby's reader is off by one unit in the last place; `0.1 + 0.2` is not exact | 15-significant-digit rounding (measured exact on all 179 sky130 float literals), grid snap, `inexact` warning, symbolic `dbu` |
| a Magic deck read without its rc | wrong metric, about 1,400 false corner flags on clean cells | the rc is an input of the Magic reader; without it, Manhattan plus a warning |
| wasm has no setjmp | no deck interpreters in a wasm build | that build reports Ruby/Tcl input `unsupported`; native builds unaffected |
| private notes leak into the repo | licence breach | notes live outside the repo with a `*` `.gitignore`; only fixture measurements cross over |
| foundry deck licences | a translated deck may not be redistributable | the tool translates the user's own files; nothing foundry-derived ships in the repo except open-PDK decks |
| ERC net facts are wrong or missing | a check passes because no net was classed as power | a net with no class is an `unknown` marker, never silently a signal; manifests list supplies explicitly |
| ERC written as KLayout Ruby | templates are code, not one-line calls | a fixed template per check, each with its own fixture pair; the templates are the only generated Ruby beyond DSL calls |
| interface churn | Secular breaks | `table()` and `value()` are frozen in phase 1; `Check.expr` is added, never removed |

## 11. Changes to the current scaffold

- `python/layoutrack/__init__.py`:
  - add `Check.expr` and `Rules.value`;
  - `job`/`run`/`results`/`compare` become pure Python;
  - `compare(by=)` default becomes `"rule+region"`;
  - `Marker` gains `anchor` (label set, point, or device region) for ERC;
    `box` stays.
- README:
  - the "integer nm" sentence becomes "exact decimals, nm in `table()`";
  - point the dialect table at this plan.
- PDK manifests (SpiceRack): `layout.rule_id_pattern`;
  `layout.rule_aliases` for native-to-native compare; `layout.nets` (supply
  patterns, kinds, voltages) for ERC.

## 12. Decisions

All decided (2026-11-29):

1. **Geometry conversion stays out.** KLayout and Magic convert geometry; the
   `layermap` writer (phase 8) covers the one piece that belongs here.
2. **Calibre:** SVRF lives in this repo, with no references to vendor
   documentation (section 9).
3. **Targets:** all three open PDKs (sky130A, gf180mcuD, IHP sg13g2) plus
   FreePDK45, through the PDK registry (phase P).
4. **Magic is a write target** (phase 2b). The written tech file keeps the
   base's types and `cifinput`: an operand becomes the set of base types
   `cifinput` reads it from, or a `lrdrc` CIF layer built from such sets; no
   new types or `cifinput` lines are generated, so a GDS layer no type set
   reads exactly (a via cut that `cifinput` grows into contact tiles) stays
   `unsupported`.
5. **ERC:**
   - KLayout templates only for now. The netlist-only checks (floating gate,
     bulk, overvoltage) may move into SpiceRack later.
   - **Calibre PERC is in scope, last (phase 7b), read-only:** declarative
     PERC checks lower to the canonical ERC checks, and are written as
     KLayout templates. Arbitrary Tcl is `opaque`.
6. **A wasm build without deck interpreters is accepted** (section 5.2).
7. **No git repository yet.** CI and releases wait until one is wanted; the
   private notes stay outside the repo either way.

## 13. What phase 0 changed in this plan

| before | measured | now |
|---|---|---|
| Magic's metric is "edge rectangles" | Manhattan from the tech file, Euclidean with the PDK's rc; axis-measured on 45° | rc script is a reader input; new `angled` option; Magic as a target is `permissive` on angled geometry |
| one `shielded` flag would do, defaults unknown | KLayout shields; Calibre and Magic do not | KLayout writer emits `transparent` for those sources |
| `zero_distance` as one option | touching corners, acute tips and flush enclosure each differ on their own | three options: `corner_touch`, `acute`, `zero_enclosure`, plus `outside` |
| Ruby subset parser, Tcl subset parser | tracing reads all of sky130's KLayout deck and Netgen setup; TVF capture matches Calibre's own expansion | traced execution is the design, not an option |
| Jim Tcl or libtcl | libtcl 8.6 builds static with `zig cc`; its safe interpreter refuses `exec` | libtcl 8.6, configure output vendored per target family |
| mruby built by its rake | the amalgamation (two files) builds everywhere but wasm | vendor the amalgamation; wasm has no interpreters |
| shortest round-trip decimal | mruby's reader is one unit off; 15 digits recovers all literals; `1.dbu` is layout-dependent | 15-digit rounding; lengths are `µm + dbu` |
| Netgen queries answered with the device list | the setup branches on the design's cell names | symbolic cell, `regexp` becomes a pattern rule |
| audit compares the two native decks | no semantic disagreement on shared rules; ids mostly differ | coverage and semantic disagreements reported apart; id map from the start |
| Magic to KLayout lowering unknown | a measured KLayout recipe for every sky130 Magic construct, exact except on 45° geometry | phase 2's lowering table is `klayout-recipes.md` |
| Magic's style = all rules | default `drc(fast)` drops the `cif*` rules | style switch with Magic's default; translations name their variant |
| ERC templates assumed possible | `floating_gate` template works; KLayout's soft check covers one case of two | `soft_connect` gets its own template |

## 14. Follow-ups found while building

| item | found by | what to do |
|---|---|---|
| KLayout decks that read data files | 4b: IHP sg13g2 stops at `File.read` + `JSON.parse` of its rule-value JSON; it also needs `Pathname`, `File.expand_path` and its 38 `# %include` lines | done: IHP's deck reads whole (543 checks, 38 `unsupported` rows); was: read-only `File.read` through the include resolver; `JSON.parse` in the host (mruby has no JSON gem); `Pathname`/`File.expand_path` stubs; expand `# %include` before tracing |
| gf180 deck not in the checkout | 4b: `gf180mcu_drc.lydrc` only launches `klayout -b -r ../drc/gf180mcu.drc` through `IO.popen` | done: `gf180mcuD` through volare; its DRC (574 checks) and LVS read; was: get the full gf180mcu PDK (e.g. via volare, `gf180mcuD`), then read the real deck |
| half-dbu lengths | 4b: FreePDK45's `sized(-0.5 * (d - 1.dbu))`, 36 rules | done: the `dbu` term of `ir.Length` is an exact decimal (`0.2-0.5dbu`); the 36 rules read |
| sky130 deck disagreement | 4b: `m3.4` is 65 nm in the KLayout deck (line 583), 25 nm in Magic (line 4497) | check against the foundry rule table; report upstream if it is a PDK bug |
| writers crash on unset options | the builder's `Writing` test: the SVRF writer panicked on an unset `cmp` | never unwrap an option in a writer; `assumed`/`unsupported` rows; a minimal-check test per writer (in progress) |
| Magic `edge4way` to SVRF | 5: 13 of 63 unwritable Magic→SVRF rules | SVRF forms derived from the measured KLayout recipes, measured on Calibre |
| include resolver and symlinks | review of `under()` | done: `under()` compares real paths of the candidate and the roots; a symlink to `/etc/hostname` in a deck's folder is refused (test in `src/root.zig`) |
| TVF reading data files | 5b: `open` for reading is refused (no host read call) | done: the Tcl host's safe child `open`s a file for reading through the include resolver (`gets`, `read`, `eof`, `close`); writing and other channels stay refused (`exec/src/tvf_tests.zig`) |
| per-op option contract | 1b: every option key is accepted on every op; writers unwrap options (SVRF crashed on an unset `cmp`; Magic, KLayout and LEF writers unwrap structural fields such as a `gds` node's `layer`) | done: `schema.required` / `schema.allowed` per op, enforced by the rules-JSON reader, the Python builder and `write.zig` (PLAN 4.2); `opaque` holds source with its `language`, `file` and `line`, so `d.code(text, dialect)` keeps its dialect |
| cut arrays from the export style | S3 | done: the Magic reader emits `<CIF>.implied.size/space/border` from the first cifoutput style too, on the layer of its `calma` pair; sky130 `cut_array` answers for contact, via0..via4 |
| `docs/verification.md` order | sections are appended out of order (10 after 6) | renumber once the current phases land |
| `magic.zig` size | 1: 2,233 lines | split by section (types, cif, drc, extract) |
| translated audit open | 3b: Magic→KLayout on 438 cells × 11 variants: 6,520 semantic rows in 100 classes, worst `li.c2` flagged on 401 of 438 unmutated cells | KLayout writer fixes (phase 2, informed); the gate (`tools/audit_gate.sh`) stays red until each class is fixed or baselined with a cause |
| FreePDK45 deck disagreements | 8: `Poly.6` is 0.05 in `rules.txt:17`, 0.075 in `calibreDRC.rul:96`; `Metal1.4` is an area in one, an enclosure in the other | check against FreePDK45's rule PDF; note in the PDK manifest |
| builder `Deck.code(dialect=)` | 8: `test_builder.py` errors on the `dialect` keyword | done with the `opaque` op: `d.code(text, dialect, *layers)` keeps the dialect through `to_python` |
| rla contract gaps | Secular's `tests/test_layoutrack_contract.py` (3 expected failures) | done: `diff_contact`/`tap_contact`/`poly_contact`, edge rules in `space`, `device="diode"`; Secular's four gap tests now pass. (1) `licon.5b`: new derived roles `diff_contact`, `tap_contact`, `poly_contact` (contact ∧ diff/tap/poly; sky130's Magic types ndc/pdc, nsc/psc, pc), so `space("tap_contact", "ndiff")` = 60 nm, sky130A.tech:4322; (2) `poly.6`: `space(a, b)` also takes `edge_rule` checks whose two sides are the roles (`approximated=True` unless the edge rule is exactly a spacing), so `space("ptap", "gate")` = 300 nm, :4615; (3) `licon.5a/5c` on diode contacts: `device="diode"` selects the diode statements (:4317/:4332) |
| cut arrays: one definition per answer | S3: gf180 has several `squares-grid` lines per cut (by size, over MIM caps); `cut_array` takes the largest of each component, so one answer can mix lines | done: `cut_array` answers from one squares-grid definition; the others are `CutArray.candidates`. answer from the standard cut (the one the cut layer's own CIF layer defines without a MIM/marker condition), the others as `candidates`; a cut layer whose GDS pair is not in the table gets a report row, not silence |
| selector count ranges | S2: `interacting`/`covering` with a count range (47 rows across IHP and gf180) has no canonical key yet, because writers that do not know a key would drop it | done: key `count` (`min..max`, max included, or `min..`) on `interacting`, `inside`, `outside`, `covering`, read from KLayout's `(n)`, `(min, max)` and `(min..max)`; a writer without it reports the key (`write.zig`) |
| reference netlists for Calibre | S1: Calibre needs sky130's `X…fet` subcircuit calls as `M` lines and `.option scale=1e-6` applied; done today by two regexes in `python/test_lvs_svrf.py` | write the reference through SpiceRack in Calibre's SPICE flavour (SpiceRack read-only, from LayoutRack's runs layer), not with regexes |
| PDK query fallback — done | B4: rla must keep no stopgap constants | `query()` falls back, in order, to the PDK's KLayout DRC deck, its tech LEF, then manifest `documented` rows citing the PDK's own published rule table; `Answer.source_kind` says which; primary always wins. sky130: `urpm.1a`, `nwell.6` from the KLayout deck; `varac.5`, `nwell.5`, `licon.15` documented. IHP has no per-diffusion contact roles (one contact layer in its KLayout deck). |
