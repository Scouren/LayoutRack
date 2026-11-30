# TODO: to v0.1.0

State on 2026-11-29: Zig 0.18.0-dev.1151 is the toolchain (done). Read README.md, `docs/pdk.md` and
`docs/dev/PLAN.md` (sections 8, 12 and 14) first.

## Ground rules

- **Builds:** run `-j2`, one build at a time; the machine is small. Pipe large
  searches through `head`.
- **Shells:**
  - Zig and Python: `nix develop "path:$PWD" -c <cmd>`.
  - With Magic, Netgen and KLayout: `nix develop "path:$PWD#check" -c <cmd>`.
- **PDKs:** sky130A and gf180mcuD are under `~/.volare`. IHP sg13g2 is wherever its
  manifest says.
- **ASAP7's open files:** a copy of OpenROAD-flow-scripts' `flow/platforms/asap7` is at
  `/home/omare/Documents/Projects/Research/ResearchBoutros/.claude/worktrees/agent-aedcd09889a869e68/digital/sysreference/build/orfs/ORFS/flow/platforms/asap7`.
  - `drc/asap7.lydrc`
  - `lef/asap7_tech_1x_201209.lef`
  - `KLayout/asap7.lyt` and `KLayout/asap7.lyp`
  - four standard-cell GDS in `gds/`
  - The design-rule manual is `~/pdks/asap7_pdk_r1p7/docs/asap7_drm_201207a.pdf`.
- **Calibre:** runs on `ssh iccad4`, which has a csh login shell, so no `$(...)` in
  remote commands.
  - `LAYOUTRACK_CALIBRE_HOST=iccad4`
  - `LAYOUTRACK_CALIBRE_SETUP=/CMC/scripts/siemens.calibre.2026.1_17.11.aok.csh`
  - If ssh is refused, ask the user to log in (`! ssh iccad4 true`).
  - **Never commit Calibre documentation or quote it.** The SVRF behaviour in this
    repo is our own specification, backed by our own measurements.
- **Releases:** verify from a fresh clone before every push:
  `git clone . /tmp/x && cd /tmp/x && nix develop -c zig build test -j2 && nix develop -c zig build py -j2`.
- **Secular** builds LayoutRack from GitHub HEAD. Tell it (the session secular-b7)
  the commit hash after each push. It pushes its own repo after ours lands.

## Landed on 2026-11-29

- **#12** connectivity by role (`q.connects`), **#10** Magic cell views, **#11** antenna and density
  jobs, **#6** Calibre reference netlists through SpiceRack (`layoutrack.refnet`).
- **ASAP7**: KLayout DRC and LEF only. The translated KLayout deck writes 34 rules and agrees with the
  original on them (four standard-cell GDS, plus a layout with known violations). The rest are
  `unsupported` rows. Still open: the SVRF writer's gaps on the ASAP7 deck (below).
- **Schemify's needs**: `("klayout", "view")`, `("magic", "pex")`, `layoutrack.marks` (lyrdb writers),
  `layoutrack.extract.caps`, `runs.write_result`.
- **#9, values only**: `layoutrack.pex` maps Magic's extract numbers to and from an ITF stack. Open:
  reading xRC rule files, and comparing extraction values against Calibre xRC.

## SVRF writer gaps for ASAP7 (not started; the working-tree edits were dropped, not verified)

- Measured before the work started: `translate --from klayout --to svrf asap7.lydrc` wrote about 60 of
  272 checks. Unsupported rows by operation: `with_angle` 73, `to_region` 52, `rect_filter` 24,
  `enclose` 18, `size` with corner modes or dx/dy 15, `width` 6, `space` 4, `predicate` 3,
  `with_holes` 1.
- `--from lef --to svrf` on the ASAP7 tech LEF: `named` 49, `wide_width` 47 ("not measured on Calibre
  yet"), `wide_width` 46 ("the wide threshold is not a whole number of nm"; probably a writer
  restriction, since SVRF takes um decimals), `min_projection` 7, `max_width` 1.
- A stopped agent had written `ANGLE`, `INTERNAL`/`EXTERNAL`/`ENCLOSURE ... REGION` forms in
  `src/dialects/svrf.zig`; it failed the lint (`expr` too long, two functions with no assertion) and was
  never measured on Calibre, so it was not committed. The patch is not kept; start from the DRM and
  fixtures in `tools/measure/svrf_fixtures.py`, run on KLayout and on iccad4.
- Each new form needs fixtures with a known answer. A form counts only if the markers agree, or it
  carries an `approximated` row with its direction: `conservative` is a warning, `permissive` an error.

## Then (release)

1. **Verify the whole tree** (from a fresh clone, before every push):
   - `zig build test -j2 --summary all` (lint must show 0 errors);
   - `cd exec && zig build test -j2`;
   - `zig build py -j2`;
   - every `python/test_*.py` in the `#check` shell, with `ASAP7_ROOT` set;
   - Secular's contract:
     `cd ../Secular && PYTHONPATH=../LayoutRack/python python3 -B tests/test_layoutrack_contract.py`;
   - the README examples.
2. **`version = "0.1.0"`** in `build.zig.zon` (and wherever the Python package states a version);
   commit.
3. **Tag `v0.1.0` and push the tag.** Check `.github/workflows/release.yaml`. The macOS and Windows
   cross-builds have never run, so fix them and re-tag if they fail. Tell secular-b7.

## Open after v0.1.0 (GitHub issues)

- #1: ERC 7b, and Calibre PERC.
- #2: antenna and density checks across dialects.
- #3: Magic grow-min, bridge and the other constructs with no canonical form.
- #4: SVRF forms for Magic `edge4way`.
- #5: KLayout DSL calls with no canonical form.
- #7: PDK rule discrepancies.
- #8: split `magic.zig` and renumber `docs/verification.md`.
- #9: PEX (xRC reading, Calibre xRC comparison).
- **Not yet an issue: the translated-audit residue.**
  - The Magic-to-KLayout audit on 438 sky130 cells is down to 931 semantic rows,
    from 6,520.
  - Still open: `LU.2`, `LU.3`, `diff/tap.2`, `diff/tap.8`, `diff/tap.11`, `li.3`,
    `li.5`, `li.6` and the mutant-only `li.c2` rows.
  - Run `tools/audit_gate.sh`, classify the residue, and either fix each class or
    baseline it in `tools/audit-baseline.tsv` with its cause.
  - Remaining corner-contact differences in two-set spacing are a documented
    permissive gap.
  - File it as an issue.
- **ASAP7 LVS:** none can be translated. One would come either from ASU's Calibre
  decks, if the user downloads them (the SVRF reader takes them), or from a FinFET
  deck written with the Python `Deck` builder from the DRM.
