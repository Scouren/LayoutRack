"""Plan tool runs as data, run them here or on another host, parse what they
wrote, compare two runs. Standard library only.

    j = job("klayout", "drc", deck, layout="inv.gds", top="inv", workdir="out/kl")
    run(j)                                  # or remote_run(j, "host"), or run j.argv yourself
    r = results(j)                          # Results(clean, markers, mismatches, ...)
    compare(r, results(other)).agree

Supported plans: (klayout, drc), (klayout, lvs), (klayout, erc), (klayout, antenna), (klayout, density), (klayout, view),
(magic, drc), (magic, lvs) = extraction to SPICE, (magic, pex) = RC extraction to SPICE, (magic, antenna), (magic, density), (netgen, lvs), (calibre, drc), (calibre, lvs). A Calibre run needs its licensed host:
remote_run(j, os.environ["LAYOUTRACK_CALIBRE_HOST"], setup=os.environ["LAYOUTRACK_CALIBRE_SETUP"]).
"""
from __future__ import annotations

import json
import math
import os
import re
import shlex
import shutil
import subprocess
import xml.etree.ElementTree as ET
from pathlib import Path
from typing import Any, NamedTuple

__all__ = ["Job", "job", "run", "remote_run", "remote_plan", "Marker", "Results", "results", "Diff", "compare",
           "result_json", "write_result"]

SUPPORTED = (("klayout", "drc"), ("klayout", "lvs"), ("klayout", "erc"), ("klayout", "antenna"),
             ("klayout", "density"), ("klayout", "view"), ("magic", "drc"), ("magic", "lvs"), ("magic", "pex"),
             ("magic", "antenna"), ("magic", "density"), ("netgen", "lvs"), ("calibre", "drc"), ("calibre", "lvs"))
# Calibre: a wrapper rule file names the layout and an ASCII results database, then includes the deck.
CALIBRE_RULES = """// Written by layoutrack.runs.job: the run's settings, then the deck.
LAYOUT PATH "{layout}"
LAYOUT PRIMARY "{top}"
LAYOUT SYSTEM GDSII
DRC RESULTS DATABASE "report.rdb" ASCII
DRC MAXIMUM RESULTS ALL
DRC SUMMARY REPORT "summary.txt"
INCLUDE "{deck}"
"""


# Calibre LVS: the wrapper names layout, source netlist (SPICE) and the report, then includes the
# deck, which must not state those itself (a second LVS REPORT is an error).
CALIBRE_LVS_RULES = """// Written by layoutrack.runs.job: the run's settings, then the deck.
LAYOUT PATH "{layout}"
LAYOUT PRIMARY "{top}"
LAYOUT SYSTEM GDSII
SOURCE PATH "{netlist}"
SOURCE PRIMARY "{source_top}"
SOURCE SYSTEM SPICE
LVS REPORT "lvs.rep"
INCLUDE "{deck}"
"""


class Job(NamedTuple):
    tool: str                     # "magic", "klayout", "netgen", "calibre"
    stage: str                    # "drc", "lvs", ...
    argv: tuple[str, ...]         # the command, an argument list (never a shell string)
    cwd: str                      # working directory, created by `job`
    env: dict[str, str]           # extra environment (Magic drivers read their paths from it)
    inputs: dict[str, str]        # role -> path ("deck", "layout", "netlist", "script")
    outputs: dict[str, str]       # role -> path the tool will write ("report", "json", "netlist", "log")


class Marker(NamedTuple):
    rule: str                     # rule id
    layer: str                    # "" when the tool does not say
    box: tuple[int, int, int, int]  # nm, in the top cell's frame
    message: str = ""
    anchor: Any = None            # ERC: label set, point or device region (section 7.3)


class Results(NamedTuple):
    tool: str
    stage: str
    clean: bool | None            # None when the run failed or the output is unreadable (log says why)
    markers: tuple[Marker, ...]
    mismatches: tuple[str, ...]   # LVS differences, as the tool states them
    netlist: str | None           # extraction: the netlist path
    log: str


class Diff(NamedTuple):
    agree: bool
    only_a: tuple[Marker, ...]
    only_b: tuple[Marker, ...]


# ---------------------------------------------------------------- planning

MAGIC = ["magic", "-dnull", "-noconsole", "-rcfile", "/dev/null", "-T"]
# sky130's .magicrc has hard-coded build paths; what DRC and extraction need from it is below
# (`drc euclidean` from extra; `ext2spice lvs` includes the rc's `ext2spice scale off`).
MAGIC_READ = r"""# The rc's grid (sky130: `scalegrid 1 2` when the tech's lambda denominator is below 2):
# without it Magic reads 5 nm GDS on a 10 nm grid and reports slivers that are not there.
if {$env(LR_GRID) ne ""} {
    lassign $env(LR_GRID) gn gd
    if {[lindex [tech lambda] 1] < $gd} { scalegrid $gn $gd }
}
# PDK cell libraries (extra cell_paths) and the library cells the GDS also defines. A GDS copy
# of such a cell wins over the .mag view unless the .mag is already in memory when `gds read`
# runs with `gds noduplicates true` (measured: addpath alone, `gds readonly true`, and a plain
# `load` before a default read all keep the GDS copy; load + noduplicates keeps the .mag).
foreach p [split $env(LR_CELLPATHS) :] { if {$p ne ""} { addpath $p } }
foreach c $env(LR_PRELOAD) { load $c }
if {$env(LR_PRELOAD) ne ""} { gds noduplicates true }
gds read $env(LR_LAYOUT)"""
MAGIC_DRC = r"""# Written by layoutrack.runs.job: Magic DRC, "why<TAB>llx lly urx ury" in nm, then "#end".
@READ@
load $env(LR_TOP)
# Checked flat: from a hierarchy, `drc listall why` leaves out errors found inside subcells
# that no top-level check area covers (sky130 cells placed 20 um apart lost about a third).
# ponytail: one flat copy; per-cell listing with the instance transforms if full chips need it
flatten $env(LR_TOP)__lr_flat
load $env(LR_TOP)__lr_flat
select top cell
# `drc check` misses a violation on the edge of the box it checks (a too-narrow shape whose
# right edge is the cell's): check past the cell by 1 um.
box grow c 1um
if {$env(LR_STYLE) ne ""} { drc style $env(LR_STYLE) }
if {$env(LR_EUCLID) ne ""} { drc euclidean $env(LR_EUCLID) }
set f [open $env(LR_REPORT) w]
puts $f "#euclidean [drc euclidean]"
drc check
drc catchup
set s [cif scale out]
foreach {why boxes} [drc listall why] {
    foreach b $boxes {
        puts $f "$why\t[expr {[lindex $b 0]*$s*1000}] [expr {[lindex $b 1]*$s*1000}] [expr {[lindex $b 2]*$s*1000}] [expr {[lindex $b 3]*$s*1000}]"
    }
}
puts $f "#end"
close $f
quit -noprompt
"""
MAGIC_EXTRACT = r"""# Written by layoutrack.runs.job: Magic extraction to a SPICE netlist for LVS.
drc off
@READ@
load $env(LR_TOP)
select top cell
extract do local
extract all
ext2spice lvs
ext2spice -o $env(LR_NETLIST)
quit -noprompt
"""
MAGIC_ANTENNA = r"""# Written by layoutrack.runs.job: Magic antennacheck; `feedback save` writes one `box` + message
# per antenna error (Magic internal units, the top cell's frame), then "#end".
drc off
@READ@
load $env(LR_TOP)
select top cell
extract do local
extract all
antennacheck
feedback save $env(LR_REPORT)
set f [open $env(LR_REPORT) a]
puts $f "#unit_nm [expr {[cif scale out]*1000}]"
puts $f "#end"
close $f
quit -noprompt
"""
# Density: `cif list cover` measures the whole cell, so each LR_STEP um tile is flattened into
# its own cell first (the PDK's check_density.py does the same). One line per tile and layer:
# "name<TAB>tile llx lly urx ury (nm, the top cell's frame)<TAB>covered area (um^2)".
MAGIC_DENSITY = r"""# Written by layoutrack.runs.job: Magic density per tile.
drc off
@READ@
load $env(LR_TOP)
select top cell
expand
set s [cif scale out]
set fb [box values]
cif ostyle $env(LR_STYLE)
set step $env(LR_STEP)
set x0 [expr {[lindex $fb 0]*$s}]; set y0 [expr {[lindex $fb 1]*$s}]
set x1 [expr {[lindex $fb 2]*$s}]; set y1 [expr {[lindex $fb 3]*$s}]
set f [open $env(LR_REPORT) w]
for {set y $y0} {$y < $y1} {set y [expr {$y+$step}]} {
    for {set x $x0} {$x < $x1} {set x [expr {$x+$step}]} {
        set xe [expr {min($x+$step,$x1)}]; set ye [expr {min($y+$step,$y1)}]
        load $env(LR_TOP)
        box values ${x}um ${y}um ${xe}um ${ye}um
        flatten -dobbox -nolabels lr_tile
        load lr_tile
        select top cell
        set tb [box values]
        set area [expr {([lindex $tb 2]-[lindex $tb 0])*([lindex $tb 3]-[lindex $tb 1])*$s*$s}]
        foreach {name layer} $env(LR_LAYERS) {
            if {[catch {cif list cover $layer} c]} { set c 0 }
            puts $f "$name\t[expr {round($x*1000)}] [expr {round($y*1000)}] [expr {round($xe*1000)}] [expr {round($ye*1000)}]\t[expr {$c*$area}]"
        }
        cellname delete lr_tile
    }
}
puts $f "#end"
close $f
quit -noprompt
"""
MAGIC_PEX = r"""# Written by layoutrack.runs.job: Magic extraction with resistance and coupling capacitance
# (LR_CONLY empty), or capacitance to ground only (LR_CONLY=1), to a SPICE netlist.
drc off
@READ@
load $env(LR_TOP)
select top cell
port makeall
if {$env(LR_CONLY) ne ""} {
    extract no coupling
    extract all
} else {
    extract do resistance
    extract all
    ext2sim labels on
    ext2sim
    extresist tolerance 10
    extresist all
}
ext2spice lvs
ext2spice cthresh 0
if {$env(LR_CONLY) eq ""} { ext2spice extresist on }
ext2spice -o $env(LR_NETLIST)
quit -noprompt
"""


def job(tool: str, stage: str, deck: str, *, layout: str, top: str, workdir: str,
        netlist: str | None = None, extra: dict | None = None) -> Job:
    """Plan one tool run: creates `workdir`, writes any driver script there, returns
    the command. Runs nothing. For ("netgen", "lvs"), `layout` is the extracted
    netlist, `netlist` the reference and `deck` the setup Tcl. `extra`: KLayout
    `-rd` keys; Magic {"euclidean": True/False, "style": "drc(full)"}: euclidean defaults to the
    rc beside the tech file (`<stem>.magicrc`, `drc euclidean on|off`) (Magic's own default
    style is the tech's first, sky130's `drc(fast)`, which skips the `cif*` rules); Netgen {"layout_cell", "netlist_cell"}.
    Magic `cell_paths` (Pdk.magic_cell_paths): library directories added with `addpath` before `gds read`; a
    cell the GDS also defines and a `.mag` there has is read from the `.mag` (see MAGIC_READ for the
    measurement). `antenna`: KLayout runs the PDK's antenna deck (`Pdk.deck("antenna", "klayout")`, gf180;
    sky130 ships none), Magic `antennacheck` after extraction, `deck` the tech file. `density`: KLayout the PDK's
    density deck (gf180), Magic extra={"density": Pdk.magic_density}: `cif list cover` on step_um tiles,
    judged in window_um windows of layout (a layout smaller than a window is one window).
    Magic `pex` {"conly": True}: extraction with resistance and coupling capacitance to a SPICE netlist
    (`layoutrack.extract.caps` reads its capacitors), or capacitance to ground only: the reference an RC
    extraction's coupling is judged against. KLayout `view` {"lyp": layer properties file, "markers": a `.lyrdb`
    (`layoutrack.marks`)}: the viewer's command, `deck` ignored.
    Calibre: deck and layout are copied into `workdir` (so the wrapper `rules.svrf` names
    them the same here and on a remote host); the run is `calibre -drc -hier rules.svrf`."""
    if (tool, stage) not in SUPPORTED:
        raise ValueError(f"no plan for ({tool!r}, {stage!r}); supported: {SUPPORTED}")
    extra = dict(extra or {})
    cwd = os.path.abspath(workdir)
    os.makedirs(cwd, exist_ok=True)
    deck, layout = os.path.abspath(deck), os.path.abspath(layout)
    w = lambda name: os.path.join(cwd, name)  # noqa: E731
    inputs = {"deck": deck, "layout": layout}
    env: dict[str, str] = {}

    if (tool, stage) == ("klayout", "view"):  # a viewer: no outputs, nothing to read back
        keys = ("lyp", "markers")
        if set(extra) - set(keys):
            raise ValueError(f"klayout view: unknown extra {sorted(set(extra) - set(keys))}; known: lyp, markers")
        inputs = {"layout": layout} | {k: os.path.abspath(extra[k]) for k in keys if extra.get(k)}
        argv = ["klayout", "-e", layout] + [a for flag, k in (("-l", "lyp"), ("-m", "markers"))
                                              if k in inputs for a in (flag, inputs[k])]
        return Job(tool, stage, tuple(argv), cwd, env, inputs, {})
    if tool == "klayout":
        outputs = {"report": w("report.lvsdb" if stage == "lvs" else "report.lyrdb"), "log": w("log.txt")}
        rd = {"input": layout, "top_cell": top}
        if stage == "lvs":
            if netlist is None:
                raise ValueError("klayout lvs needs netlist= (the reference)")
            inputs["netlist"] = rd["schematic"] = os.path.abspath(netlist)
        if stage == "erc":  # the LVS deck with ERC checks: markers in report.lyrdb, no reference netlist
            rd["erc_report"] = outputs["report"]
            rd["report"] = w("report.lvsdb")
        else:
            rd["report"] = outputs["report"]
        if stage in ("antenna", "density"):
            rd["topcell"] = top  # gf180's decks read $topcell
        rd.update(extra)
        argv = ["klayout", "-b", "-r", deck] + [a for k, v in rd.items() for a in ("-rd", f"{k}={v}")]
    elif tool == "calibre":
        lvs = stage == "lvs"
        source_top = extra.pop("source_top", top) if lvs else top
        if extra:
            raise ValueError(f"calibre: unknown extra {sorted(extra)}; known: " + ("source_top" if lvs else "none"))
        if lvs and netlist is None:
            raise ValueError("calibre lvs needs netlist= (the SPICE source)")
        copies = {"deck": w("deck-" + os.path.basename(deck)), "layout": w("layout-" + os.path.basename(layout))}
        if lvs:
            inputs["netlist"] = os.path.abspath(netlist)
            copies["netlist"] = w("source-" + os.path.basename(netlist))
        for role, dst in copies.items():
            if os.path.abspath(inputs[role]) != dst:
                shutil.copyfile(inputs[role], dst)
        inputs = {**copies, "rules": w("rules.svrf")}
        base = {k: os.path.basename(v) for k, v in copies.items()}
        text = (CALIBRE_LVS_RULES.format(layout=base["layout"], top=top, netlist=base["netlist"],
                                         source_top=source_top, deck=base["deck"]) if lvs else
                CALIBRE_RULES.format(layout=base["layout"], top=top, deck=base["deck"]))
        Path(inputs["rules"]).write_text(text)
        outputs = ({"report": w("lvs.rep"), "netlist": w("lvs.rep.sp"), "log": w("log.txt")} if lvs else
                   {"report": w("report.rdb"), "summary": w("summary.txt"), "log": w("log.txt")})
        argv = ["calibre", "-lvs" if lvs else "-drc", "-hier", "rules.svrf"]
    elif tool == "magic":
        euclid, style = extra.pop("euclidean", None), extra.pop("style", "")
        paths = [os.path.abspath(p) for p in extra.pop("cell_paths", ())]
        density = extra.pop("density", None) if stage == "density" else None
        conly = bool(extra.pop("conly", False)) if stage == "pex" else False
        if euclid is None and stage == "drc":
            euclid = _rc_euclidean(deck)
        if stage == "density" and density is None:
            raise ValueError("magic density needs extra={'density': pdk.magic_density} (style, step_um, window_um, layers)")
        if extra:
            raise ValueError(f"magic: unknown extra {sorted(extra)}; known: euclidean, style, cell_paths"
                             + (", density" if stage == "density" else ", conly" if stage == "pex" else ""))
        inputs["script"] = w("driver.tcl")
        env = {"LR_LAYOUT": layout, "LR_TOP": top, "LR_GRID": _rc_grid(deck), "LR_CELLPATHS": ":".join(paths),
               "LR_PRELOAD": " ".join(_library_cells(layout, paths, top))}
        if stage in ("drc", "antenna", "density"):
            outputs = {"report": w("report.txt"), "log": w("log.txt")}
            env["LR_REPORT"] = outputs["report"]
        if stage == "drc":
            env |= {"LR_EUCLID": {True: "on", False: "off", None: ""}.get(euclid, euclid), "LR_STYLE": style}
            script = MAGIC_DRC
        elif stage == "antenna":
            script = MAGIC_ANTENNA
        elif stage == "density":
            inputs["config"] = w("density.json")
            Path(inputs["config"]).write_text(json.dumps(density))
            env |= {"LR_STYLE": density["style"], "LR_STEP": str(density["step_um"]),
                    "LR_LAYERS": " ".join(f"{n} {v[0]}" for n, v in density["layers"].items())}
            script = MAGIC_DENSITY
        elif stage == "pex":
            outputs = {"netlist": w(top + (".conly" if conly else ".pex") + ".spice"), "log": w("log.txt")}
            env |= {"LR_NETLIST": outputs["netlist"], "LR_CONLY": "1" if conly else ""}
            script = MAGIC_PEX
        else:
            outputs = {"netlist": w(top + ".spice"), "log": w("log.txt")}
            env["LR_NETLIST"] = outputs["netlist"]
            script = MAGIC_EXTRACT
        Path(inputs["script"]).write_text(script.replace("@READ@", MAGIC_READ))
        argv = MAGIC + [deck, inputs["script"]]
    else:  # netgen lvs
        if netlist is None:
            raise ValueError("netgen lvs needs netlist= (the reference)")
        a, b = extra.pop("layout_cell", top), extra.pop("netlist_cell", top)
        if extra:
            raise ValueError(f"netgen: unknown extra {sorted(extra)}; known: layout_cell, netlist_cell")
        inputs["netlist"] = netlist = os.path.abspath(netlist)
        outputs = {"report": w("lvs.out"), "json": w("lvs.json"), "log": w("log.txt")}  # -json: report root + .json
        argv = ["netgen", "-batch", "lvs", f"{layout} {a}", f"{netlist} {b}", deck, outputs["report"], "-json"]

    for p in outputs.values():  # results() must describe this run, not an older one
        if os.path.exists(p):
            os.remove(p)
    return Job(tool, stage, tuple(argv), cwd, env, inputs, outputs)


def _gds_cells(path: str) -> list[str]:
    """Structure names of a GDS stream (STRNAME records), without reading the geometry."""
    names = []
    with open(path, "rb") as f:
        while len(h := f.read(4)) == 4:
            n, kind = int.from_bytes(h[:2], "big"), h[2]
            body = f.read(n - 4)
            if kind == 6:
                names.append(body.rstrip(b"\0").decode("ascii", "replace"))
            elif kind == 4:  # ENDLIB
                break
    return names


def _library_cells(layout: str, paths: list[str], top: str) -> list[str]:
    """Cells the GDS defines that also have a .mag view in `paths`, except the top."""
    if not paths:
        return []
    have = {Path(m).stem for d in paths if os.path.isdir(d) for m in Path(d).glob("*.mag")}
    return sorted((have & set(_gds_cells(layout))) - {top})


def _rc_grid(tech: str) -> str:
    """The `scalegrid N D` of the rc script beside a tech file, as "N D" ("" if none), read
    lexically like `_rc_euclidean`; the driver applies it under the rc's own guard."""
    rc = os.path.join(os.path.dirname(tech), Path(tech).stem + ".magicrc")
    try:
        text = Path(rc).read_text(errors="replace")
    except OSError:
        return ""
    found = ""
    for line in text.splitlines():
        w = line.split()
        if len(w) >= 3 and w[0] == "scalegrid" and w[1].isdigit() and w[2].isdigit():
            found = f"{w[1]} {w[2]}"
    return found


def _rc_euclidean(tech: str) -> bool | None:
    """`drc euclidean on|off` from the rc script beside a tech file (`<stem>.magicrc`),
    read lexically as the Magic reader does: the first three words of a line, last one wins."""
    rc = os.path.join(os.path.dirname(tech), Path(tech).stem + ".magicrc")
    found = None
    try:
        text = Path(rc).read_text(errors="replace")
    except OSError:
        return None
    for line in text.splitlines():
        w = line.split()
        if w[:2] == ["drc", "euclidean"] and len(w) >= 3 and w[2] in ("on", "off"):
            found = w[2] == "on"
    return found


# ----------------------------------------------------------------- running

def _write_log(j: Job, p: subprocess.CompletedProcess) -> None:
    if "log" in j.outputs:
        with open(j.outputs["log"], "w") as f:
            f.write(f"{p.stdout or ''}{p.stderr or ''}\n#exit {p.returncode}\n")


def run(j: Job, *, timeout: float | None = None) -> subprocess.CompletedProcess:
    """Run the planned command here. Also writes stdout+stderr and the exit status
    to outputs["log"], which `results` reads."""
    p = subprocess.run(list(j.argv), cwd=j.cwd, env={**os.environ, **j.env},
                       capture_output=True, text=True, timeout=timeout)
    _write_log(j, p)
    return p


def remote_plan(j: Job, rdir: str, setup: str | None = None):
    """Pure: (puts, command, gets) to run `j` in remote dir `rdir`. puts/gets are
    (local, remote) pairs; command is the remote `bash -c` line, every local
    input and output path in argv and env rewritten to its remote copy."""
    def remote(p: str, role: str) -> str:
        rel = os.path.relpath(p, j.cwd)
        return f"{rdir}/{rel}" if rel.split(os.sep)[0] != ".." else f"{rdir}/{role}-{os.path.basename(p)}"

    puts = [(p, remote(p, "in-" + r)) for r, p in j.inputs.items()]
    gets = [(p, remote(p, "out-" + r)) for r, p in j.outputs.items() if r != "log"]  # the log is ssh's output
    where = dict(puts + gets)
    # ponytail: plain substring match, longest path first; a local path that is a prefix of an unrelated argument is rewritten too
    pat = re.compile("|".join(re.escape(p) for p in sorted(where, key=len, reverse=True)))
    sub = lambda s: pat.sub(lambda m: where[m.group()], s)  # noqa: E731
    cmd = " ".join(shlex.quote(a) for a in ["env", *(f"{k}={sub(v)}" for k, v in j.env.items()), *map(sub, j.argv)])
    if setup and setup.endswith(".csh"):  # a csh setup script: source it in tcsh, run there
        cmd = f"cd {shlex.quote(rdir)} && tcsh -c " + shlex.quote(f"source {shlex.quote(setup)} >& /dev/null; {cmd}")
    else:
        cmd = f"cd {shlex.quote(rdir)} && " + (f". {shlex.quote(setup)} && " if setup else "") + cmd
    return puts, cmd, gets


def remote_run(j: Job, host: str, *, setup: str | None = None, timeout: float | None = None) -> subprocess.CompletedProcess:
    """Run `j` on `host` over ssh: copy the inputs to a fresh remote temp dir, run there
    (after sourcing the remote shell script `setup`), copy the outputs back, delete the dir.
    Commands go through `bash -c` so a csh login shell does not matter."""
    ssh = ["ssh", "-o", "BatchMode=yes", host]
    sh = lambda c, **kw: subprocess.run(ssh + ["bash -c " + shlex.quote(c)], capture_output=True, text=True, **kw)  # noqa: E731
    rdir = subprocess.run(ssh + ["mktemp -d /tmp/layoutrack.XXXXXX"], capture_output=True, text=True, check=True).stdout.strip()
    try:
        puts, cmd, gets = remote_plan(j, rdir, setup)
        dirs = {os.path.dirname(r) for _, r in puts + gets} - {rdir}
        if dirs:
            sh("mkdir -p " + " ".join(map(shlex.quote, sorted(dirs))), check=True)
        for local, r in puts:
            subprocess.run(["scp", "-q", "-o", "BatchMode=yes", local, f"{host}:{r}"], check=True)
        p = sh(cmd, timeout=timeout)
        for local, r in gets:  # a missing output is for results() to report
            subprocess.run(["scp", "-q", "-o", "BatchMode=yes", f"{host}:{r}", local], capture_output=True)
    finally:
        sh("rm -rf " + shlex.quote(rdir))
    _write_log(j, p)
    return p


# ----------------------------------------------------------------- results

NUM = re.compile(r"-?\d+(?:\.\d+)?(?:e-?\d+)?")


def _bbox(xy: list[float]) -> tuple[int, int, int, int]:
    xs, ys = xy[0::2], xy[1::2]
    return round(min(xs)), round(min(ys)), round(max(xs)), round(max(ys))


TRANS = re.compile(r"([rm])(\S+)\s+\*(\S+)\s+(\S+),(\S+)")  # KLayout DCplxTrans text: "r90 *1 20,3"


def _trans(text: str):
    """A DCplxTrans string as a function on µm points: mirror at x (m), rotate, magnify, shift.
    "m<a>" is the mirror axis angle, i.e. a rotation by 2a after the mirror."""
    kind, a, mag, dx, dy = TRANS.match(text.strip()).groups()
    a = math.radians(float(a) * (2 if kind == "m" else 1))
    c, s, mag, dx, dy = math.cos(a), math.sin(a), float(mag), float(dx), float(dy)
    return lambda x, y: (mag * (c * x - s * (-y if kind == "m" else y)) + dx,
                         mag * (s * x + c * (-y if kind == "m" else y)) + dy)


def _klayout(path: str) -> list[Marker]:
    """Markers of a .lyrdb in the top cell's frame. Deep-mode reports put an item in the
    cell it was found in; the cell's references (to the top, or through parents) place it,
    once per reference."""
    root = ET.parse(path).getroot()
    about = {c.findtext("name"): c.findtext("description") or "" for c in root.iter("category")}
    top = root.findtext("top-cell")
    refs = {}
    for c in root.findall("cells/cell"):
        name, variant = c.findtext("name"), c.findtext("variant") or ""
        refs[f"{name}:{variant}" if variant else name] = [(r.findtext("parent"), _trans(r.findtext("trans")))
                                                          for r in c.iter("ref")]

    def frames(cell, depth=0):  # functions taking cell coordinates to the top's
        if cell == top or not refs.get(cell) or depth > 64:
            return [lambda x, y: (x, y)]
        return [lambda x, y, f=f, t=t: f(*t(x, y)) for parent, t in refs[cell] for f in frames(parent, depth + 1)]

    out = []
    for item in root.iter("item"):
        rule = item.findtext("category").strip("'")
        values = [v.text or "" for v in item.iter("value")]
        # ERC markers carry a text value `anchor:labels=A|B`, `anchor:point=x,y` or `anchor:region=l,b,r,t`
        anchor = next((_anchor(t) for t in values if "anchor:" in t), None)
        # named values (`[#ratio] float: 240`, an antenna marker's numbers) are not geometry
        geometry = [t for t in values if "anchor:" not in t and not t.startswith("[#")]
        xy = [float(v) for v in NUM.findall(" ".join(geometry))]
        for f in frames(item.findtext("cell") or top):
            pts = [f(x, y) for x, y in zip(xy[0::2], xy[1::2])]
            box = _bbox([v * 1000 for p in pts for v in p]) if pts else (0, 0, 0, 0)
            out.append(Marker(rule, "", box, about.get(rule, ""), anchor))
    return out


def _anchor(text: str):
    """("labels", ("A", "B")), ("point", (x, y)) or ("region", (l, b, r, t)), nm; PLAN 7.3."""
    kind, _, body = text.split("anchor:", 1)[1].strip("' \n").partition("=")
    if kind == "labels":
        return kind, tuple(sorted(body.split("|")))
    return kind, tuple(int(v) for v in body.split(","))


def _magic(path: str) -> list[Marker]:
    lines = Path(path).read_text().splitlines()
    if "#end" not in lines:
        raise ValueError("Magic's marker dump has no #end: the driver did not finish")
    seen, out = set(), []
    for line in lines:
        if line.startswith("#"):
            continue
        why, box = line.split("\t")
        m = re.search(r"\(([^()]*)\)\s*$", why)
        rule, b = (m.group(1) if m else why), tuple(round(float(v)) for v in box.split())
        if (rule, b) not in seen:  # Magic lists a box once per tile it touches
            seen.add((rule, b))
            out.append(Marker(rule, "", b, why))
    return out


def _magic_antenna(path: str) -> list[Marker]:
    """`feedback save` output: `box llx lly urx ury` (Magic internal units, 5 nm in sky130) then
    `feedback add "message" colour`, then `#unit_nm`. The rule is "antenna.<plane>" from "Antenna error at plane <plane>"."""
    text = Path(path).read_text()
    if "#end" not in text:
        raise ValueError("Magic's antenna dump has no #end: the driver did not finish")
    unit = float(re.search(r"^#unit_nm (\S+)", text, re.M)[1])
    out = []
    for m in re.finditer(r'^box (-?\d+) (-?\d+) (-?\d+) (-?\d+)\nfeedback add "([^"]*)"', text, re.M):
        msg = m[5].strip()
        plane = re.search(r"plane (\S+)", msg)
        out.append(Marker("antenna." + plane[1] if plane else "antenna", "", tuple(round(int(v) * unit) for v in m.groups()[:4]), msg))
    return out


def _density(config: str, path: str) -> list[Marker]:
    """Windows of `window_um` made of whole `step_um` tiles, slid one tile at a time; one marker per
    window and layer outside [min, max], its density in the message. A layout smaller than a
    window is one window."""
    cfg = json.loads(Path(config).read_text())
    lines = Path(path).read_text().splitlines()
    if "#end" not in lines:
        raise ValueError("Magic's density dump has no #end: the driver did not finish")
    tiles: dict[str, dict] = {}
    for ln in lines:
        if ln.startswith("#"):
            continue
        name, box, cov = ln.split("\t")
        x0, y0, x1, y1 = map(int, box.split())
        tiles.setdefault(name, {})[(x0, y0)] = ((x0, y0, x1, y1), float(cov))
    out = []
    n = max(1, round(cfg["window_um"] / cfg["step_um"]))
    for name, (_, lo, hi) in cfg["layers"].items():
        t = tiles.get(name, {})
        xs, ys = sorted({k[0] for k in t}), sorted({k[1] for k in t})
        for i in range(max(1, len(xs) - n + 1)):
            for j in range(max(1, len(ys) - n + 1)):
                win = [t[(x, y)] for x in xs[i:i + n] for y in ys[j:j + n] if (x, y) in t]
                if not win:
                    continue
                area = sum((b[2] - b[0]) * (b[3] - b[1]) for b, _ in win) / 1e6  # nm^2 -> um^2
                d = sum(c for _, c in win) / area
                if d < lo - 1e-9 or d > hi + 1e-9:
                    box = (min(b[0] for b, _ in win), min(b[1] for b, _ in win),
                           max(b[2] for b, _ in win), max(b[3] for b, _ in win))
                    out.append(Marker(f"{name}.density.{'min' if d < lo else 'max'}", "", box,
                                      f"{name} density {d:.4f} outside [{lo}, {hi}] in its window"))
    return out


def _calibre(path: str) -> list[Marker]:
    lines = Path(path).read_text().splitlines()
    nm = 1000 / float(lines[0].split()[1])  # line 0: "top <precision>" (database units per um)
    out, i = [], 1
    while i < len(lines):
        rule = lines[i].strip()
        counts = lines[i + 1].split()  # results, original results, comment lines
        i += 2 + int(counts[2])
        for _ in range(int(counts[0])):
            n = int(lines[i].split()[2])
            pts = [float(v) * nm for ln in lines[i + 1:i + 1 + n] for v in ln.split()]
            i += 1 + n
            out.append(Marker(rule, "", _bbox(pts)))
        # ponytail: p/e records only, no per-result property lines; holds for the phase 0 fixtures
    return out


def _netgen_clean(circuits: list) -> bool:
    for c in circuits:
        if "name" not in c:  # black-box pin entries
            continue
        if c.get("badnets") or c.get("badelements") or c.get("properties"):
            return False
        if sorted(c["devices"][0]) != sorted(c["devices"][1]) or c["nets"][0] != c["nets"][1]:
            return False
        if "pins" in c and c["pins"][0] != c["pins"][1]:
            return False
    return True


def _calibre_lvs(path: str) -> tuple[bool, list[str]]:
    """The verdict box and the discrepancy rows of a Calibre LVS report."""
    text = Path(path).read_text(errors="replace")
    box = re.search(r"OVERALL COMPARISON RESULTS.*?#\s+(CORRECT|INCORRECT|NOT COMPARED)\s+#", text, re.S)
    if not box:
        raise ValueError("Calibre report has no verdict")
    if box.group(1) == "CORRECT":
        return True, []
    found = [" ".join(re.sub(r"\s*\(see below\)", "", m).split()) for m in re.findall(r"^\s*Error:\s*(.+)$", text, re.M)]
    for section in re.findall(r"DISC#(.*?)INFORMATION AND WARNINGS", text, re.S):  # discrepancy rows + property lines
        found += [" ".join((a or b).split()) for a, b in re.findall(r"^ +(?:\d+ {2,}(\S.*)|(\w+: \S.*))$", section, re.M)]
    return False, list(dict.fromkeys(found)) or [box.group(1)]


MISMATCH = re.compile(r"(?i)mismatch|no matching|no pin|disconnected|do not match|errors|fail")


def _lvsdb(path: str) -> tuple[bool, list[str]]:
    """Read the circuit and object pairs in KLayout's final cross-reference section."""
    data = Path(path).read_text()
    section = re.search(r"^(?:Z|xref)\s*\(", data, re.M)
    if not data.startswith("#%lvsdb-klayout") or not section:
        raise ValueError("KLayout report has no comparison")
    # Quoted names can contain whitespace and parentheses. Skip the layout geometry
    # and schematic sections (both can also contain X records).
    tokens = re.finditer(r"""'(?:\\.|[^'\\])*'|"(?:\\.|[^"\\])*"|[A-Za-z_]+\s*\(|\(\s*\)|[()]|[^\s()'"]+""",
                         data[section.start():])
    stack = []
    differences = []
    circuits = 0
    pair_names = {"X", "circuit", "N", "net", "P", "pin", "D", "device", "S", "subcircuit"}
    for token in tokens:
        word = token.group()
        if word.endswith("(") and len(word) > 1:
            stack.append([word[:-1].strip()])
        elif word == ")" and stack:
            record = stack.pop()
            if (record[0] in ("B", "description") and stack
                    and stack[-1][:2] in (["M", "E"], ["entry", "error"])):
                differences.append(" ".join(record[1:]))
            if record[0] not in pair_names:
                continue
            if len(record) < 4:
                raise ValueError(f"incomplete LVS record {record}")
            if record[0] in ("X", "circuit"):
                circuits += 1
            if record[3] not in ("1", "4", "match", "match_with_warning"):
                parent = next((r[1] for r in stack if r[0] in ("X", "circuit")), "")
                differences.append(" ".join(filter(None, [parent, *record])))
        elif stack and word not in ("(", ")"):
            stack[-1].append(word)
        else:
            raise ValueError("unexpected token in LVS comparison")
    if stack or not circuits:
        raise ValueError("incomplete or empty KLayout comparison")
    return not differences, differences


def _klayout_lvs(path: str, log: str) -> tuple[bool, list[str]]:
    verdicts = re.findall(r"\bNetlists (match|don't match|do not match)\b", log, re.I)
    try:
        clean, details = _lvsdb(path)
    except FileNotFoundError:
        if not verdicts:
            raise
        clean, details = True, []
    if verdicts and verdicts[-1].lower() != "match":
        return False, details or ["Netlists " + verdicts[-1]]
    return clean, details


def results(j: Job) -> Results:
    """Parse what the tool wrote. Marker boxes are integer nm."""
    log, why = "", ""
    if os.path.exists(j.outputs.get("log", "")):
        log = Path(j.outputs["log"]).read_text()
        status = re.findall(r"^#exit (-?\d+)$", log, re.M)
        if status and status[-1] != "0":
            why = f"exit status {status[-1]}"
        failed = re.findall(r"^LR-ERC-ERROR .*$", log, re.M)  # an ERC template raised: no verdict
        if failed and not why:
            why = "ERC template failed: " + "; ".join(failed)
    markers, mismatches, netlist, clean = [], [], None, None
    if not why:
        try:
            if j.tool == "netgen":
                circuits = json.loads(Path(j.outputs["json"]).read_text())
                if not any("name" in c for c in circuits):
                    raise ValueError("Netgen compared no circuits")
                clean = _netgen_clean(circuits)
                if not clean:
                    lines = Path(j.outputs["report"]).read_text().splitlines()
                    mismatches = list(dict.fromkeys(ln.strip() for ln in lines if MISMATCH.search(ln)))
            elif (j.tool, j.stage) == ("klayout", "lvs"):
                clean, mismatches = _klayout_lvs(j.outputs["report"], log)
            elif (j.tool, j.stage) == ("calibre", "lvs"):
                clean, mismatches = _calibre_lvs(j.outputs["report"])
            elif (j.tool, j.stage) == ("magic", "lvs"):
                if not os.path.exists(j.outputs["netlist"]):
                    raise ValueError("Magic wrote no netlist")
                netlist, why = j.outputs["netlist"], "extraction only: compare its netlist with a netgen job"
            elif (j.tool, j.stage) == ("magic", "pex"):
                if not os.path.exists(j.outputs["netlist"]):
                    raise ValueError("Magic wrote no netlist")
                netlist, why = j.outputs["netlist"], "extraction only: layoutrack.extract.caps reads its capacitance"
            elif j.stage == "view":
                raise ValueError("a viewer writes no results")
            elif (j.tool, j.stage) == ("magic", "antenna"):
                markers = _magic_antenna(j.outputs["report"])
                clean = not markers
            elif (j.tool, j.stage) == ("magic", "density"):
                markers = _density(j.inputs["config"], j.outputs["report"])
                clean = not markers
            else:
                reader = {"klayout": _klayout, "magic": _magic, "calibre": _calibre}[j.tool]
                markers = reader(j.outputs["report"])
                clean = not markers
        except (OSError, ValueError, KeyError, IndexError, AttributeError, ET.ParseError) as e:
            why = f"unreadable output: {type(e).__name__}: {e}"
    return Results(j.tool, j.stage, clean, tuple(markers), tuple(mismatches), netlist,
                   (why + "\n" if why else "") + log)


# --------------------------------------------------------------- comparing

def _same_anchor(p: Marker, q: Marker, t: int) -> bool:
    """PLAN 7.3: label sets are equal; a point lies on the other marker's shape (its box, grown by t);
    regions intersect. ponytail: a point is looked up in the other marker's box, not in the other
    tool's extracted net; look the net up when two tools' ERC markers are compared."""
    if p.rule != q.rule or p.anchor is None or q.anchor is None:
        return False
    (kp, vp), (kq, vq) = p.anchor, q.anchor
    inside = lambda pt, box: box[0] - t <= pt[0] <= box[2] + t and box[1] - t <= pt[1] <= box[3] + t  # noqa: E731
    if kp == kq == "labels":
        return vp == vq
    if kp == kq == "point":
        return vp == vq or inside(vp, q.box) or inside(vq, p.box)
    if kp == kq == "region":
        return vp[0] <= vq[2] + t and vq[0] <= vp[2] + t and vp[1] <= vq[3] + t and vq[1] <= vp[3] + t
    return False


def _compare_erc(a: Results, b: Results, bs: list, t: int) -> Diff:
    free = list(range(len(bs)))
    only_a = []
    for m in a.markers:
        k = next((k for k in free if _same_anchor(m, bs[k], t)), None)
        if k is None:
            only_a.append(m)
        else:
            free.remove(k)
    only_b = tuple(b.markers[k] for k in free)
    agree = not only_a and not only_b and None not in (a.clean, b.clean) and a.clean == b.clean
    return Diff(agree, tuple(only_a), only_b)


def compare(a: Results, b: Results, *, by: str = "rule+region", tolerance_nm: int = 1,
            rule_map: dict[str, str] | None = None) -> Diff:
    """Two runs on the same layout: the same violations? Markers match when their rules are
    equal (b's ids through `rule_map` to a's) and their boxes, each grown by `tolerance_nm`,
    intersect: one to one between runs of one tool; between two tools, which mark one
    violation with different numbers of boxes (Magic a box per tile, KLayout an edge pair),
    a marker matches when any marker of the other run hits it (PLAN 7.3). by="rule"
    compares rule sets only. A run that failed agrees with nothing."""
    rmap = rule_map or {}
    bs = [m._replace(rule=rmap.get(m.rule, m.rule)) for m in b.markers]
    if by == "rule+region" and "erc" in (a.stage, b.stage):
        return _compare_erc(a, b, bs, tolerance_nm)
    if by == "rule":
        ra, rb = {m.rule for m in a.markers}, {m.rule for m in bs}
        only_a = tuple(m for m in a.markers if m.rule not in rb)
        only_b = tuple(o for m, o in zip(bs, b.markers) if m.rule not in ra)
    elif by == "rule+region":
        t = 2 * tolerance_nm
        hit = lambda p, q: p.rule == q.rule and p.box[0] <= q.box[2] + t and q.box[0] <= p.box[2] + t \
            and p.box[1] <= q.box[3] + t and q.box[1] <= p.box[3] + t  # noqa: E731
        if a.tool != b.tool:  # tools split one violation into different markers: regions only
            # ponytail: O(n*m); a sweep over sorted x if full-chip runs make it slow
            only_a = tuple(m for m in a.markers if not any(hit(m, q) for q in bs))
            only_b = tuple(o for q, o in zip(bs, b.markers) if not any(hit(m, q) for m in a.markers))
            agree = not only_a and not only_b and None not in (a.clean, b.clean) and a.clean == b.clean
            return Diff(agree, only_a, only_b)
        free = list(range(len(bs)))
        only_a = []
        # ponytail: greedy one-to-one, O(n*m); a sweep over sorted x if full-chip runs make it slow
        for m in a.markers:
            k = next((k for k in free if hit(m, bs[k])), None)
            if k is None:
                only_a.append(m)
            else:
                free.remove(k)
        only_a, only_b = tuple(only_a), tuple(b.markers[k] for k in free)
    else:
        raise ValueError(f"by={by!r}: use 'rule+region' or 'rule'")
    agree = not only_a and not only_b and None not in (a.clean, b.clean) and a.clean == b.clean
    return Diff(agree, only_a, only_b)


OPEN = re.compile(r"(?i)\b(open|disconnected)\b")


def result_json(r: Results, *, stamp: str | None = None) -> dict:
    """`r` as the small JSON document a viewer or a plugin reads: {"clean": true|false|null, "markers":
    [{"rule", "box_nm": [x0, y0, x1, y1]}], "mismatches": [str], "opens": [str], "stamp": str}. `opens` are
    the mismatch lines that name an open or a disconnected node; `stamp` is UTC ISO time unless given."""
    import datetime
    return {"clean": r.clean,
            "markers": [{"rule": m.rule, "box_nm": list(m.box)} for m in r.markers],
            "mismatches": list(r.mismatches),
            "opens": [m for m in r.mismatches if OPEN.search(m)],
            "stamp": stamp if stamp is not None else datetime.datetime.now(datetime.timezone.utc).isoformat(timespec="seconds")}


def write_result(r: Results, path: str | os.PathLike, *, stamp: str | None = None) -> None:
    """Writes `result_json(r)` to `path`."""
    Path(path).write_text(json.dumps(result_json(r, stamp=stamp), indent=1) + "\n")
