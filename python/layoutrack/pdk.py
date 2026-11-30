"""Installed process kits and role-based access to their canonical design rules.

One pdks/<name>.json describes each kit. name, aliases and grid_nm identify it.
probes expand {root} and {name}. Optional default_probes precede these only for
an unconfigured root. All other paths are relative to the selected kit directory.
decks maps stage to tool to path. rules_sources contains ordered [dialect, path,
magicrc or null] alternatives. lef, lyp and cifoutput identify the layer sources.
roles binds non-portable role names to layers. local_interconnect identifies a
routing layer below metal1. derived defines additional canonical expressions.
magic_cell_paths and magic_density feed runs.job. layer_aliases adds names used by other files in the kit. drawn_as gives a
recognition type's emitted CIF layer when it shares a mask with another type.
rule_aliases preserves
the Magic id, KLayout id and evidence for each cross-deck rule correspondence.
"""
from __future__ import annotations

import glob
import json
import os
import re
from decimal import Decimal
from functools import cached_property
from pathlib import Path
from typing import Any, NamedTuple
from xml.parsers import expat

from . import LayoutRackError, Rules, read_file


ROLES = (
    "diff", "tap", "ndiff", "pdiff", "ntap", "ptap", "gate", "nwell", "pwell",
    "dnwell", "poly", "contact", "li", "via0", "metal1", "metal2", "metal3",
    "metal4", "metal5", "metal6", "metal7", "metal8", "metal9", "via1", "via2",
    "via3", "via4", "via5", "via6", "via7", "via8", "nimplant", "pimplant",
    "npc", "hvi", "poly_res", "urpm", "rpm", "mim_bottom", "mim_top", "mim_cut",
    "varactor", "boundary", "diff_contact", "tap_contact", "poly_contact",
)


class PdkLayer(NamedTuple):
    name: str
    gds: tuple[int, int] | None
    purpose: str
    aliases: tuple[str, ...]
    expr: Any
    source: str


class _Roles(dict):
    def __missing__(self, key):
        raise KeyError(f"Unavailable role {key!r}. Roles are {', '.join(ROLES)}")


def _drawn(name, pair, purpose, aliases, path, line):
    return PdkLayer(name, pair, purpose, aliases, ["gds", *pair], f"{path}:{line}")


def _lyp_layers(path):
    """Read group-members as well as top-level properties, retaining XML locations."""
    parser = expat.ParserCreate()
    properties = []
    entries = []
    chars = []

    def start(tag, attrs):
        chars.clear()
        if tag in ("properties", "group-members"):
            properties.append({})
        if tag == "source" and properties:
            properties[-1]["line"] = parser.CurrentLineNumber

    def end(tag):
        if properties and tag in ("source", "name"):
            properties[-1][tag] = "".join(chars).strip()
        if tag in ("properties", "group-members"):
            entries.append(properties.pop())

    parser.StartElementHandler = start
    parser.CharacterDataHandler = chars.append
    parser.EndElementHandler = end
    with path.open("rb") as stream:
        parser.ParseFile(stream)
    for entry in entries:
        match = re.fullmatch(r"(?:(.+?)\s+)?(\d+)/(\d+)(?:@.*)?", entry.get("source", ""))
        if not match:
            continue
        prefix, layer, datatype = match.groups()
        label = entry.get("name", "").partition(" - ")[0] or prefix or f"{layer}/{datatype}"
        # ASAP7 (ORFS) names a layer "19 / 0 M1 drawing": read it as M1.drawing.
        asap = re.fullmatch(r"\d+\s*/\s*\d+\s+(\S+)\s+(\w+)", label)
        if asap:
            label = f"{asap[1]}.{asap[2].lower()}"
        base, dot, purpose = label.rpartition(".")
        if not dot:
            base = label
            # gf180 uses underscore suffixes for the purpose.
            suffix = label.rsplit("_", 1)[-1].lower()
            purpose = suffix if suffix in ("label", "dummy", "slot", "res", "blk") else "drawing"
        name = base if dot and purpose == "drawing" else label
        aliases = (label,) if name != label else ()
        yield _drawn(name, (int(layer), int(datatype)), purpose, aliases, path, entry["line"])


def _cif_layers(path):
    section = style = ""
    name = ""
    for line, raw in enumerate(path.read_text().splitlines(), 1):
        words = raw.partition("#")[0].split()
        if not words:
            continue
        cmd, *args = words
        if cmd == "cifoutput":
            section = cmd
        elif cmd == "end":
            section = style = ""
        elif section == "cifoutput":
            if cmd == "style":
                style = args[0]
            elif style == "gdsii":
                if cmd in ("layer", "templayer"):
                    name = args[0] if cmd == "layer" else ""
                    label_only = len(args) == 1
                    purpose = "drawing"
                elif cmd == "labels" and name and label_only:
                    purpose = "pin" if args[-1] == "port" else "label"
                elif cmd == "calma" and name:
                    yield _drawn(name, tuple(map(int, args[:2])), purpose, (), path, line)


def _with_aliases(layer, names):
    return layer._replace(aliases=tuple(dict.fromkeys(
        n for n in (*layer.aliases, *names) if n != layer.name)))


def _deck_lines(path, includes, visited):
    if path in visited:
        return
    visited.add(path)
    for line, raw in enumerate(path.read_text().splitlines(), 1):
        yield (str(path), line), raw
        if includes:
            match = re.match(r"\s*#\s*%include\s+([^\s]+)", raw)
            if match:
                child = path.parent / match[1].strip("'\"")
                if child.is_file():
                    yield from _deck_lines(child.resolve(), True, visited)


class Pdk:
    """A resolved installation. Rules and layer tables are loaded on first use."""

    def __init__(self, manifest, root, manifest_file):
        self._manifest = manifest
        self._manifest_file = manifest_file
        self.root = str(root)
        self.name = manifest["name"]
        self.grid_nm = manifest["grid_nm"]

    def deck(self, stage, tool) -> str:
        decks = self._manifest["decks"]
        try:
            path = decks[stage][tool]
        except KeyError:
            pairs = ", ".join(f"({s}, {t})" for s, tools in decks.items() for t in tools)
            raise KeyError(f"No deck for ({stage}, {tool}); available pairs are {pairs}") from None
        result = Path(self.root, path)
        if not result.is_file():
            raise FileNotFoundError(result)
        return str(result)

    @property
    def magic_cell_paths(self) -> list[str]:
        """The Magic cell-library directories of the kit's rc (`runs.job(..., extra={"cell_paths": ...})`), existing ones only."""
        found = (Path(self.root, p) for p in self._manifest.get("magic_cell_paths", ()))
        return [str(p) for p in found if p.is_dir()]

    @property
    def magic_density(self) -> dict | None:
        """Magic density step, window and layer limits (`runs.job("magic", "density", ...)` extra `density`), or None."""
        return self._manifest.get("magic_density")

    def _fit(self, dialect, rules):
        """A KLayout deck says `1.dbu` of the layout it will run on; the manifest knows which (nm)."""
        dbu = self._manifest.get("dbu_nm")
        return rules._replace(dbu_nm=dbu) if dbu is not None and dialect == "klayout" else rules

    def optional(self, name) -> str | None:
        """A file the manifest lists under `optional` that lives outside the kit directory
        (ASAP7's reference manual, a layer map): the first existing match of its glob
        templates (`~` and `$VAR` expanded), else None."""
        for template in self._manifest.get("optional", {}).get(name, ()):
            for path in sorted(glob.glob(os.path.expandvars(os.path.expanduser(template)))):
                if Path(path).is_file():
                    return path
        return None

    @cached_property
    def _lef(self):
        path = Path(self.root, self._manifest["lef"])
        if not path.is_file():
            return ()
        declarations = {}
        for line, raw in enumerate(path.read_text().splitlines(), 1):
            match = re.match(r"^LAYER\s+(\S+)\s*$", raw, re.I)
            if match:
                declarations[match[1]] = line
        rules, _ = read_file("lef", str(path))
        return tuple((layer, f"{path}:{declarations[layer.name]}") for layer in rules.layers
                     if layer.name in declarations)

    @cached_property
    def _physical(self):
        layers = {}
        pairs = {}
        lyp = Path(self.root, self._manifest["lyp"])
        cif = Path(self.root, self._manifest.get("cifoutput", "-"))  # absent for kits with no Magic tech
        for read_layers, path in ((_lyp_layers, lyp), (_cif_layers, cif)):
            if path.is_file():
                for layer in read_layers(path):
                    primary = pairs.setdefault(layer.gds, layer.name)
                    if primary in layers:
                        layers[primary] = _with_aliases(layers[primary], (layer.name, *layer.aliases))
                    else:
                        layers[primary] = layer
        # Bare names can refer to a boundary with no distinct drawing purpose.
        for name, layer in list(layers.items()):
            if layer.purpose == "boundary" and name.endswith(".boundary"):
                base = name.rsplit(".", 1)[0]
                if base not in layers:
                    layers[base] = _with_aliases(layer._replace(name=base), (name,))
                    del layers[name]
        folded = {n.casefold(): l.name for l in layers.values() for n in (l.name, *l.aliases)}
        for name, aliases in self._manifest.get("layer_aliases", {}).items():
            spellings = (name, *aliases)
            primary = next((folded[n.casefold()] for n in spellings if n.casefold() in folded), None)
            if primary:
                layers[primary] = _with_aliases(layers[primary], spellings)
                folded.update({n.casefold(): primary for n in spellings})
        for layer, source in self._lef:
            primary = folded.get(layer.name.casefold())
            if primary:
                layers[primary] = _with_aliases(layers[primary], (layer.name,))
            else:
                layers[layer.name] = PdkLayer(layer.name, None, layer.purpose, (), layer.expr, source)
        return layers

    @staticmethod
    def _drawing_names(layers):
        return {layer.name: layer.gds for layer in layers.values()
                if layer.gds is not None and layer.purpose in ("drawing", "boundary")
                and (layer.purpose == "drawing" or "." not in layer.name)}

    def layer_names(self) -> dict[str, tuple[int, int]]:
        return self._drawing_names(self.layers)

    @cached_property
    def _selection(self):
        errors = []
        for dialect, rel, rc in self._manifest["rules_sources"]:
            path = Path(self.root, rel)
            rc = str(Path(self.root, rc)) if rc else None
            if not path.is_file() or (rc and not Path(rc).is_file()):
                errors.append(f"missing {path if not path.is_file() else rc}")
                continue
            try:
                # read_file loads the sibling <stem>.magicrc in the core.
                rules, report = read_file(dialect, str(path), layer_names=self._drawing_names(self._physical))
                rules = self._fit(dialect, rules)
            except (LayoutRackError, OSError, ValueError) as e:
                errors.append(f"{path}: {e}")
                continue
            if rules.checks:
                return (dialect, str(path), rc), rules
            errors.append(f"{path}: {report[0] if report else 'no checks'}")
        raise ValueError("No readable rules source. " + "\n".join(errors))

    @cached_property
    def _secondary_rules(self):
        """(rules, magic, source_kind) for the kit's other DRC sources: the KLayout deck, then the tech LEF."""
        found = []
        primary = Path(self.rules_source[1]).resolve()
        klayout = Path(self.root, self._manifest["decks"].get("drc", {}).get("klayout", "-"))
        lef = Path(self.root, self._manifest.get("lef", "-"))
        for dialect, path in (("klayout", klayout), ("lef", lef)):
            if not path.is_file() or (dialect == "klayout" and path.suffix != ".drc") or path.resolve() == primary or self.rules_source[0] == dialect:
                continue
            rd = self._manifest.get("secondary_rd", {}).get(dialect)
            try:
                rules, _ = read_file(dialect, str(path), layer_names=self.layer_names(), **({"rd": rd} if rd else {}))
                rules = self._fit(dialect, rules)
            except (LayoutRackError, OSError, ValueError):
                continue
            if rules.checks:
                found.append((rules, False, dialect))
        return tuple(found)

    def _documented(self, kind, roles, device, sides):
        """A value published in the kit's own rule documentation that no kit file states."""
        # Rows list roles in call order; enclose queries hold (inner, outer).
        called = roles[::-1] if kind == "enclose" else roles
        for row in self._manifest.get("documented", ()):
            if (row["kind"], tuple(row["roles"]), row.get("device")) == (kind, called, device) and (
                    kind != "enclose" or row.get("sides", "all") == sides):
                return Answer(row["nm"], row["rule_id"], row["source"], 0, (), {}, (), False, "documented")
        return None

    @property
    def rules_source(self) -> tuple:
        return self._selection[0]

    @cached_property
    def _named_rules(self):
        # Some GDS inputs exist only in the rule deck. Discover their names
        # once, then use the complete public name map on the final read.
        names = self.layer_names()
        if names == self._drawing_names(self._physical):
            return self._selection[1]
        dialect, path, _ = self.rules_source
        return self._fit(dialect, read_file(dialect, path, layer_names=names)[0])

    def rules(self) -> Rules:
        return self._named_rules

    @cached_property
    def layers(self) -> dict[str, PdkLayer]:
        layers = self._physical.copy()
        folded = {n.casefold(): l.name for l in layers.values() for n in (l.name, *l.aliases)}
        rules = self._selection[1]
        dialect, path, _ = self.rules_source
        # Layer records have no source field. Locate their declarations in the deck;
        # for anonymous type sets, their first use in a canonical check is a location.
        declarations, references, masks = {}, {}, {}
        section = ""
        for location, raw in _deck_lines(Path(path), dialect == "klayout", set()):
            words = raw.partition("#")[0].split()
            if not words:
                continue
            for word in words:
                references.setdefault(word, location)
            if words[0] in ("types", "aliases", "end"):
                section = words[0]
            elif section == "types" and len(words) >= 2:
                for name in words[1].split(","):
                    declarations.setdefault(name, location)
            elif section == "aliases":
                declarations.setdefault(words[0], location)
            elif words[0] in ("layer", "templayer", "LAYER") and len(words) > 1:
                declarations.setdefault(words[1], location)
            elif len(words) > 2 and words[1] == "=":
                declarations.setdefault(words[0], location)
                # The reader can name the result of a helper call ps.N after its
                # local variable. Recover the deck spelling and actual input line.
                match = re.match(r"\s*(\w+)\s*=\s*(?:input|get_polygons|labels)\s*\(\s*(\d+)\s*,\s*(\d+)\s*\)", raw)
                if match:
                    masks.setdefault((int(match[2]), int(match[3])), (match[1], location))
        first_use = {}
        for check in rules.checks:
            for name in check.layers:
                first_use.setdefault(name, check.source)
            for name in check.options.values():
                if isinstance(name, str):
                    first_use.setdefault(name, check.source)
        pairs = {l.gds: l.name for l in layers.values() if l.gds is not None}
        for layer in rules.layers:
            names = (layer.name, *layer.aliases)
            pair = tuple(layer.expr[1:]) if layer.expr[:1] == ["gds"] else None
            primary = pairs.get(pair)
            if pair in masks:
                alias, source = masks[pair]
                names = (*names, alias)
                if primary is None:
                    primary = pairs[pair] = alias
                    layers[alias] = _drawn(alias, pair, layer.purpose, (), *source)
            if primary is None and dialect != "klayout":
                primary = next((folded[n.casefold()] for n in names if n.casefold() in folded), None)
            if primary:
                layers[primary] = _with_aliases(layers[primary], names)
            else:
                source = next((declarations[n] for n in names if n in declarations), None)
                source = source or first_use.get(layer.name) or references.get(layer.name)
                if source and source[1]:
                    layers[layer.name] = PdkLayer(layer.name, pair, layer.purpose or
                                                  ("drawing" if pair else "derived"),
                                                  layer.aliases, layer.expr, f"{source[0]}:{source[1]}")
        for name, output in self._manifest.get("drawn_as", {}).items():
            if name in layers and output.casefold() in folded:
                mask = layers[folded[output.casefold()]]
                layers[name] = layers[name]._replace(gds=mask.gds)
        manifest_lines = self._manifest_file.read_text().splitlines()
        for name, expr in self._manifest.get("derived", {}).items():
            if name not in layers:
                line = next(i for i, text in enumerate(manifest_lines, 1)
                            if text.strip().startswith(f'"{name}": ['))
                layers[name] = PdkLayer(name, None, "derived", (), expr, f"{self._manifest_file}:{line}")
        return layers

    @cached_property
    def _layer_index(self):
        index = {a.casefold(): layer for layer in self.layers.values() for a in layer.aliases}
        index.update({n.casefold(): layer for n, layer in self.layers.items()})
        return index

    def layer(self, name_or_alias) -> PdkLayer:
        if name_or_alias in self.layers:
            return self.layers[name_or_alias]
        return self._layer_index[name_or_alias.casefold()]

    @cached_property
    def _role_map(self):
        roles, origins, members = _Roles(), {}, {}

        def assign(role, name, origin):
            # A manifest role may list several layers (a Magic type set); roles
            # names the first and role_members all of them.
            names = [name] if isinstance(name, str) else name
            members[role] = [self.layer(n).name for n in names]
            roles[role] = members[role][0]
            origins[role] = origin

        definitions = {layer.name for layer in self.rules().layers}
        for role, name in self._manifest["roles"].items():
            if all(n.casefold() in self._layer_index for n in ([name] if isinstance(name, str) else name)):
                derived = role in ("gate", "ndiff", "pdiff", "ntap", "ptap") and name in definitions
                assign(role, name, "rules" if derived else "manifest")
        # Magic declares the doped diffusion/tap recognition types and varactors.
        for role, names in (("ndiff", ("ndiff",)), ("pdiff", ("pdiff",)),
                            ("ntap", ("ntap", "nsd")), ("ptap", ("ptap", "psd")),
                            ("varactor", ("varactor",))):
            if role not in roles:
                for name in names:
                    if name in self._layer_index:
                        assign(role, name, "rules")
                        break
        metal = 0
        below = pending_cut = None
        local = self._manifest.get("local_interconnect")
        for layer, _ in self._lef:
            if layer.purpose == "cut":
                pending_cut = layer.name
            elif layer.purpose == "routing":
                if layer.name == local:
                    assign("li", layer.name, "lef")
                else:
                    metal += 1
                    # ASAP7's tenth routing layer is its pad: outside the role vocabulary.
                    if f"metal{metal}" in ROLES:
                        assign(f"metal{metal}", layer.name, "lef")
                    if pending_cut and below:
                        if f"via{metal - 1}" in ROLES:
                            assign(f"via{metal - 1}", pending_cut, "lef")
                    elif pending_cut:
                        assign("contact", pending_cut, "lef")
                below, pending_cut = layer.name, None
        return roles, origins, members

    @property
    def roles(self) -> dict[str, str]:
        return self._role_map[0]

    @property
    def role_members(self) -> dict[str, list[str]]:
        return self._role_map[2]

    @cached_property
    def report(self) -> tuple[str, ...]:
        """Rows for cut roles whose layer has no GDS pair in the kit's layer table."""
        pairs = {l.gds for l in self._physical.values() if l.gds is not None}
        return tuple(f"{role}: layer {self.roles[role]!r} has no GDS pair in the layer table"
                     for role in self.roles
                     if (role == "contact" or re.fullmatch(r"via\d", role))
                     and self.layer(self.roles[role]).gds not in pairs)

    @property
    def role_origins(self) -> dict[str, str]:
        return self._role_map[1]

    def query(self) -> _Query:
        return _Query(self)

    def nets(self, library: str | None = None) -> tuple[dict, ...]:
        """ERC net classes (`Rules.net_classes` rows: pattern, kind, voltage) of one standard-cell
        library of the kit, by default the first the manifest lists. The manifest's `source`
        says which PDK file each came from."""
        rows = self._manifest.get("nets", ())
        library = library or (rows[0]["library"] if rows else None)
        return tuple({k: r[k] for k in ("pattern", "kind", "voltage")} for r in rows
                     if r["library"] == library)

    def device_ratings(self) -> tuple[dict, ...]:
        """ERC device ratings (`Rules.device_ratings` rows: spice_name, v_gate_max, v_ds_max, in
        volts as strings, None when the PDK does not say)."""
        return tuple({k: r[k] for k in ("spice_name", "v_gate_max", "v_ds_max")}
                     for r in self._manifest.get("device_ratings", ()))


def pdk(name, root=None) -> Pdk:
    """Resolve a kit by manifest name or alias, in an explicit, env or default root."""
    manifests = Path(__file__).with_name("pdks")
    known = []
    for file in sorted(manifests.glob("*.json")):
        manifest = json.loads(file.read_text())
        canonical = manifest["name"]
        known.append(canonical)
        if name.casefold() not in {s.casefold() for s in (canonical, *manifest["aliases"])}:
            continue
        env_probes = manifest.get("env_probes")
        if env_probes is not None:
            # A kit that is itself a platform directory (ORFS asap7): `root` is that directory,
            # else the first template whose environment variables are all set.
            paths = [Path(root).expanduser().absolute()] if root is not None else [
                Path(t.format_map(os.environ)).expanduser().absolute() for t in env_probes
                if all(v in os.environ for v in re.findall(r"{(\w+)}", t))]
            hint = " Set " + " or ".join(sorted({v for t in env_probes for v in re.findall(r"{(\w+)}", t)})) + \
                " or pass root=" if root is None and not paths else ""
        else:
            base = os.environ.get("PDK_ROOT") if root is None else root
            probes = ([] if base else manifest.get("default_probes", [])) + manifest["probes"]
            paths = [Path(p.format(root=base or "~/.volare", name=canonical)).expanduser().absolute()
                     for p in probes]
            hint = ""
        for path in paths:
            if path.is_dir():
                return Pdk(manifest, path, file)
        raise FileNotFoundError(f"{canonical} not installed. Probed " + ", ".join(map(str, paths)) + hint)
    raise KeyError(f"Unknown PDK {name!r}. Available kits are {', '.join(known)}")



# Role queries


class Answer(NamedTuple):
    nm: int | str
    rule_id: str
    file: str
    line: int
    condition: tuple
    options: dict
    candidates: tuple["Answer", ...]
    approximated: bool
    source_kind: str = "primary"


class CutArray(NamedTuple):
    size: Answer
    space: Answer
    border: Answer
    source: str
    candidates: tuple["CutArray", ...] = ()


class DeviceLimits(NamedTuple):
    min_w: Answer
    min_l: Answer
    source: str


class RoleConnect(NamedTuple):
    """Two conductors joined through a cut (or touching, cut None).

    lower and upper are role names; a layer with no role keeps the deck's own
    layer name (so `padl` or `ldndiff` can appear). cut is a role, or the deck
    name when it has none. rule_id is None: connectivity statements carry no id."""
    lower: str
    upper: str
    cut: str | None
    rule_id: str | None
    file: str
    line: int
    source_kind: str


_STACK = ("poly", "ndiff", "pdiff", "ntap", "ptap", "diff", "tap", "li",
          *(f"metal{i}" for i in range(1, 10)))
_CUTS = ("contact", "mim_cut", *(f"via{i}" for i in range(9)))


def _exact_spacing(check):
    # A Magic edge rule is exactly a spacing when it only measures the distance
    # between its two type sets: no far-side exemption (ok_types), no corner
    # exception (corner_types) and no overhang measurement.
    options = check.options
    return not (options.get("ok_types") or options.get("corner_types") or options.get("overhang"))


def _answer(check, kind=None, source_kind="primary"):
    value = check.value
    if isinstance(value, str):
        # Canonical fractional values use microns (square microns for area).
        quantity = Decimal(value) * (1_000_000 if check.kind == "area" else 1000)
        value = int(quantity) if quantity == quantity.to_integral() else format(quantity.normalize(), "f")
    file, line = check.source or ("", 0)
    approximated = bool(check.options.get("approximated", False)) or (
        kind == "space" and check.kind == "edge_rule" and not _exact_spacing(check))
    return Answer(value, check.id, file, line, check.condition, dict(check.options), (), approximated, source_kind)


def _governing(checks, kind=None, source_kind="primary"):
    # A rule id may label several statements (diff/tap.19): each is a candidate,
    # the largest value answers, the first in file order on ties.
    candidates = tuple(_answer(c, kind, source_kind) for c in checks)
    if candidates:
        best = max(candidates, key=lambda a: Decimal(a.nm))
        return best._replace(candidates=candidates)
    return None


def _operands(check):
    # Inline expressions have an empty string in the summary's layers slot.
    inputs = check.expr[1:] if isinstance(check.expr, list) else ()
    return tuple(name or inputs[i] for i, name in enumerate(check.layers))


def _minimum(check):
    return (check.stage == "drc" and check.value is not None
            and check.options.get("cmp", "lt") in ("lt", "le", "ne"))


def _directional(check):
    options = check.options
    rect = str(options.get("rect_filter", "")).replace(",", " ").split()
    return options.get("directional") or any(s in rect for s in (
        "one_side", "two_sides", "two_connected_sides", "two_opposite_sides"))


class _Query:
    def __init__(self, pdk, rules=None, magic=None, source_kind="primary"):
        self.pdk = pdk
        self.source_kind = source_kind
        self.rules = rules or pdk.rules()
        self.magic = pdk.rules_source[0] == "magic" if magic is None else magic
        self.layers = {name: layer for layer in self.rules.layers
                       for name in (layer.name, *layer.aliases)}
        self._identities = {}
        self._membership = {}
        # A role listing several layers matches any of them; role_layers keeps the first.
        self.role_members = {role: [pdk.layer(n) for n in names] for role, names in pdk.role_members.items()}
        self.role_layers = {role: layers[0] for role, layers in self.role_members.items()}
        self._device_cache = {}
        self.seeds = {part for d in self.rules.devices if d.cls.startswith("mos")
                      for part in self._members(d.seed)}

    def _members(self, name, seen=frozenset()):
        """Named physical types in a Magic type set, before lowering to masks."""
        if isinstance(name, list) and len(name) >= 2 and name[0] != "gds":
            children = name[1:] if name[0] in ("or", "and") else name[1:2]
            return frozenset().union(*(self._members(n, seen) for n in children))
        if not isinstance(name, str) or name in seen:
            return frozenset()
        if name in self._membership:
            return self._membership[name]
        layer = self.layers.get(name)
        expr = layer.expr if layer else None
        if isinstance(expr, str):
            result = self._members(expr, seen | {name})
        elif isinstance(expr, list) and expr[:1] == ["or"] and isinstance(expr[1], str):
            result = frozenset().union(*(self._members(n, seen | {name}) for n in expr[1:]))
        elif isinstance(expr, list) and expr[:1] == ["ref"]:
            result = self._members(expr[1], seen | {name})
        else:
            result = frozenset((layer.name if layer else name,))
        self._membership[name] = result
        return result

    def _identity(self, operand, seen=frozenset()):
        """Names and drawn pairs describing the measured geometry.

        A Magic type set uses the first type, as in Rules.value. For a painted
        type, the CIF input geometry starts with the mask being classified.
        Subtracting or intersecting classifiers does not measure those masks.
        """
        if isinstance(operand, str):
            if operand in seen:
                return set()
            if operand in self._identities:
                return self._identities[operand]
            layer = self.layers.get(operand)
            names = {operand}
            if layer:
                names.update((layer.name, *layer.aliases))
                names.update(self._identity(layer.expr, seen | {operand}))
            self._identities[operand] = names
            return names
        if not isinstance(operand, list) or len(operand) < 2:
            return set()
        op, first, *_ = operand
        if op == "gds":
            return {tuple(operand[1:3])}
        if op in ("ref", "not", "merge"):
            return self._identity(first, seen)
        if op in ("interacting", "inside", "outside"):
            # A layer selected by part of itself is that layer: Magic's area rule takes
            # metal1 touching metal1's non-contact types, which contain the base type
            # metal1. Selected by anything else it is a subset (mim_bottom: metal3 under a
            # MIM cap, `*mimcap` lacks metal3), and a rule on a subset does not describe
            # the whole layer.
            if len(operand) < 3:
                return self._identity(first, seen)
            base = self._principal(first) if isinstance(first, str) else None
            if base is not None and base in self._members(operand[2]):
                return self._identity(first, seen)
            return set()
        if op == "size":
            # A halo produced from a named layer measures the halo, not that
            # layer. Magic's CIF reconstruction of paint sizes raw GDS inputs.
            if any(_leaves(first)):
                return set()
            return self._identity(first, seen)
        if op in ("and", "or"):
            if self.magic:
                return self._identity(first, seen)
            identities = [self._identity(i, seen) for i in operand[1:] if not isinstance(i, dict)]
            if not identities:
                return set()
            # An OR includes shapes drawn entirely on either input.
            return set.union(*identities) if op == "or" else set.intersection(*identities)
        return set()

    def _principal(self, name):
        """Follow the same first named OR operand as Rules.value, plus ref aliases."""
        seen = set()
        while isinstance(name, str) and name in self.layers and name not in seen:
            seen.add(name)
            layer = self.layers[name]
            expr = layer.expr
            if isinstance(expr, str):
                name = expr
            elif (isinstance(expr, list) and len(expr) > 1 and
                  (expr[0] == "ref" or (self.magic and expr[0] == "or")) and isinstance(expr[1], str)):
                name = expr[1]
            else:
                return layer.name
        return name if isinstance(name, str) else None

    def _matches(self, operand, role, device=None):
        return any(self._match_layer(operand, role, layer, device) for layer in self.role_members.get(role, ()))

    def _polarity(self, name):
        """Implant masks painted by a type, which tell an N from a P diffusion type."""
        implants = {self.role_layers[r].gds for r in ("nimplant", "pimplant") if r in self.role_layers}
        layer = self.layers.get(name)
        return _positive_masks(layer.expr) & implants if layer else set()

    def _match_layer(self, operand, role, layer, device):
        principal = self._principal(operand)
        identities = self._identity(operand)
        if {layer.name, *layer.aliases} & identities:
            return True
        if self.source_kind != "primary":
            # Other decks spell the same layer in their own case (urpm, URPM).
            if {n.casefold() for n in (layer.name, *layer.aliases)} & {i.casefold() for i in identities if isinstance(i, str)}:
                return True
        if role == "gate" and (principal in self.seeds or (device and principal in self._seeds_of(device))):
            return True
        family = {"diff": ("ndiff", "pdiff"), "tap": ("ntap", "ptap")}.get(role)
        if family:
            children = {self.pdk.roles.get(r) for r in family} - {None}
            if principal in children:
                # An individual polarity is a specialization. A generic
                # diffusion spacing applies to the type set covering both.
                return role == "tap" or children <= self._members(operand)
        if device and role in ("ndiff", "pdiff") and principal in self._seeds_of(device):
            # A device's own diffusion type (e.g. a diode's) is the N or P diffusion
            # that paints the same implant.
            polarity = self._polarity(principal)
            if polarity and polarity == self._polarity(layer.name):
                return True
        if layer.gds is None or layer.purpose == "derived":
            canonical = self.layers.get(principal)
            return operand == layer.expr or (canonical is not None and canonical.expr == layer.expr)
        if not self.magic or not principal:
            return layer.gds in identities
        # A named mask or a device-specific type (e.g. a MIM plate, an LI
        # resistor) must not contribute its width to the metal it overlaps.
        try:
            principal_layer = self.pdk.layer(principal)
        except KeyError:
            principal_layer = None
        if principal_layer and principal_layer.gds is not None:
            return principal_layer.gds == layer.gds
        canonical = self.layers.get(principal)
        if not canonical:
            return layer.gds in identities
        masks = _positive_masks(canonical.expr)
        if device and role in ("rpm", "urpm", "poly_res"):
            return layer.gds in masks
        if masks == {layer.gds}:
            return layer.gds in identities
        # Magic paint reconstructs a cut by intersecting its GDS mask with
        # conductors, implants and other classifiers on several planes.
        return (role == "contact" or role.startswith("via")) and layer.gds in identities

    def _seeds_of(self, device):
        if device not in self._device_cache:
            self._device_cache[device] = {n for d in self._devices(device) for n in self._members(d.seed)}
        return self._device_cache[device]

    def _devices(self, name):
        seeds = self._members(self.pdk.roles.get(name, name))
        return [d for d in self.rules.devices if d.name == name or d.cls == name
                or (name == "mos" and d.cls.startswith("mos"))
                or bool(self._members(d.seed) & seeds)]

    def _valid_roles(self, roles):
        for role in roles:
            if role not in ROLES:
                raise KeyError(f"unknown role {role!r}; available roles: {', '.join(ROLES)}")
        return all(r in self.role_layers for r in roles)

    def _threshold(self, value):
        if isinstance(value, int):
            return value
        base, _, dbus = value.partition("+")
        threshold = Decimal(base) * 1000
        if dbus:
            threshold += Decimal(dbus.removesuffix("dbu")) * Decimal(str(self.rules.dbu_nm))
        return threshold

    def _select(self, kind, roles, *, device=None, width=None, sides=None):
        if not self._valid_roles(roles):
            return None
        # The primary rules win. Only without an applicable check, search the
        # kit's other DRC sources in a fixed order, then its documented values.
        answer = self._search(kind, roles, device=device, width=width, sides=sides)
        for child in () if answer else self.pdk._secondary_rules:
            answer = _Query(self.pdk, *child)._search(kind, roles, device=device, width=width, sides=sides)
            if answer:
                return answer
        return answer or self.pdk._documented(kind, roles, device, sides)

    def _search(self, kind, roles, *, device=None, width=None, sides=None):
        devices = self._devices(device) if device is not None else ()
        selected_seeds = {n for d in devices for n in self._members(d.seed)}
        recognition = selected_seeds | {n for d in devices for t in d.terminals.values()
                                        for n in self._members(t)}

        def applicable(check):
            if not _minimum(check):
                return False
            operands = _operands(check)
            if device is not None:
                if not any(self._members(o) & recognition for o in operands):
                    return False
                # A shared diffusion terminal cannot make a different MOS
                # seed (e.g. SONOS) applicable to the requested model.
                for operand in operands:
                    if self._principal(operand) in self.seeds and not self._members(operand) & selected_seeds:
                        return False
            if kind == "width" and device and roles == ("diff",) and check.kind == "edge_rule":
                # Four-way rule measuring a MOS seed across its poly boundary.
                return (len(operands) == 2 and check.options.get("four_way")
                        and self._matches(operands[0], "poly")
                        and self._principal(operands[1]) in self.seeds
                        and bool(self._members(operands[1]) & selected_seeds))
            if kind == "extend" and check.kind == "edge_rule" and check.options.get("overhang"):
                return (len(operands) == 2 and self._matches(operands[1], roles[0])
                        and (self._matches(operands[0], roles[1], device) or
                             (roles[1] == "diff" and self._principal(operands[0]) in self.seeds)))
            if kind == "space" and check.kind == "edge_rule" and len(roles) == 2:
                # Magic edge4way: the rule's from-types and to-types are the two sides.
                # Its ok_types name the gates the far side may be.
                gates = bool(set(re.findall(r"\w+", str(check.options.get("ok_types", "")))) & self.seeds)

                def fits(a, b):
                    return self._matches(operands[0], a, device) and (
                        self._matches(operands[1], b, device) or (b == "gate" and gates))
                return len(operands) == 2 and (fits(*roles) or fits(*reversed(roles)))
            if kind == "extend" and check.kind == "enclose" and len(operands) == 2:
                # A ring (the holes of one layer) enclosed by another layer, e.g. the
                # deep n-well past the inner edge of an n-well ring.
                inner = operands[0]
                return (isinstance(inner, list) and inner[:1] == ["holes"] and
                        self._matches(inner[1], roles[0], device) and self._matches(operands[1], roles[1], device))
            actual = check.kind
            if actual == "separation":
                actual = "space"
            elif actual == "space" and check.options.get("scope") == "intra":
                actual = "notch"
            if actual != kind:
                return False
            if sides is not None and bool(_directional(check)) != (sides != "all"):
                return False
            if kind == "space":
                lower = check.options.get("wide_width")
                upper = check.options.get("wide_width_max")
                if lower is not None and (width is None or self._threshold(lower) > width):
                    return False
                if upper is not None and (width is None or self._threshold(upper) < width):
                    return False
                if len(roles) == 1:
                    return len(operands) in (1, 2) and all(self._matches(o, roles[0], device) for o in operands)
                if len(operands) == 2 and all(self._matches(o, r, device) for o, r in zip(reversed(operands), roles)):
                    return True
            if kind == "enclose" and roles[1] == "diff" and len(operands) == 2:
                # Enclosures on N and P diffusion both constrain an unspecified diffusion landing.
                if any(self._matches(operands[1], r, device) for r in ("ndiff", "pdiff")):
                    return self._matches(operands[0], roles[0], device)
            return len(operands) == len(roles) and all(self._matches(o, r, device) for o, r in zip(operands, roles))

        return _governing((c for c in self.rules.checks if applicable(c)), kind, self.source_kind)

    def width(self, role, *, device=None) -> Answer | None:
        return self._select("width", (role,), device=device)

    def space(self, role, role2=None, *, width=None, device=None) -> Answer | None:
        roles = (role,) if role2 is None else (role, role2)
        if width is not None:
            width = Decimal(str(width))
        return self._select("space", roles, width=width, device=device)

    def enclose(self, outer, inner, *, sides="all", device=None) -> Answer | None:
        if sides not in ("all", "one", "end"):
            raise ValueError("sides must be 'all', 'one' or 'end'")
        return self._select("enclose", (inner, outer), sides=sides, device=device)

    def extend(self, role, over, *, device=None) -> Answer | None:
        return self._select("extend", (role, over), device=device)

    def area(self, role) -> Answer | None:
        return self._select("area", (role,))

    def notch(self, role) -> Answer | None:
        return self._select("notch", (role,))

    def cut_array(self, cut_role) -> CutArray | None:
        if not self._valid_roles((cut_role,)) or not (cut_role == "contact" or cut_role.startswith("via")):
            return None
        implied = {}  # cif -> field -> checks, in file order
        cut = self.role_layers[cut_role]
        aliases = {s.casefold() for s in (cut.name, *cut.aliases)}
        for c in self.rules.checks:
            cif, sep, field = c.id.rpartition(".implied.")
            if sep and c.value is not None and (cif.casefold() in aliases or
                                                 self._matches(_operands(c)[0], cut_role)):
                implied.setdefault(cif, {}).setdefault(field, []).append(c)
        if implied:
            # One definition per answer: each squares-grid line gives one
            # (size, space, border) triple. The standard cut is the first whose
            # input is the cut layer itself, not a MIM plate contact or marker.
            definitions = []
            for cif, fields in implied.items():
                areas = [l for l in self.rules.layers if l.name == f"{cif}.cut_area"]
                triples = list(zip(*(map(_answer, fields.get(f, ())) for f in ("size", "space", "border"))))
                for i, triple in enumerate(triples):
                    own = len(areas) != len(triples) or self._matches(areas[i].expr, cut_role)
                    definitions.append((own, CutArray(*triple, "implied")))
            if not definitions:
                return None
            chosen = next((d for d in definitions if d[0]), definitions[0])
            return chosen[1]._replace(candidates=tuple(d[1] for d in definitions if d is not chosen))
        if cut_role == "contact":
            # The first contact can have several lower conductors. Only a unique
            # landing identified by the connectivity can supply its enclosure.
            top = "li" if "li" in self.role_layers else "metal1"
            bottoms = set()
            for link in self.rules.connects:
                if not link.via or not self._matches(link.via, cut_role):
                    continue
                for a, b in ((link.a, link.b), (link.b, link.a)):
                    if self._matches(a, top):
                        bottoms.add(self._principal(b))
            if len(bottoms) != 1:
                return None
            landing = bottoms.pop()
            below = next((r for r in ("ndiff", "pdiff", "ntap", "ptap", "diff", "tap", "poly")
                          if self._matches(landing, r)), None)
            if below is None:
                return None
        else:
            below = "li" if cut_role == "via0" else "metal" + cut_role[3:]
        components = self.width(cut_role), self.space(cut_role), self.enclose(below, cut_role)
        return CutArray(*components, "fallback") if all(components) else None

    def _connect_role(self, name, order):
        found = [r for r in self.role_members if self._matches(name, r)]
        return next((r for r in order if r in found), found[0] if found else name)

    def _connect_rows(self, rules, file, source_kind):
        def role(name, cut=False):
            return self._connect_role(name, _CUTS if cut else _STACK)

        def rank(r):
            return _STACK.index(r) - 6 if r in _STACK[7:] else 0  # li 1, metalN N+1; the rest 0

        def cut_of(name):
            r = role(name, True)
            return r if r in _CUTS else None

        rows, nodes = [], {}
        for link in rules.connects:
            if link.kind != "hard" or link.a == link.b:
                continue
            if link.via:
                lo, up = sorted((role(link.a), role(link.b)), key=rank)
                rows.append(RoleConnect(lo, up, role(link.via, True), None, file, link.line, source_kind))
                continue
            # A KLayout `connect(a, b)` chain: a cut layer is a node joining its neighbours.
            for node, other in ((link.a, link.b), (link.b, link.a)):
                if cut_of(node):
                    nodes.setdefault(node, []).append((role(other), link.line))
        for node, near in nodes.items():
            top = max(rank(r) for r, _ in near)
            for lo, line in (n for n in near if rank(n[0]) < top):
                rows += [RoleConnect(lo, up, cut_of(node), None, file, line, source_kind)
                         for up, _ in near if rank(up) == top]
        return tuple(dict.fromkeys(rows))

    @cached_property
    def _all_connects(self):
        rows = self._connect_rows(self.rules, self.pdk.rules_source[1], self.source_kind)
        if rows:
            return rows
        try:  # no connectivity in the primary source: the KLayout LVS deck's `connect`s
            path = self.pdk.deck("lvs", "klayout")
            rules, _ = read_file("klayout", path, stage="lvs", layer_names=self.pdk.layer_names())
        except (KeyError, OSError, LayoutRackError, ValueError):
            return ()
        return self._connect_rows(rules, path, "klayout")

    def connects(self, role=None) -> tuple[RoleConnect, ...]:
        """Canonical connectivity by role; with a role, only the rows it is the lower, upper or cut of."""
        return tuple(c for c in self._all_connects if role in (None, c.lower, c.upper, c.cut))

    def device(self, name) -> DeviceLimits | None:
        devices = self._devices(name)
        seeds = {part for d in devices for part in self._members(d.seed)}
        if not seeds:
            return None
        dimensions = {"width": [], "length": []}
        for c in self.rules.checks:
            if not _minimum(c) or not any(self._principal(o) in seeds for o in _operands(c)):
                continue
            # Magic can measure device W using extend and L using width.
            # Use the deck's own identification of the measured dimension.
            words = c.message.lower().split("<", 1)[0].split()
            if words and words[-1] in dimensions and c.kind in ("width", "extend", "edge_rule"):
                dimensions[words[-1]].append(c)
        w, l = (_governing(checks) for checks in dimensions.values())
        return DeviceLimits(w, l, "rules") if w and l else None


def _positive_masks(expr):
    """Drawn inputs contributing paint. Right-hand operands of NOT remove it."""
    if not isinstance(expr, list) or len(expr) < 2:
        return set()
    if expr[0] == "gds":
        return {tuple(expr[1:3])}
    children = expr[1:] if expr[0] in ("and", "or") else expr[1:2]
    return set().union(*(_positive_masks(child) for child in children))


def _leaves(expr):
    if isinstance(expr, str):
        yield expr
    elif isinstance(expr, list) and expr[:1] != ["gds"]:
        for child in expr[1:]:
            yield from _leaves(child)
