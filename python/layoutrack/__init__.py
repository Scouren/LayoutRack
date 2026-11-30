"""LayoutRack: physical-verification rule decks, read once, written for any tool.

    import layoutrack as lr

    pdk = lr.pdk("sky130A")                                         # PDK registry (pdk.py)
    rules, report = lr.read_file("magic", pdk.rules_source[1])      # sky130A.tech
    rules.table()["met1.1"]                                         # 140 (nm)
    text, report = lr.write("klayout", rules, stages=("drc",))      # a KLayout DRC deck
    text, report = lr.translate("magic", "klayout", source)         # both at once

    job = lr.job("klayout", "drc", deck_path, layout="inv.gds", top="inv", workdir="out")
    lr.run(job)                                                     # or run job.argv yourself
    found = lr.results(job)                                         # markers, clean / not
    lr.compare(found, lr.results(magic_job)).agree                  # does the translation hold?

Every reader produces the same canonical rule set and every writer consumes
it. What the target cannot say is never dropped in silence: it is an error in
the report, with the reason and the dialects that can say it (SpiceRack's
rule). Lengths are exact: `int` nanometres when exact, else a string of µm
("0.0005"); areas likewise in nm². Never a float.

This module is the interface. Reading and writing happen in the compiled core
`layoutrack._core` (Zig, CPython limited API, JSON across the boundary); tool
runs are plain Python (`layoutrack.runs`).
"""
from __future__ import annotations

import json
from typing import Any, NamedTuple

__all__ = [
    "DIALECTS", "STAGES", "LayoutRackError", "Unsupported", "Entry", "Report",
    "Layer", "Check", "Connect", "DeviceRule", "Stack", "Rules",
    "read", "read_file", "write", "translate", "caps", "why_not", "Deck", "to_python",
    "Job", "job", "run", "remote_run", "Marker", "Results", "results", "Diff", "compare",
    "pdk", "ROLES", "Pdk", "PdkLayer", "Answer", "RoleConnect", "CutArray", "DeviceLimits",
]

#: Readable and/or writable dialects (see README "Dialects" for which way each goes).
DIALECTS: tuple[str, ...] = (
    "rules",        # LayoutRack's own canonical JSON (lossless both ways)
    "magic",        # Magic tech file: cifinput/cifoutput, drc, connect, extract
    "klayout",      # KLayout DRC/LVS Ruby DSL (written; read: the declarative subset)
    "netgen",       # Netgen LVS setup Tcl (device permutation, property merging)
    "ihp-json",     # IHP sg13g2 named rule values
    "fp45-rules",   # FreePDK45 rules.txt (tab-separated)
    "lef",          # technology LEF: routing layers, widths, spacing tables, vias, antenna
    "itf",          # process stack for PEX (Synopsys ITF)
    "svrf",         # Calibre SVRF/TVF (licence-gated; see README)
)

#: What a rule belongs to.
STAGES: tuple[str, ...] = ("drc", "lvs", "erc", "pex", "antenna", "density")


# ----------------------------------------------------------------- errors

class LayoutRackError(Exception):
    """Base error; `code` is stable."""
    code = "Error"


class Unsupported(LayoutRackError):
    """A rule the target dialect cannot express; the message names who can."""
    code = "Unsupported"


class Entry(NamedTuple):
    severity: str   # "error", "warning", "info"
    code: str       # unsupported, loss, approximated, unknown_construct, ...
    rule: str       # rule id ("met1.2") or "" for the deck as a whole
    line: int       # line in the source deck, 0 if none
    message: str    # says why, and which dialects can say it

    def __str__(self) -> str:
        where = f"line {self.line}: " if self.line else ""
        rid = f"{self.rule}: " if self.rule else ""
        return f"{self.severity}[{self.code}]: {where}{rid}{self.message}"


class Report(list):
    """Everything a read, write or translate has to say."""

    @property
    def errors(self) -> list[Entry]:
        return [e for e in self if e.severity == "error"]

    @property
    def ok(self) -> bool:
        return not self.errors


# --------------------------------------------------------- canonical rules
# Plain data. A layer expression is a small tree in JSON form, e.g.
#   ["and", "diff", ["not", "poly"]]   ["size", "met1", {"dx": "0.2", ...}]   ["gds", 68, 20]
# A string names another layer; lengths inside a tree are exact decimal strings in µm.

class Layer(NamedTuple):
    name: str
    expr: Any                # ["gds", layer, datatype] for drawn layers, or a derivation tree
    purpose: str = ""        # "drawing", "pin", "label", "marker", ...
    aliases: tuple[str, ...] = ()  # the source's other names for it (Magic: metal1, m1)


class Check(NamedTuple):
    id: str                  # the foundry rule id: "met1.1", "poly.1a"
    stage: str               # one of STAGES
    kind: str                # width, space, enclose, extend, overlap, area, notch, density, antenna, angle, ...
    layers: tuple[str, ...]  # operands, by Layer.name
    value: int | str | None  # nm (nm² for area) when exact, else a µm (µm²) string; None if none
    options: dict            # metric ("euclidean"|"projection"), touching_ok, run_length table, ...
    message: str = ""        # the deck's own text
    expr: Any = None         # the check's canonical tree: ["space", "met1", {"value": "0.14", ...}]
    condition: tuple = ()    # when it applies: (("drc_variant", ("full",)),); () always
    source: tuple = ()       # (path, 1-based line) of the defining statement


class Connect(NamedTuple):
    a: str                   # layer
    b: str                   # layer
    via: str | None          # cut layer joining them, None when they touch
    kind: str = "hard"       # "hard"; "soft" (a upper, b lower); "global" (layer a, net b);
                             # "label" (layer a, text layer b); "implicit" (net pattern a, cell pattern b)
    line: int = 0            # 1-based source line, 0 when unknown


class DeviceRule(NamedTuple):
    name: str                # the SPICE model or subcircuit it extracts to ("sky130_fd_pr__nfet_01v8")
    seed: str                # recognition layer expression's name
    terminals: dict[str, str]  # terminal -> layer ("d": "sd", "g": "poly", ...)
    params: dict[str, str]     # parameter -> how it is measured ("W": "gate_width", "R": "squares * 120")
    cls: str = ""              # device class: mos3 mos4 res res3 cap cap3 diode bjt3 bjt4; "" when unnamed
    options: dict[str, str] = {}  # recognition settings the deck states ("strict": "true", "sd": layer)


class Stack(NamedTuple):
    """The process cross-section PEX needs; per layer, bottom-up."""
    layers: tuple[dict, ...]  # {"name", "thickness_nm", "height_nm", "sheet_ohm", "eps_r", ...}


class Rules(NamedTuple):
    """One canonical rule set. Readers fill what their dialect says."""
    dbu_nm: float
    layers: tuple[Layer, ...]
    checks: tuple[Check, ...]
    connects: tuple[Connect, ...] = ()
    devices: tuple[DeviceRule, ...] = ()
    stack: Stack | None = None
    switches: tuple[dict, ...] = ()  # deck variants: {"name", "values", "default"}
    compare: tuple[dict, ...] = ()   # LVS compare settings: {"kind", "class", "args", "pattern", "circuit", "line", "condition"}
    net_classes: tuple[dict, ...] = ()      # ERC: {"pattern", "kind": power|ground|signal, "voltage": "1.8" | None}
    device_ratings: tuple[dict, ...] = ()   # ERC: {"spice_name", "v_gate_max", "v_ds_max"} (volts as strings or None)
    grid_nm: object = None  # the layout grid the checks assume: exact nm as a string or int, None if unknown

    def without_sources(self) -> Rules:
        """Copy the rules with check locations removed for structural comparisons."""
        return self._replace(checks=tuple(c._replace(source=()) for c in self.checks))

    def table(self) -> dict[str, int | float]:
        """Named rule values by id, for generators: {"met1.1": 140, "met1.2": 140, ...}.
        A rule id with several values keeps the first; the report of `read` says which."""
        out: dict[str, int | float] = {}
        for c in self.checks:
            out.setdefault(c.id, c.value)
        return out

    def value(self, kind: str, *layers: str) -> int | str | None:
        """The value of the first check of `kind` on exactly these operand layers;
        failing that, on operands whose principal layer is these (a type list's
        first type: `*m1,rm1` -> `met1`). None if no check matches."""
        named = {l.name: l for l in self.layers}

        def principal(name: str) -> str:
            for _ in range(64):  # a derived layer of a derived layer, never deeper
                e = named[name].expr if name in named else None
                if not (isinstance(e, list) and e[:1] == ["or"] and isinstance(e[1], str)):
                    return name
                name = e[1]
            return name

        want = tuple(layers)
        for c in self.checks:
            if c.kind == kind and c.layers == want:
                return c.value
        for c in self.checks:
            if c.kind == kind and tuple(dict.fromkeys(principal(n) for n in c.layers)) == want:
                return c.value
        return None

    def stage(self, *stages: str) -> Rules:
        """The rules of those stages only (layers kept)."""
        keep = tuple(c for c in self.checks if c.stage in stages)
        if stages == ("lvs",):
            used = {name for c in keep for name, _ in c.condition}
            used.update(name for row in self.compare for name, _ in row.get("condition", ()))
            switches = tuple(s for s in self.switches
                             if s["name"] in used or s["name"] == "extract_variant")
            return self._replace(checks=keep, switches=switches, stack=None)
        return self._replace(checks=keep)

    def to_json(self) -> str:
        return json.dumps(self._asdict(), default=lambda o: o._asdict() if hasattr(o, "_asdict") else o)

    def python(self, dialect: str = "rules", name: str = "deck") -> str:
        """A flat script of `Deck` calls that rebuilds this rule set (builder.py);
        `dialect` is what its `d.code(...)` blocks are written in."""
        from .builder import python
        return python(self, dialect, name)


# ------------------------------------------------------------- translation

def read(dialect: str, source: str, *, stages: tuple[str, ...] | None = None,
         layer_names: dict[str, tuple[int, int]] | None = None, rc: str | None = None,
         stage: str | None = None, path: str = "", rd: dict[str, str] | None = None,
         include_roots: tuple[str, ...] = ()) -> tuple[Rules, Report]:
    """Parse a deck's text into canonical rules. Unknown constructs are report
    errors (code `unknown_construct`), never skipped in silence. `layer_names`
    ({"met1": (68, 20), ...}) names Magic types after the GDS layer they are read from;
    `rc` is the Magic rc script's text (`read_file` finds it beside the tech file).
    `stage="lvs"` is `stages=("lvs",)`: an LVS deck's connectivity, devices and compare
    settings, with no checks of other stages. Pass `path` to identify the source text."""
    from . import _core
    if dialect == "netgen":
        # The Tcl interpreter needs the core's file-backed I/O context.
        from pathlib import Path
        from tempfile import TemporaryDirectory
        with TemporaryDirectory() as directory:
            setup = Path(directory, "setup.tcl")
            setup.write_text(source, encoding="utf-8")
            return read_file(dialect, setup, stages=stages, stage=stage, layer_names=layer_names)
    options = ()
    if rd or include_roots:
        options = (json.dumps(rd or {}), json.dumps(list(map(str, include_roots))))
    text, report = _core.read(dialect, source, _names(layer_names), rc, str(path), *options)
    return _result(text, report, (stage,) if stage else stages)


def _gf180_drc(path):
    """Assemble the default flat tables in run_drc.py's generate_drc_run_template order."""
    from pathlib import Path
    path = Path(path)
    if path.name != "main.drc":
        return None
    tables = path.parent if path.parent.name == "rule_decks" else path.parent / "rule_decks"
    if not (tables.parent / "run_drc.py").is_file() or not (tables / "layers_def.drc").is_file():
        return None
    if not any(part.startswith("gf180mcu") for part in path.absolute().parts):
        return None
    skip = ("antenna", "density", "main", "layers_def", "tail")
    parts = [p.name for p in tables.glob("*.drc") if not any(s in str(p) for s in skip)]
    if any("\n" in name or "\r" in name for name in parts):
        raise ValueError("newline in gf180 DRC table filename")
    # The native runner concatenates these newline-terminated files. The reader's
    # include expander reads the same lines and preserves each table's source location.
    source = "".join(f"# %include {name}\n" for name in ("main.drc", *parts, "tail.drc"))
    return tables / "main.drc", source


def read_file(dialect: str, path: str, *, stages: tuple[str, ...] | None = None,
              layer_names: dict[str, tuple[int, int]] | None = None,
              stage: str | None = None, rd: dict[str, str] | None = None,
              include_roots: tuple[str, ...] = ()) -> tuple[Rules, Report]:
    """`read` on a file; a Magic tech file is read with the rc script beside it
    (`<stem>.magicrc`), which says the metric (`drc euclidean on`). A KLayout deck's
    `# %include` lines are expanded from its own directory."""
    from . import _core
    if dialect == "klayout" and (assembled := _gf180_drc(path)):
        main, source = assembled
        defaults = dict(feol="true", beol="true", conn_drc="true", offgrid="true", run_mode="flat")
        if "gf180mcuD" in main.absolute().parts:
            defaults.update(metal_top="11K", metal_level="5LM", mim_option="B")
        return read(dialect, source, path=str(main), stages=stages, stage=stage,
                    rd=defaults | (rd or {}), include_roots=include_roots)
    options = ()
    if rd or include_roots:
        options = (None, str(path), json.dumps(rd or {}), json.dumps(list(map(str, include_roots))))
    text, report = _core.read_file(dialect, str(path), _names(layer_names), *options)
    return _result(text, report, (stage,) if stage else stages)


class _Text(str):
    """A written deck; `.rc` is the Magic rc script the rules need (else "")."""
    rc: str

    def __new__(cls, text: str, rc: str):
        self = super().__new__(cls, text)
        self.rc = rc
        return self


def write(dialect: str, rules: Rules, *, stages: tuple[str, ...] | None = None,
          switches: dict[str, str] | None = None, base: str | None = None,
          format: str | None = None) -> tuple[_Text, Report]:
    """A deck in `dialect` ("rules", "klayout", "magic", "svrf", "lef"), or the drawn
    layers as a layer map ("layermap"; `format` "lyp", KLayout layer properties, the
    default, or "map", `name layer datatype` lines). A rule it cannot express is an
    `unsupported` error in the report and a comment in the text; the text is still
    written. `switches` ({"drc_variant": "full"}) sets the written defaults. Magic is
    written on `base`, a tech file path whose drc section is replaced; the rc lines the
    rules need (`scalegrid 1 K` for the layout grid, `drc euclidean on`) are the returned
    text's `.rc` attribute (a str subclass; empty for other dialects), and each is named
    in an info row of the report."""
    from . import _core
    if stages is not None:
        rules = rules.stage(*stages)
    sw = json.dumps(dict(switches or {}))
    extra = (open(base).read(),) if base is not None else (format,) if format is not None else ()
    if dialect in ("klayout", "svrf") and stages and set(stages) == {"lvs"}:
        extra = ("", "lvs")
    elif dialect == "klayout" and stages and set(stages) <= {"lvs", "erc"}:
        extra = ("", "erc")  # the LVS writer carries ERC checks too
    text, report, rc = _core.write(dialect, json.dumps(_doc(rules)), sw, *extra)
    return _Text(text, rc), _report(report)


def translate(src: str, dst: str, source: str, *, stages: tuple[str, ...] | None = None,
              layer_names: dict[str, tuple[int, int]] | None = None, rc: str | None = None,
              switches: dict[str, str] | None = None, base: str | None = None) -> tuple[str, Report]:
    """`write(dst, read(src, source))`, one report for both (the read's rows first)."""
    rules, read_report = read(src, source, stages=stages, layer_names=layer_names, rc=rc)
    text, write_report = write(dst, rules, stages=stages, switches=switches, base=base)
    return text, Report(read_report + write_report)


def caps(dialect: str | None = None) -> dict:
    """What a dialect reads and writes: {"read": {"checks", "ops", "options", "stages"},
    "write": {...}}, each a list of names; all dialects by name when `dialect` is None."""
    from . import _core
    every = json.loads(_core.caps())
    if dialect is None:
        return every
    if dialect not in every:
        raise ValueError(f"unknown dialect {dialect!r}; known: {', '.join(every)}")
    return every[dialect]


def why_not(dialect: str, construct: str) -> str | None:
    """Why `dialect` cannot write `construct` (a check kind, layer op or option), or None if it can."""
    from . import _core
    caps(dialect)  # an unknown dialect is a ValueError
    return _core.why_not(dialect, construct) or None


def _names(layer_names: dict | None) -> str:
    return json.dumps({k: list(v) for k, v in layer_names.items()}) if layer_names else ""


def _report(text: str) -> Report:
    return Report(Entry(e["severity"], e["code"], e["rule"], e["line"], e["message"]) for e in json.loads(text))


def _result(text: str, report: str, stages: tuple[str, ...] | None) -> tuple[Rules, Report]:
    doc = json.loads(text)
    rules = _rules(doc) if doc is not None else Rules(1, (), ())
    return (rules.stage(*stages) if stages is not None else rules), _report(report)


def _rules(doc: dict) -> Rules:
    """A `rules` JSON document as NamedTuples; `view` gives each check's summary fields."""
    layers = tuple(Layer(l["name"], l["expr"], l["purpose"], tuple(l["aliases"])) for l in doc["layers"])
    checks = tuple(
        Check(c["id"], c["stage"], c["view"]["kind"], tuple(c["view"]["layers"]), c["view"]["value"],
              c["view"]["options"], c["message"], c["expr"],
              tuple((n, tuple(v)) for n, v in c["condition"]), tuple(c.get("source", ("", 0))))
        for c in doc["checks"])
    connects = tuple(Connect(x["a"], x["b"], x["via"], x.get("kind", "hard"), x.get("line", 0))
                     for x in doc["connects"])
    devices = tuple(DeviceRule(d["name"], d["seed"], d["terminals"], d["params"], d.get("class") or "",
                               d.get("options", {})) for d in doc["devices"])
    switches = tuple({"name": s["name"], "values": tuple(s["values"]), "default": s["default"]}
                     for s in doc["switches"])
    return Rules(doc["dbu_nm"], layers, checks, connects, devices, None, switches,
                 tuple(doc.get("compare", ())), tuple(doc.get("net_classes", ())),
                 tuple(doc.get("device_ratings", ())), doc.get("grid_nm"))


def _doc(rules: Rules) -> dict:
    """The `rules` JSON document of `rules` (`view` is derived, so it is left out)."""
    return {
        "format": "layoutrack-rules", "version": 1, "dbu_nm": rules.dbu_nm,
        "layers": [{"name": l.name, "expr": l.expr, "purpose": l.purpose, "aliases": list(l.aliases)}
                   for l in rules.layers],
        "checks": [{"id": c.id, "stage": c.stage, "message": c.message, "expr": c.expr,
                    "condition": [[n, list(v)] for n, v in c.condition], "source": c.source or ("", 0)}
                   for c in rules.checks],
        "connects": [x._asdict() for x in rules.connects],
        "devices": [{"name": d.name, "seed": d.seed, "terminals": d.terminals, "params": d.params,
                     "class": d.cls or None, "options": d.options} for d in rules.devices],
        "stack": None,
        "switches": [{"name": s["name"], "values": list(s["values"]), "default": s["default"]}
                     for s in rules.switches],
        "compare": list(rules.compare),
        "net_classes": list(rules.net_classes),
        "device_ratings": list(rules.device_ratings),
        "grid_nm": None if rules.grid_nm is None else str(rules.grid_nm),
    }


# ---------------------------------------------------------------- running
# Plan, run, parse: three calls, so the caller decides how and where tools run
# (local, queue, container). LayoutRack never runs a tool behind your back.
from .runs import Diff, Job, Marker, Results, compare, job, remote_run, result_json, results, run, write_result  # noqa: E402
from .pdk import Answer, RoleConnect, CutArray, DeviceLimits, Pdk, PdkLayer, ROLES, pdk  # noqa: E402


# ---------------------------------------------------------------- builder

def __getattr__(name: str):
    # `Deck` and `to_python` (builder.py) are made from the core's vocabulary,
    # so they load with the core, on first use.
    if name in ("Deck", "to_python"):
        from . import builder
        return getattr(builder, name)
    raise AttributeError(f"module 'layoutrack' has no attribute {name!r}")
