"""Reference netlists in the flavour Calibre LVS reads, written through SpiceRack.

A PDK library calls its FETs as subcircuits it does not define (`X0 d g s b sky130_fd_pr__nfet_01v8
w=650000u l=150000u`) and relies on `.option scale=1e-6`. Calibre wants an `M` device and plain
metres. SpiceRack (a checkout, imported read-only through its `tools/_src.py`) reads the library
in its own dialect and writes the result:

    text = calibre(Path(pdk_lib).read_text())     # M devices, w and l in metres
"""
from __future__ import annotations

import os
import re
import sys
from pathlib import Path

__all__ = ["calibre", "spicerack"]


def spicerack(checkout: str | os.PathLike | None = None):
    """The `sprack` module of a SpiceRack checkout: `checkout`, else $SPICERACK, else the sibling
    directory of this repository. Raises FileNotFoundError when there is none."""
    if "sprack" in sys.modules:
        return sys.modules["sprack"]
    here = Path(__file__).resolve().parents[2]
    for root in (checkout, os.environ.get("SPICERACK"), here.parent / "SpiceRack"):
        if root and (Path(root) / "tools" / "_src.py").is_file():
            sys.path.insert(0, str(Path(root) / "tools"))
            try:
                import _src  # noqa: F401  (registers `sprack`)
            finally:
                sys.path.remove(str(Path(root) / "tools"))
            return sys.modules["sprack"]
    raise FileNotFoundError("no SpiceRack checkout: pass checkout=, or set $SPICERACK")


def _scaled(value: str, scale: float) -> str:
    try:
        return f"{float(value) * scale:g}"
    except ValueError:  # an expression or a parameter name stays as written
        return value


def calibre(text: str, *, dialect: str = "ngspice", scale: float = 1e-6, device=r"fet", checkout=None) -> str:
    """`text` (an `dialect` netlist, `.option scale=<scale>` implied) with every call of a subcircuit
    that the file does not define and whose name matches the regex `device` turned into an `M` device,
    its `w`, `l` (and other geometry the library states in scaled units) multiplied out to metres."""
    sprack = spicerack(checkout)
    circuit = sprack.read(text, dialect)
    defined = {s["name"] for s in circuit.statements if s["kind"] == "subckt"}
    is_device = re.compile(device).search

    def fix(stmts):
        out = []
        for s in stmts:
            if s["kind"] == "subckt":
                s = {**s, "body": fix(s["body"])}
            elif s["kind"] == "instance" and s["master"] not in defined and is_device(s["master"]) and len(s["nodes"]) == 4:
                d, g, src, b = s["nodes"]
                s = {"kind": "mosfet", "line": s.get("line", 0), "name": "M" + s["name"][1:], "master": s["master"],
                     "d": d, "g": g, "s": src, "b": b,
                     "params": {k: _scaled(v, scale) if k.lower() in ("w", "l") else v for k, v in s["params"].items()}}
            out.append(s)
        return out

    circuit.statements = fix(circuit.statements)
    return str(circuit.netlist(dialect))
