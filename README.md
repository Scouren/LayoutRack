# LayoutRack

LayoutRack translates physical-verification rule decks between tools. It reads
a deck written for one tool (a Magic tech file, a KLayout DRC/LVS script, a
Calibre SVRF rule file, a technology LEF, ...) into one canonical rule set, and
writes that rule set for another tool. It also answers rule questions by layer
role ("how wide must metal1 be?") with the file and line that says so.

[![Tests](https://github.com/Scouren/LayoutRack/actions/workflows/test.yaml/badge.svg)](https://github.com/Scouren/LayoutRack/actions/workflows/test.yaml)
[![Docs](https://github.com/Scouren/LayoutRack/actions/workflows/web.yaml/badge.svg)](https://scouren.github.io/LayoutRack/)
[![License: MIT](https://img.shields.io/badge/License-MIT-blue.svg)](LICENSE)

It translates; it does not check layouts itself. It plans the runs of the tools
that do (Magic, KLayout, Netgen, Calibre where licensed), reads their results,
and compares two runs, which is how every translation here is checked. It is to
rule decks what [SPRack](https://github.com/Scouren/SPRack) is to SPICE netlists.

## Quick start

```sh
nix develop                 # Zig and Python, pinned in flake.lock
zig build                   # the command: zig-out/bin/layoutrack
zig build py                # the Python extension: python/layoutrack/_core.abi3.so
nix develop .#check         # adds Magic, Netgen and KLayout, for running decks
```

The examples below use the sky130 PDK as installed by volare or ciel under
`~/.volare` (`$PDK_ROOT`).

## Command line

```console
$ layoutrack table --from magic ~/.volare/sky130A/libs.tech/magic/sky130A.tech
{"met1.1": 140, "met1.2": 140, "poly.1a": 150, "li.1": 170, "met1.6": 83000, ...}

$ layoutrack translate --from magic --to klayout sky130A.tech --switch drc_variant=full -o sky130.drc
$ grep met1.1 sky130.drc
(l954.width(0.14, euclidian, angle_limit(45), transparent)).output("met1.1", "met1.1 : Metal1 width < %d (met1.1)")
```

Lengths are exact (nm, or µm decimals in decks), never floats. Nothing is dropped
in silence: what the target cannot say is a report row on stderr, with the line
and the reason, and the exit status is 1:

```text
error[unsupported]: poly.7: overhang cannot be written for klayout: Magic's overhang is an edge rule against the empty space of a plane, which the canonical rule does not carry. Dialects that can: magic
```

| command | does |
|---|---|
| `read --from D FILE` | the deck as canonical rules (JSON, the `rules` dialect) |
| `table --from D FILE` | `{rule id: value}` |
| `translate --from D --to D FILE [-o OUT]` | the deck for another tool; `--switch NAME=VALUE`, `--stages drc\|lvs\|erc`, `--base TECH` for Magic |
| `write --to D RULES.json` | from canonical JSON; `--to layermap --format lyp\|map` |
| `expand-tvf FILE [--tvfarg S]` | the SVRF a Calibre TVF file generates, run in a sandbox |

Exit status: 0 when nothing was lost, 1 when the report has an error, 2 for a
wrong command line. `layoutrack` with no arguments prints the full usage.

## Python

Put `python/` on `PYTHONPATH` after `zig build py`.

### Rules by layer role, for layout generators

```python
import layoutrack as lr

pdk = lr.pdk("sky130A")              # also "gf180mcuD", "ihp-sg13g2"; root from $PDK_ROOT or ~/.volare
                                     # "asap7": the ORFS platform dir, from $ASAP7_ROOT (KLayout DRC and LEF only)
q = pdk.query()

a = q.width("metal1")
a.nm, a.rule_id, a.line             # (140, 'met1.1', 4424)   a.file is the tech file
q.space("tap_contact", "ndiff").nm  # 60    licon.5b
q.cut_array("via1").size.nm         # 150   (space 170, border 55)
pdk.deck("drc", "klayout")          # '.../libs.tech/klayout/drc/sky130A_mr.drc'
```

Every answer says where it came from (`rule_id`, `file`, `line`, `source_kind`).
A rule no PDK file states is `None`, never a guess. See [docs/pdk.md](docs/pdk.md)
for the roles and queries.

### Reading, writing, translating

```python
rules, report = lr.read_file("magic", pdk.rules_source[1], layer_names=pdk.layer_names())
len(rules.checks)                   # 300
rules.table()["met1.2"]             # 140
rules.value("space", "met1")        # 140

deck, report = lr.write("klayout", rules, stages=("drc",))
for e in report.errors:             # each with the line and why
    print(e)
```

`lr.translate(src, dst, text)` does both at once. A Magic tech file read from a
path also reads its `.magicrc`, where Magic's distance metric lives.

### Checking a translation

```python
a = lr.job("magic",   "drc", pdk.rules_source[1], layout="cell.gds", top="cell", workdir="out/m")
b = lr.job("klayout", "drc", "sky130.drc",        layout="cell.gds", top="cell", workdir="out/k")
lr.run(a); lr.run(b)                # or run a.argv yourself, or lr.remote_run(a, host)
diff = lr.compare(lr.results(a), lr.results(b))
diff.agree, diff.only_a, diff.only_b
```

`job` only plans (an argument list, a working directory, the files it reads and
writes); it never runs anything.

Beyond DRC, LVS and ERC the plans are `("klayout"|"magic", "antenna"|"density")`, `("magic", "pex")` and
`("klayout", "view")`:

```python
pex = lr.job("magic", "pex", pdk.rules_source[1], layout="cell.gds", top="cell", workdir="out/p")  # extra={"conly": True}: ground only
lr.run(pex)
from layoutrack import extract, marks, refnet
extract.caps(open(lr.results(pex).netlist).read())   # {"coupling": n, "ground": n, "coupling_f": F, "ground_f": F}
marks.mark_nets("cell.gds", "cell", ["out"], "probe.lyrdb")   # a box on each label of a net
view = lr.job("klayout", "view", "", layout="cell.gds", top="cell", workdir="out/v",
              extra={"lyp": "k.lyp", "markers": "probe.lyrdb"})    # `klayout -e`; nothing to read back
lr.write_result(lr.results(a), "out/result.json")     # {"clean", "markers", "mismatches", "opens", "stamp"}
refnet.calibre(open("lib.spice").read())              # a reference netlist Calibre reads, through SpiceRack
```

### Writing a deck in Python

```python
d = lr.Deck("demo")
met1 = d.input(68, 20, "met1")
d.width(met1, "0.14", id="m1.w", message="metal1 width")
d.space(met1, "0.14", id="m1.s", metric="euclidean", shielded=False)
print(d.deck("klayout"))
```

`lr.to_python(text, "magic")` (or `python -m layoutrack --from magic FILE`) turns
any deck it reads into such a script.

## Dialects

| dialect | read | write | notes |
|---|---|---|---|
| `magic` | ✓ | ✓ DRC | tech file + its `.magicrc`; writing needs a base tech file |
| `klayout` | ✓ | ✓ DRC, LVS, ERC | read by running the deck's Ruby in a sandbox against recording stubs |
| `svrf` | ✓ | ✓ DRC, LVS | Calibre SVRF; TVF files are run in a sandboxed Tcl |
| `netgen` | ✓ | ✓ | LVS compare settings |
| `lef` | ✓ | ✓ | technology LEF |
| `ihp-json`, `fp45-rules` | ✓ | | rule-value tables |
| `layermap` | | ✓ | KLayout `.lyp`, GDS map |
| `rules` | ✓ | ✓ | LayoutRack's canonical JSON, lossless |

Tested on sky130A, gf180mcuD, IHP sg13g2 and FreePDK45, and on ASAP7 for KLayout DRC and the technology
LEF only (no Magic tech, Netgen setup or open LVS deck exists for it). Not yet: PEX (ITF, xRC),
Calibre PERC, density and antenna checks; ERC is in progress.

## How translations are checked

- **Each tool's behaviour is measured,** not assumed: generated layouts whose right
  answer is known from their geometry run through Magic, KLayout and Calibre
  ([docs/verification.md](docs/verification.md)).
- **Translations are run, not just written:** the original and the translated deck
  flag the same markers on fixtures and on 438 sky130 standard cells in 11 mutated
  forms each (`tools/audit_gate.sh`); every known difference has a recorded cause.
- **An approximation says which way it errs:** `conservative` (the target flags more)
  is a warning, `permissive` (it may miss a violation) is an error.

## Repository

| path | holds |
|---|---|
| `src/` | the Zig core: readers and writers per dialect (`src/dialects/`), the canonical IR |
| `exec/` | the sandboxed mruby and Tcl hosts that read KLayout, Netgen and TVF decks |
| `python/layoutrack/` | the Python package (`pdk.py`, `runs.py`, `builder.py`) |
| `tools/` | fixture generators, measurement and audit scripts |
| `docs/` | the measurements, the PDK API, the design plan ([site](https://scouren.github.io/LayoutRack/)) |

`nix develop -c zig build test` runs the Zig tests and the lint gate; the Python
tests are `python/test_*.py` (`cd python && python3 test_layoutrack.py`). Tests
that need a PDK or a tool skip and say so.

Running Calibre needs a licence; SVRF behaviour here is LayoutRack's own
specification, backed by measurements on Calibre 2026.1.

## License

MIT. See [LICENSE](LICENSE). PDK files are not part of this repository and keep
their own terms.
