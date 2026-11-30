"""Marker databases a KLayout viewer loads (`klayout -e layout.gds -m markers.lyrdb`), and the
GDS labels they mark. Standard library only.

    boxes = mark_nets("inv.gds", "inv", ["out", "vdd"], "probe.lyrdb")   # a box per label of a net
    write_lyrdb("lvs.lyrdb", "inv", [("net out", (0, 0, 500, 500))])     # boxes in nm, by category

`layoutrack.runs.job("klayout", "view", ..., extra={"markers": "probe.lyrdb"})` plans the viewer.
"""
from __future__ import annotations

import os
from pathlib import Path
import struct
from xml.sax.saxutils import escape

__all__ = ["Label", "gds_labels", "write_lyrdb", "mark_nets", "results_lyrdb"]

HALF_NM = 250  # a marked label is a 0.5 um box centred on it


class Label(tuple):
    """(text, layer, x_nm, y_nm) of a TEXT element of a structure."""


def _real8(b: bytes) -> float:
    sign = -1.0 if b[0] & 0x80 else 1.0
    return sign * int.from_bytes(b[1:], "big") / float(1 << 56) * 16.0 ** ((b[0] & 0x7F) - 64)


def gds_labels(path: str | os.PathLike, top: str) -> list[Label]:
    """The TEXT elements of structure `top` in the GDS stream at `path`, positions in nm.
    Raises ValueError for bytes that are not a GDS stream."""
    data = Path(path).read_bytes()
    labels: list[Label] = []
    dbu_nm, name, text, layer, xy, i = 1.0, "", "", 0, (0, 0), 0
    in_text = False
    while i + 4 <= len(data):
        size, kind = struct.unpack_from(">HH", data, i)
        if size < 4 or i + size > len(data):
            raise ValueError(f"{path}: not a GDS stream (bad record at byte {i})")
        body = data[i + 4:i + size]
        if kind == 0x0305:                       # UNITS: user units per dbu, metres per dbu
            dbu_nm = _real8(body[8:16]) * 1e9
        elif kind == 0x0606:                     # STRNAME
            name = body.rstrip(b"\0").decode("ascii", "replace")
        elif kind == 0x0C00:                     # TEXT
            in_text, text, layer, xy = True, "", 0, (0, 0)
        elif kind == 0x0D02 and in_text:         # LAYER
            layer = struct.unpack(">h", body)[0]
        elif kind == 0x1003 and in_text:         # XY
            xy = struct.unpack(">ii", body[:8])
        elif kind == 0x1906 and in_text:         # STRING
            text = body.rstrip(b"\0").decode("ascii", "replace")
        elif kind == 0x1100:                     # ENDEL
            if in_text and name == top:
                labels.append(Label((text, layer, round(xy[0] * dbu_nm), round(xy[1] * dbu_nm))))
            in_text = False
        i += size
    if not data or i != len(data):
        raise ValueError(f"{path}: not a GDS stream (ends mid-record)")
    return labels


def _um(nm: int) -> str:
    text = repr(nm / 1000.0)
    return text[:-2] if text.endswith(".0") else text


def write_lyrdb(path: str | os.PathLike, top: str, markers: list[tuple[str, tuple[int, int, int, int]]]) -> int:
    """Writes a KLayout marker database: (category, (x0, y0, x1, y1) in nm) per box. Returns the count."""
    cats = list(dict.fromkeys(c for c, _ in markers))
    out = ['<?xml version="1.0" encoding="utf-8"?>', "<report-database>",
           " <description>Schemify markers</description>", " <generator>layoutrack</generator>",
           f" <top-cell>{escape(top)}</top-cell>", " <categories>"]
    out += [f"  <category><name>{escape(c)}</name><description>{escape(c)}</description></category>" for c in cats]
    out += [" </categories>", " <cells>", f"  <cell><name>{escape(top)}</name></cell>", " </cells>", " <items>"]
    for cat, (x0, y0, x1, y1) in markers:
        if x0 > x1 or y0 > y1:
            raise ValueError(f"marker {cat!r}: inverted box {(x0, y0, x1, y1)}")
        box = f"{_um(x0)},{_um(y0)};{_um(x1)},{_um(y1)}"
        out.append(f"  <item><category>{escape(cat)}</category><cell>{escape(top)}</cell>"
                   f"<values><value>box: ({box})</value></values></item>")
    out += [" </items>", "</report-database>", ""]
    with open(path, "w", encoding="utf-8") as f:
        f.write("\n".join(out))
    return len(markers)


def mark_nets(gds: str | os.PathLike, top: str, nets: list[str], path: str | os.PathLike) -> int:
    """Writes `path` with a box on every label of `top` named like one of `nets` (ASCII case
    insensitive), category `net <name>`. Returns the boxes written."""
    want = {n.lower(): n for n in nets}
    boxes = [(f"net {want[t.lower()]}", (x - HALF_NM, y - HALF_NM, x + HALF_NM, y + HALF_NM))
             for t, _, x, y in gds_labels(gds, top) if t.lower() in want]
    boxes.sort(key=lambda b: list(want.values()).index(b[0][4:]))
    return write_lyrdb(path, top, boxes)


def results_lyrdb(results, top: str, path: str | os.PathLike) -> int:
    """Writes the markers of a `layoutrack.runs.Results` as a marker database, one category per rule.
    LVS mismatches have no geometry and are not written. Returns the boxes written."""
    return write_lyrdb(path, top, [(m.rule, tuple(m.box)) for m in results.markers])
