"""Capacitance of an extracted SPICE netlist (a Magic `pex` run): the capacitor cards counted
and summed, to ground and between nets. Standard library only.

    caps(open(r.netlist).read())    # {"coupling": 12, "ground": 40, "coupling_f": 3e-15, "ground_f": 1e-14}
"""
from __future__ import annotations

import re

__all__ = ["caps", "spice_number"]

GROUND = {"0", "gnd", "sub", "vsub", "substrate"}
NUMBER = re.compile(r"(?i)^([+-]?(?:\d+\.?\d*|\.\d+)(?:e[+-]?\d+)?)(meg|mil|[fpnumkgt])?")
SCALE = {"f": 1e-15, "p": 1e-12, "n": 1e-9, "u": 1e-6, "m": 1e-3, "k": 1e3, "meg": 1e6,
         "g": 1e9, "t": 1e12, "mil": 25.4e-6}


def spice_number(word: str) -> float | None:
    """A SPICE number with its scale suffix (`1.5f`, `2meg`); None for a word that is none."""
    m = NUMBER.match(word)
    if not m:
        return None
    return float(m.group(1)) * SCALE.get((m.group(2) or "").lower(), 1.0)


def _cards(text: str) -> list[list[str]]:
    cards: list[list[str]] = []
    for raw in text.splitlines():
        line = re.split(r"[$;]", raw, maxsplit=1)[0].strip()
        if not line or line[0] == "*":
            continue
        if line[0] == "+":
            if cards:
                cards[-1] += line[1:].split()
        else:
            cards.append(line.split())
    return cards


# Magic names a substrate or well region nobody labelled `w_<x>_<y>#`: it is ground to a netlist reader.
AUTO_SUBSTRATE = re.compile(r"^w_-?\d+_-?\d+#$")


def _ground(node: str) -> bool:
    return node.rstrip("!").lower() in GROUND or bool(AUTO_SUBSTRATE.match(node))


def caps(text: str) -> dict:
    """{"coupling", "ground"} card counts and {"coupling_f", "ground_f"} sums in farads."""
    out = {"coupling": 0, "ground": 0, "coupling_f": 0.0, "ground_f": 0.0}
    for w in _cards(text):
        if len(w) < 4 or w[0][0].lower() != "c":
            continue
        value = next((v for x in w[3:] if (v := spice_number(re.sub(r"(?i)^c=", "", x))) is not None), 0.0)
        kind = "ground" if _ground(w[1]) or _ground(w[2]) else "coupling"
        out[kind] += 1
        out[kind + "_f"] += value
    return out
