"""A rule deck written in Python, and any deck LayoutRack reads as such a
script (PLAN 4.6; SpiceRack's `sprack.Circuit`, `python -m sprack`).

    import layoutrack as lr

    d = lr.Deck("sky130", grid="0.005")
    met1, via, met2 = d.input(68, 20, "met1"), d.input(68, 44, "via"), d.input(69, 20, "met2")
    wide = (met1 - met1.size(dx="-1.5", dy="-1.5")).named("met1_wide")   # & | - ^: and or not xor
    d.width(met1, "0.14", id="met1.1", message="Metal1 width < 0.14")
    d.space(met1, 140, id="met1.2", metric="euclidean", touching_ok=True)  # an int is nm
    d.enclose(via, met1, "0.055", id="via.4a")
    d.connect(met1, met2, via=via)
    with d.switch("drc_variant", "full"):                                 # guards the checks inside
        d.space(wide, met1, "0.28", id="met1.3b")
    print(d.deck("rules"))                                                # or any dialect LayoutRack writes

The methods are made from the core's vocabulary (`_core.vocabulary()`,
generated from `src/core/schema.zig`), so they are exactly its ops and
option keys: every check kind is a method of `Deck`, every other op that
takes a layer is a method of `Node`, every option a keyword. Anything else
is a `TypeError` or `AttributeError` naming what there is. Options left out
stay unset. Lengths are strings in µm ("0.14", "0.2+1dbu") or ints in nm;
areas strings in µm² or ints in nm²; never a float.

`d.rules()` is the canonical `Rules`, made by the core reading the deck's
`rules` JSON, so a built deck and a read one compare equal field for field.
"""
from __future__ import annotations

import contextlib
import itertools
import json
import keyword
import re
from decimal import Decimal
from typing import Any

import layoutrack as lr
from . import _core

__all__ = ["Deck", "Node", "Text", "to_python", "python", "VOCABULARY"]

#: `{"ops": {op: {"inputs", "check", "positional", "required", "options"}}, "words", "stages"}`;
#: an op's `options` are the keys it allows, `required` the ones a node must carry.
VOCABULARY: dict = json.loads(_core.vocabulary())
_OPS: dict = VOCABULARY["ops"]
_WORDS: dict = VOCABULARY["words"]
# Keys some op writes by position (`gds` layer, datatype): only those ops take them.
_POSITIONAL = {k for i in _OPS.values() for k in i["positional"]}
# Ops with a method of their own name elsewhere: drawn layers are `input`, source
# text kept as it is is `code`, a named layer is `ref`.
_RENAMED = {"gds": "input", "opaque": "code", "ref": "ref"}
# Values a method takes by position after its layers, for ops with no positional keys.
_ARGS = {"size": ("dx", "dy", "corner"), "with_area": ("cmp", "value")}
# The boolean ops as operators, with Python's precedence (`-` binds tighter than `&`, `^`, `|`).
_INFIX = {"or": ("|", 1), "xor": ("^", 2), "and": ("&", 3), "not": ("-", 4)}
_ATOM = 9
_CHECK_KW = ("id", "message", "stage", "source")


class Text(str):
    """A deck or a script as text, with the report of how it was made."""
    report: lr.Report

    def __new__(cls, text: str, report: lr.Report):
        self = super().__new__(cls, text)
        self.report = report
        return self


def _args(op: str) -> tuple[str, ...]:
    info = _OPS[op]
    return tuple(info["positional"]) or _ARGS.get(op, ("value",) if info["check"] else ())


def _keys(op: str) -> set[str]:
    """The option keywords of `op`'s method."""
    own = set(_OPS[op]["positional"]) | set(_OPS[op]["required"])
    return {k for k in _OPS[op]["options"] if k not in _POSITIONAL} | own


def _nm(n: int, places: int) -> str:
    """`n` nm (nm² for `places` 6) as an exact µm (µm²) string: 140 -> "0.14"."""
    return format(Decimal(n).scaleb(-places).normalize(), "f")


def _count(method: str, v: Any) -> str:
    """A selector's count range as the text `min..max` or `min..`: from that text or `(min, max)`."""
    if isinstance(v, (tuple, list)) and len(v) == 2:
        lo, hi = v
        ok = all(isinstance(x, int) and not isinstance(x, bool) for x in (lo,) + (() if hi is None else (hi,)))
        v = f"{lo}.." + ("" if hi is None else str(hi)) if ok else v
    m = re.fullmatch(r"(\d+)\.\.(\d*)", v) if isinstance(v, str) else None
    if not m or (m[2] and int(m[2]) < int(m[1])):
        raise TypeError(f"{method}: count is (min, max) or (min, None) or \"min..max\" or \"min..\" "
                        f"(max included), not {v!r}")
    return v


def _value(method: str, key: str, typ: str, v: Any) -> Any:
    """`v` as the `rules` JSON holds an option of type `typ`."""
    if key == "count":
        return _count(method, v)
    is_int = isinstance(v, int) and not isinstance(v, bool)
    if isinstance(v, float):
        raise TypeError(f"{method}: {key}={v!r} is a float, and floats are inexact: "
                        f"give a string (\"0.14\", in µm) or an int in nm")
    if typ in ("length", "area") and (is_int or isinstance(v, str)):
        return _nm(v, 3 if typ == "length" else 6) if is_int else v
    if (typ == "int" and is_int) or (typ == "flag" and isinstance(v, bool)):
        return v
    if typ == "name" and isinstance(v, (str, Node)):
        v = _name(method, v)
        if _WORDS.get(key) and v not in _WORDS[key]:
            raise ValueError(f"{method}: {key} is one of {', '.join(_WORDS[key])}, not {v!r}")
        return v
    want = {"length": "a string in µm or an int in nm", "area": "a string in µm² or an int in nm²",
            "int": "an int", "flag": "True or False", "name": "a string"}[typ]
    raise TypeError(f"{method}: {key} is {want}, not {v!r}")


def _name(method: str, x: Any) -> str:
    """A layer's name: the string given, or the name of a named `Node`."""
    if isinstance(x, Node):
        if not isinstance(x.tree, str):
            raise TypeError(f"{method}: this layer has no name; give it one with .named(...)")
        return x.tree
    if not isinstance(x, str):
        raise TypeError(f"{method}: a layer or its name, not {x!r}")
    return x


class Node:
    """A layer expression of a `Deck`: `& | - ^` are and, or, not and xor;
    the other ops are methods (`.size(dx="0.1", dy="0.1")`, `.holes()`),
    and `.named(name)` makes it a layer of the rule set."""
    __slots__ = ("deck", "tree")

    def __init__(self, deck: Deck, tree: Any):
        self.deck, self.tree = deck, tree  # tree: the `rules` JSON form

    def named(self, name: str, *, purpose: str = "", aliases: tuple[str, ...] = ()) -> Node:
        """This expression as the rule set's layer `name`; returns a reference to it."""
        return self.deck._layer(name, self.tree, purpose, aliases)

    def __and__(self, other: Node) -> Node:
        return self.deck._op("and", (self, other), {})

    def __or__(self, other: Node) -> Node:
        return self.deck._op("or", (self, other), {})

    def __sub__(self, other: Node) -> Node:
        return self.deck._op("not", (self, other), {})

    def __xor__(self, other: Node) -> Node:
        return self.deck._op("xor", (self, other), {})

    def __getattr__(self, attr: str):
        if attr.startswith("__"):
            raise AttributeError(attr)
        ops = sorted(op for op in _OPS if hasattr(Node, op))
        raise AttributeError(f"a layer has no op {attr!r}; it has: {', '.join(ops)} (and & | - ^), named")

    def __repr__(self) -> str:
        return f"Node({json.dumps(self.tree)})"


class Deck:
    """A canonical rule set, built call by call (see the module's doc)."""

    def __init__(self, name: str, *, grid: str | int | None = None, dbu_nm: str | int | None = None,
                 grid_nm: str | int | None = None):
        """`grid` (µm) and `dbu_nm` are the database unit; `grid_nm` is the layout grid the
        checks assume (Rules.grid_nm, e.g. sky130's 5), exact, or None when unknown."""
        self.name = name
        if isinstance(grid_nm, (float, bool)) or not isinstance(grid_nm, (str, int, type(None))):
            raise TypeError(f"Deck: grid_nm is a string or an int, in nm, not {grid_nm!r} (floats are inexact)")
        self.grid_nm = None if grid_nm is None else str(grid_nm)
        if isinstance(dbu_nm, (float, bool)) or not isinstance(dbu_nm, (str, int, type(None))):
            raise TypeError(f"Deck: dbu_nm is a string or an int, in nm, not {dbu_nm!r} (floats are inexact)")
        dbu = None if dbu_nm is None else Decimal(str(dbu_nm))
        if grid is not None:  # the grid in µm is the database unit in nm
            g = Decimal(_value("Deck", "grid", "length", grid)).scaleb(3)
            if dbu is not None and g != dbu:
                raise ValueError(f"Deck: grid {grid!r} is {g} nm, but dbu_nm is {dbu_nm!r}")
            dbu = g
        dbu = Decimal(1) if dbu is None else dbu.normalize()
        self.dbu_nm = int(dbu) if dbu == dbu.to_integral_value() else float(dbu)
        self._layers: list[dict] = []
        self._checks: list[dict] = []
        self._connects: list[dict] = []
        self._devices: list[dict] = []
        self._switches: dict[str, dict] = {}
        self._fixed: set[str] = set()      # switches declared by `declare_switch`
        self._conds: list[list] = []       # the `switch` blocks open now

    # ---------------------------------------------------------------- layers

    def input(self, layer: int, datatype: int, name: str | None = None, *,
              purpose: str = "", aliases: tuple[str, ...] = (), **options) -> Node:
        """A drawn layer, by its GDS pair; named `name` when given."""
        n = self._op("gds", (layer, datatype), options, method="input")
        return n.named(name, purpose=purpose, aliases=aliases) if name is not None else n

    def ref(self, name: str) -> Node:
        """The layer named `name`, defined or yet to be."""
        return Node(self, _name("ref", name))

    def code(self, text: str, dialect: str, *layers: Node, **options) -> Node:
        """Source text kept as it is, in `dialect`, reading `layers`: an `opaque` node. A deck
        written in the same dialect gets the text back unchanged; `file=` and `line=` say where it was."""
        if dialect not in lr.DIALECTS:
            raise ValueError(f"code: unknown dialect {dialect!r}; known: {', '.join(lr.DIALECTS)}")
        return self._op("opaque", layers, {"what": text, "language": dialect, **options}, method="code")

    # ---------------------------------------------------------- the rest of it

    def connect(self, a: Node | str, b: Node | str, via: Node | str | None = None, *,
                kind: str = "hard", line: int | None = None) -> None:
        """Join layers directly or through a cut. For a global connection, `b` names the net."""
        self._connects.append({"a": _name("connect", a), "b": _name("connect", b),
                               "via": None if via is None else _name("connect", via),
                               "kind": kind, "line": 0 if line is None else line})

    def device(self, spice_name: str, seed: Node | str, terminals: dict | None = None,
               params: dict | None = None, *, cls: str = "", options: dict | None = None) -> None:
        """A device recognised on `seed`, extracted as `spice_name` (SpiceRack's name);
        `terminals` maps a terminal to a layer, `params` a parameter to how it is measured."""
        for k, v in (params or {}).items():
            if not isinstance(v, str):
                raise TypeError(f"device: param {k!r} is a string, not {v!r}")
        self._devices.append({"name": spice_name, "seed": _name("device", seed),
                              "terminals": {k: _name("device", v) for k, v in (terminals or {}).items()},
                              "params": dict(params or {}), "class": cls or None, "options": dict(options or {})})

    def declare_switch(self, name: str, values, default: str | None = None) -> None:
        """A deck variant and the values it can take; `default` is the first unless given."""
        values = list(values)
        default = values[0] if default is None and values else default
        if name in self._switches:
            raise ValueError(f"declare_switch: {name!r} is declared already")
        if default not in values:
            raise ValueError(f"declare_switch: the default {default!r} is not one of {values}")
        self._switches[name] = {"name": name, "values": values, "default": default}
        self._fixed.add(name)

    @contextlib.contextmanager
    def switch(self, name: str, *values: str):
        """The checks made inside apply only when switch `name` has one of `values`.
        A switch not declared is declared by its uses, its first value the default."""
        sw = self._switches.get(name)
        if sw is None:
            if not values:
                raise TypeError(f"switch: {name!r} is not declared, so it needs its values")
            sw = self._switches[name] = {"name": name, "values": [], "default": values[0]}
        for v in values:
            if v not in sw["values"]:
                if name in self._fixed:
                    raise ValueError(f"switch: {v!r} is not a value of {name!r}: {sw['values']}")
                sw["values"].append(v)
        self._conds.append([name, list(values)])
        try:
            yield
        finally:
            self._conds.pop()

    def rules(self) -> lr.Rules:
        """The canonical rule set. Raises ValueError if the core cannot read it."""
        doc = {"format": "layoutrack-rules", "version": 1, "dbu_nm": self.dbu_nm, "grid_nm": self.grid_nm,
               "layers": self._layers, "checks": self._checks, "connects": self._connects,
               "devices": self._devices, "stack": None, "switches": list(self._switches.values())}
        rules, report = lr.read("rules", json.dumps(doc))
        if report.errors:
            raise ValueError("not a canonical rule set:\n" + "\n".join(map(str, report.errors)))
        return rules

    def deck(self, dialect: str, *, strict: bool = True, stages: tuple[str, ...] | None = None) -> Text:
        """The deck in `dialect`. Raises `lr.Unsupported` if the report has an
        error; `strict=False` returns the text anyway, the report as `.report`."""
        text, report = lr.write(dialect, self.rules(), stages=stages)
        if strict and report.errors:
            raise lr.Unsupported("\n".join(map(str, report.errors)))
        return Text(text, report)

    def __getattr__(self, attr: str):
        if attr.startswith("__"):
            raise AttributeError(attr)
        kinds = sorted(op for op, i in _OPS.items() if i["check"])
        sources = sorted(_RENAMED.get(op, op) for op, i in _OPS.items() if i["inputs"][0] == 0)
        raise AttributeError(f"a Deck has no {attr!r}. Check kinds: {', '.join(kinds)}. "
                             f"Layers: {', '.join(sources)}, then their ops (Node). "
                             "Also: code, connect, device, switch, declare_switch, rules, deck")

    # ---- private ----

    def _layer(self, name: str, tree: Any, purpose: str, aliases) -> Node:
        if not isinstance(name, str) or not name:
            raise TypeError(f"named: a layer's name is a non-empty string, not {name!r}")
        if any(l["name"] == name for l in self._layers):
            raise ValueError(f"named: the deck has a layer {name!r} already")
        self._layers.append({"name": name, "expr": tree, "purpose": purpose,
                             "aliases": [_name("named", a) for a in aliases]})
        return Node(self, name)

    def _op(self, op: str, args: tuple, options: dict, method: str | None = None) -> Node:
        """The node `op(inputs..., values..., **options)`: layers first, then
        the values `_args(op)` names, then keywords."""
        method = method or op
        info = _OPS[op]
        n = next((i for i, a in enumerate(args) if not isinstance(a, Node)), len(args))
        inputs, values = args[:n], args[n:]
        if any(isinstance(v, Node) for v in values):
            raise TypeError(f"{method}: the layers come first, then the values")
        lo, hi = info["inputs"]
        if len(inputs) < lo or (hi is not None and len(inputs) > hi):
            want = f"{lo}" if lo == hi else f"{lo} or more" if hi is None else f"{lo} to {hi}"
            raise TypeError(f"{method} takes {want} layers, got {len(inputs)}")
        names = _args(op)
        if len(values) > len(names):
            raise TypeError(f"{method} takes {len(names)} values after its layers"
                            + (f" ({', '.join(names)})" if names else "") + f", got {len(values)}")
        opts = dict(options)
        for k, v in zip(names, values):
            if k in opts:
                raise TypeError(f"{method} got {k!r} twice")
            opts[k] = v
        valid = _keys(op)
        for k in opts:
            if k not in valid:
                extra = _CHECK_KW if info["check"] else ()
                raise TypeError(f"{method} has no {k!r}; it has: {', '.join(sorted(valid | set(extra)))}")
        opts = {k: _value(method, k, info["options"][k], v) for k, v in opts.items() if v is not None}
        missing = [k for k in info["required"] if k not in opts]
        if missing:
            raise TypeError(f"{method} needs {', '.join(missing)}; it has: {', '.join(sorted(valid))}")
        for i in inputs:
            if i.deck is not self:
                raise ValueError(f"{method}: a layer of another Deck")
        pos = [opts.pop(k) for k in info["positional"]]
        return Node(self, [op, *(i.tree for i in inputs), *pos, *([opts] if opts else [])])

    def _check(self, op: str, args: tuple, options: dict) -> None:
        kw = dict(options)
        rid, message, stage = kw.pop("id", None), kw.pop("message", ""), kw.pop("stage", "drc")
        if not isinstance(rid, str) or not rid:
            raise TypeError(f"{op} needs id=, the rule's id (\"met1.1\")")
        if not isinstance(message, str):
            raise TypeError(f"{op}: message is a string, not {message!r}")
        if stage not in VOCABULARY["stages"]:
            raise ValueError(f"{op}: stage is one of {', '.join(VOCABULARY['stages'])}, not {stage!r}")
        source = kw.pop("source", ("", 0))
        tree = self._op(op, args, kw).tree
        self._checks.append({"id": rid, "stage": stage, "message": message, "expr": tree, "source": source,
                             "condition": [[n, list(v)] for n, v in self._conds]})


def _check_method(op: str):
    def method(self: Deck, *args, **options) -> None:
        return self._check(op, args, options)
    method.__name__ = method.__qualname__ = op
    method.__doc__ = (f"A `{op}` check: `d.{op}(*layers, value, id=..., message=\"\", stage=\"drc\", "
                      f"source=(file, line), **options)`. Options: {', '.join(sorted(_keys(op)))}.")
    return method


def _layer_method(op: str):
    def method(self: Node, *args, **options) -> Node:
        return self.deck._op(op, (self, *args), options)
    method.__name__ = method.__qualname__ = op
    method.__doc__ = f"`{op}` of this layer (and any further layers given first). Options: {', '.join(sorted(_keys(op)))}."
    return method


def _source_method(op: str):
    def method(self: Deck, *args, **options) -> Node:
        return self._op(op, args, options)
    method.__name__ = method.__qualname__ = op
    method.__doc__ = f"The `{op}` layer: `d.{op}({', '.join(_args(op))})`."
    return method


for _op_name, _info in _OPS.items():
    if _info["check"]:
        setattr(Deck, _op_name, _check_method(_op_name))
    elif _info["inputs"][0] >= 1:
        setattr(Node, _op_name, _layer_method(_op_name))
    elif _op_name not in _RENAMED:
        setattr(Deck, _op_name, _source_method(_op_name))


# --------------------------------------------------------------- to_python

def to_python(text: str, dialect: str, *, name: str = "deck", **read_kwargs) -> Text:
    """A deck in any dialect LayoutRack reads as a flat script of `Deck` calls
    that rebuilds the same canonical rule set; `.report` is what reading said.
    `read_kwargs` go to `lr.read` (`layer_names`, `rc`)."""
    rules, report = lr.read(dialect, text, **read_kwargs)
    return Text(python(rules, dialect, name), report)


def python(rules: lr.Rules, dialect: str = "rules", name: str = "deck") -> str:
    """`rules` as a script: `d = lr.Deck(...)`, then one call per layer,
    switch, check, connect and device, in the rule set's order. Names are
    kept exactly, numbers are exact strings; source kept as text is `d.code`
    in its own dialect (`dialect` is where the rules were read from)."""
    var: dict[str, str] = {}

    def lit(v: Any) -> str:
        if isinstance(v, str):
            return json.dumps(v, ensure_ascii=False)
        if isinstance(v, (list, tuple)):
            return "(" + ", ".join(map(lit, v)) + ("," if len(v) == 1 else "") + ")"
        if isinstance(v, dict):
            return "{" + ", ".join(f"{lit(k)}: {lit(x)}" for k, x in v.items()) + "}"
        return repr(v)

    def ref(n: str) -> str:
        return var.get(n) or f"d.ref({lit(n)})"

    def parts(t: list) -> tuple[str, list, list, dict]:
        op, rest = t[0], t[1:]
        opts = rest.pop() if rest and isinstance(rest[-1], dict) else {}
        npos = len(_OPS[op]["positional"])
        return op, rest[:len(rest) - npos], rest[len(rest) - npos:], dict(opts)

    def expr(t: Any, prec: int = 0) -> str:
        if isinstance(t, str):
            return ref(t)
        op, inputs, pos, opts = parts(t)
        if op == "gds":
            s = f"d.input({', '.join(map(lit, pos))}" + "".join(f", {k}={lit(v)}" for k, v in opts.items()) + ")"
        elif op == "opaque":
            rest = {k: v for k, v in opts.items() if k not in ("what", "language")}
            s = (f"d.code({lit(opts['what'])}, {lit(opts['language'])}" + "".join(f", {expr(x)}" for x in inputs)
                 + "".join(f", {k}={lit(v)}" for k, v in rest.items()) + ")")
        elif op in _INFIX and not opts:
            sym, p = _INFIX[op]
            s = f" {sym} ".join(expr(x, p if i == 0 else p + 1) for i, x in enumerate(inputs))
            return f"({s})" if p < prec else s
        elif not inputs:
            s = f"d.{op}(" + ", ".join([lit(v) for v in pos] + [f"{k}={lit(v)}" for k, v in opts.items()]) + ")"
        else:
            args = [expr(x) for x in inputs[1:]] + [lit(v) for v in pos] + [f"{k}={lit(v)}" for k, v in opts.items()]
            call = f".{op}(" if not keyword.iskeyword(op) else f".__getattribute__({lit(op)})("
            s = expr(inputs[0], _ATOM) + call + ", ".join(args) + ")"
        return s

    def ident(n: str) -> str:
        s = re.sub(r"\W", "_", n)
        if not s.isidentifier() or keyword.iskeyword(s) or s in ("d", "lr"):
            s = "_" + s
        while s in var.values():
            s += "_"
        return s

    dbu = "" if rules.dbu_nm == 1 else f", dbu_nm={lit(rules.dbu_nm if isinstance(rules.dbu_nm, int) else repr(rules.dbu_nm))}"
    if rules.grid_nm is not None:
        dbu += f", grid_nm={lit(str(rules.grid_nm))}"
    out = ["import layoutrack as lr", "", f"d = lr.Deck({lit(name)}{dbu})", ""]
    for l in rules.layers:
        extra = (f", purpose={lit(l.purpose)}" if l.purpose else "") + (f", aliases={lit(l.aliases)}" if l.aliases else "")
        if isinstance(l.expr, list) and l.expr[0] == "gds" and len(l.expr) == 3:
            rhs = f"d.input({l.expr[1]}, {l.expr[2]}, {lit(l.name)}{extra})"
        else:
            rhs = f"{expr(l.expr, _ATOM)}.named({lit(l.name)}{extra})"
        var[l.name] = ident(l.name)
        out.append(f"{var[l.name]} = {rhs}")
    if rules.switches:
        out.append("")
    for s in rules.switches:
        out.append(f"d.declare_switch({lit(s['name'])}, {lit(s['values'])}, {lit(s['default'])})")
    for cond, group in itertools.groupby(rules.checks, key=lambda c: c.condition):
        out.append("")
        pad = "    " if cond else ""
        if cond:
            out.append("with " + ", ".join(f"d.switch({', '.join(map(lit, (n, *v)))})" for n, v in cond) + ":")
        for c in group:
            op, inputs, _, opts = parts(c.expr)
            args = [expr(x) for x in inputs] + ([lit(opts.pop("value"))] if "value" in opts else [])
            args.append(f"id={lit(c.id)}")
            args += [f"message={lit(c.message)}"] if c.message else []
            if c.source and c.source != ("", 0):
                args.append(f"source={lit(c.source)}")
            args += [f"stage={lit(c.stage)}"] if c.stage != "drc" else []
            args += [f"{k}={lit(v)}" for k, v in opts.items()]
            out.append(f"{pad}d.{op}({', '.join(args)})")
    if rules.connects:
        out.append("")
    for x in rules.connects:
        args = [ref(x.a), lit(x.b) if x.kind == "global" else ref(x.b)]
        if x.via is not None:
            args.append(f"via={ref(x.via)}")
        if x.kind != "hard":
            args.append(f"kind={lit(x.kind)}")
        if x.line:
            args.append(f"line={x.line}")
        out.append(f"d.connect({', '.join(args)})")
    if rules.devices:
        out.append("")
    for dev in rules.devices:
        terms = "{" + ", ".join(f"{lit(k)}: {ref(v)}" for k, v in dev.terminals.items()) + "}"
        extra = (f", cls={lit(dev.cls)}" if dev.cls else "") + (f", options={lit(dev.options)}" if dev.options else "")
        out.append(f"d.device({lit(dev.name)}, {ref(dev.seed)}, terminals={terms}, params={lit(dev.params)}{extra})")
    return "\n".join(out) + "\n"
