"""Extraction values between Magic's `extract` section and an ITF stack. Values only: this reads and
rewrites the numbers a tech file states, it does not derive capacitance from a stack (that is a field
solver's job) and it reads no xRC rule file.

    rows = read_magic(open("sky130A.tech").read())          # every number of the extract section, with its line
    stack = to_itf(rows)                                    # ITF text: CONDUCTOR thickness and RPSQ, VIA RPV
    rows2 = from_itf(rows, stack)                           # the same rows with the ITF's numbers
    open("new.tech", "w").write(write_magic(text, rows2))   # the tech with those numbers, nothing else changed

What an ITF carries and Magic's section holds: `height <types> <z> <thickness>` gives a conductor's THICKNESS
(`z`, the elevation, is the sum of the dielectrics below in an ITF and stays as the tech says it); `resist
(<types>)/<plane> <mohm/sq>` gives RPSQ in ohm/sq; `contact <types> <mohm>` gives a VIA's RPV in ohm. The
capacitance rows (`defaultareacap`, `defaultoverlap`, `defaultsidewall`...) have no ITF form and are kept.
Magic's `variants` lines select rows; `to_itf` writes the rows of the default variant `()`.
"""
from __future__ import annotations

import re
from typing import NamedTuple

__all__ = ["Row", "read_magic", "write_magic", "to_itf", "from_itf", "read_itf"]

NUM = re.compile(r"^[+-]?(\d+\.?\d*|\.\d+)([eE][+-]?\d+)?$")


class Row(NamedTuple):
    """A statement of the extract section: `kind` its keyword, `words` the words before its trailing
    numbers, `nums` those numbers as written, `line` (1-based) its line in the file, `variants` the
    selector of the `variants` line in force."""
    kind: str
    words: tuple[str, ...]
    nums: tuple[str, ...]
    line: int
    variants: str


def read_magic(text: str) -> tuple[Row, ...]:
    """The statements of the first `extract` section of a Magic tech file that end in numbers."""
    rows, in_section, variants = [], False, "*"
    for n, raw in enumerate(text.splitlines(), 1):
        words = raw.split("#", 1)[0].split()
        if not in_section:
            in_section = words == ["extract"]
            continue
        if words == ["end"]:
            break
        if not words:
            continue
        if words[0] == "variants":
            variants = " ".join(words[1:])
            continue
        k = len(words)
        while k > 1 and NUM.match(words[k - 1]):
            k -= 1
        if k < len(words):
            rows.append(Row(words[0], tuple(words[1:k]), tuple(words[k:]), n, variants))
    return tuple(rows)


def _plain(value: float) -> str:
    return f"{value:.10g}"


def write_magic(text: str, rows: tuple[Row, ...]) -> str:
    """`text` with each row's numbers written back to its line: a number that did not change keeps its
    spelling, the rest of the file is untouched. Raises ValueError for a row whose line moved."""
    lines = text.splitlines(keepends=True)
    for r in rows:
        line = lines[r.line - 1]
        body, hash_, comment = line.partition("#")
        tokens = re.split(r"(\s+)", body)
        words = [i for i, t in enumerate(tokens) if t and not t.isspace()]
        if len(words) != 1 + len(r.words) + len(r.nums) or tokens[words[0]] != r.kind:
            raise ValueError(f"line {r.line} is not the row {r.kind} {' '.join(r.words)}")
        for i, new in zip(words[len(words) - len(r.nums):], r.nums):
            if float(tokens[i]) != float(new):
                tokens[i] = new
        lines[r.line - 1] = "".join(tokens) + hash_ + comment
    return "".join(lines)


def _keep(old: str, value: float) -> str:
    """The old spelling when the number did not change."""
    return old if abs(float(old) - value) <= 1e-9 * max(1.0, abs(value)) else _plain(value)


def _default(row: Row) -> bool:
    """Does the row apply to the default variant `()`?"""
    return row.variants == "*" or "()" in row.variants.split(",")


def _name(types: str) -> str:
    """An identifier for a Magic type list: `(pwell,isosub)/well` is `pwell_isosub`."""
    return re.sub(r"\W", "_", types.split("/")[0].strip("()")).strip("_") or "x"


def to_itf(rows: tuple[Row, ...], *, technology: str = "magic") -> str:
    """An ITF stack of the default variant's rows: a CONDUCTOR per `height` row (THICKNESS in um, RPSQ in
    ohm/sq from the `resist` row naming the same types), a VIA per `contact` row (RPV in ohm)."""
    rows = tuple(r for r in rows if _default(r))
    rpsq = {}
    for r in rows:
        if r.kind == "resist" and len(r.words) == 1:
            rpsq.setdefault(_name(r.words[0]), float(r.nums[0]) / 1000)
    out = [f"TECHNOLOGY = {technology}", ""]
    for r in sorted((r for r in rows if r.kind == "height"), key=lambda r: float(r.nums[0])):
        name = _name(r.words[0])
        out.append(f"CONDUCTOR {name} {{ THICKNESS={_plain(float(r.nums[1]))}"
                   + (f" RPSQ={_plain(rpsq[name])}" if name in rpsq else "") + " }")
    out.append("")
    for r in rows:
        if r.kind == "contact" and len(r.words) == 1:
            out.append(f"VIA {_name(r.words[0])} {{ RPV={_plain(float(r.nums[0]) / 1000)} }}")
    return "\n".join(out) + "\n"


def read_itf(text: str) -> dict[str, dict[str, float]]:
    """{"CONDUCTOR name": {"THICKNESS": ..., "RPSQ": ...}, "VIA name": {"RPV": ...}} of an ITF's blocks
    (`$` starts a comment); other blocks and keys are skipped."""
    text = re.sub(r"\$[^\n]*", "", text)
    out = {}
    for m in re.finditer(r"\b(CONDUCTOR|VIA)\s+(\w+)\s*\{([^}]*)\}", text):
        out[f"{m[1]} {m[2]}"] = {k.upper(): float(v) for k, v in re.findall(r"(\w+)\s*=\s*([-+.\w]+)", m[3])
                                 if NUM.match(v)}
    return out


def from_itf(rows: tuple[Row, ...], itf: str) -> tuple[Row, ...]:
    """`rows` with the numbers an ITF states: a `height` row's thickness, a `resist` row's value and a
    `contact` row's value, for the default variant's rows whose layer the ITF names."""
    stack, out = read_itf(itf), []
    for r in rows:
        nums = r.nums
        if _default(r) and len(r.words) == 1:
            name = _name(r.words[0])
            if r.kind == "height" and "THICKNESS" in stack.get(f"CONDUCTOR {name}", {}):
                nums = (nums[0], _keep(nums[1], stack[f"CONDUCTOR {name}"]["THICKNESS"]))
            elif r.kind == "resist" and "RPSQ" in stack.get(f"CONDUCTOR {name}", {}):
                nums = (_keep(nums[0], stack[f"CONDUCTOR {name}"]["RPSQ"] * 1000),) + nums[1:]
            elif r.kind == "contact" and "RPV" in stack.get(f"VIA {name}", {}):
                nums = (_keep(nums[0], stack[f"VIA {name}"]["RPV"] * 1000),) + nums[1:]
        out.append(r._replace(nums=nums))
    return tuple(out)
