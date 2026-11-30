//! Magic tech file (and the lexical facts of its rc script) → canonical rules.
//!
//! A Magic type is a canonical layer whose expression is its `cifinput`
//! derivation, composed down to GDS inputs. A type list in a rule (`*m1,rm1`,
//! `allm1`, `~(a,b)/plane`) is a derived layer named by its text. Every
//! `drc` rule becomes one `Check` per rule id in its message. `connect` and
//! `contact` give connections, `extract` `device` lines device rules of a canonical
//! class (`deviceShape`: terminals named by their place on Magic's netlist line). What
//! is not lowered is a report row with its line: see `section_kinds`,
//! `cif_ops`, `extract_deferred` for what each section's keywords become.
//!
//! Cites: Magic maintainer's guide "The Technology File" (format 35), its extract section
//! "Device Extraction" (opencircuitdesign.com/magic/techref/maint2.html#extract: the `device`
//! forms, their type lists in order, `+types`, `param=name`);
//! docs/dev/PLAN.md 6 "Magic tech", 4.2 (check options); docs/verification.md 1
//! (Manhattan unless the rc says `drc euclidean on`; 45° edges measured along
//! x and y; `<` strict).
//!
//! Contents:
//! - `pub const GdsName = struct`, `pub const Options = struct`
//! - `pub fn read(arena: Allocator, source: []const u8, opts: Options,
//!   report: *ir.Report) Allocator.Error!ir.Rules`
//! - `pub fn rcPath(arena: Allocator, tech_path: []const u8) Allocator.Error![]const u8`
//! - `pub fn ruleIds(arena: Allocator, message: []const u8) Allocator.Error![]const []const u8`
//!   (below the separator; the Magic writer checks its messages with it)

const std = @import("std");
const ir = @import("../core/ir.zig");
const schema = @import("../core/schema.zig");
const decimal = @import("../core/decimal.zig");
const records = @import("../syntax/records.zig");
const Allocator = std.mem.Allocator;
const assert = std.debug.assert;
const Decimal = decimal.Decimal;
const Record = records.Record;
const Token = records.Token;
const NodeId = ir.NodeId;
const Opt = ir.Opt;
const Key = schema.Key;

/// A GDS layer-name table row: `name` is drawn on (`layer`, `datatype`).
pub const GdsName = struct { name: []const u8, layer: i64, datatype: i64 };

pub const Options = struct {
    path: []const u8 = "",
    /// The rc script's text (`<tech stem>.magicrc`), read for `drc euclidean`,
    /// `drc style` and `cif istyle` only; null when there is none.
    rc: ?[]const u8 = null,
    /// Names types after the GDS layer they are read from (`metal1` → `met1`).
    layer_names: []const GdsName = &.{},
};

/// The canonical rules of a tech file. Every line not lowered has a row in
/// `report`, sorted by line.
pub fn read(
    arena: Allocator,
    source: []const u8,
    opts: Options,
    report: *ir.Report,
) Allocator.Error!ir.Rules {
    const doc = try records.parse(arena, source, report);
    var rules: ir.Rules = .init(Decimal.fromInt(1));
    var c: Ctx = .{
        .path = opts.path,
        .arena = arena,
        .report = report,
        .rules = &rules,
        .doc = doc,
        .rc = scanRc(opts.rc),
        .layer_names = opts.layer_names,
    };
    for (doc.sections) |s| {
        if (section_kinds.get(s.name) == null) {
            try c.unknown(s.line, "unknown section '{s}'", .{s.name});
        }
    }
    for (std.enums.values(SectionKind)) |kind| {
        for (doc.sections) |s| if (section_kinds.get(s.name)) |k| if (k == kind) try c.section(
            kind,
            s,
        );
        if (kind == .cifinput) try c.finishTypes();
    }
    try c.flushAggregates();
    try c.gridRow();
    report.sortByLine();
    assert(rules.layers.items.len >= c.types.items.len);
    return rules;
}

/// `<dir>/<stem>.magicrc` beside `tech_path`: where Magic's PDK setup keeps the rc script.
pub fn rcPath(arena: Allocator, tech_path: []const u8) Allocator.Error![]const u8 {
    const dir = std.fs.path.dirname(tech_path) orelse ".";
    const name = try arena.print("{s}.magicrc", .{std.fs.path.stem(tech_path)});
    return std.fs.path.join(arena, &.{ dir, name });
}

// ---- private ----

/// The deepest alias, type-list or CIF-layer nesting read; deeper is an error.
const nesting_max = 64;

/// Sections in the order they are lowered: each needs the ones above it.
const SectionKind = enum {
    tech,
    version,
    planes,
    types,
    contact,
    aliases,
    cifinput,
    cifoutput,
    connect,
    drc,
    extract,
    /// Display styles: skipped, one row.
    styles,
    /// Paint rules for Magic's own editing: no verification meaning, no row.
    compose,
    /// Display, plotting and router data: skipped, one row.
    skipped,
    /// Technology LEF data: the `lef` dialect's (phase 8), one row.
    lef,
};

const section_kinds = std.StaticStringMap(SectionKind).initComptime(.{
    .{ "tech", .tech },         .{ "version", .version },     .{ "planes", .planes },
    .{ "types", .types },       .{ "contact", .contact },     .{ "aliases", .aliases },
    .{ "cifinput", .cifinput }, .{ "cifoutput", .cifoutput }, .{ "connect", .connect },
    .{ "drc", .drc },           .{ "extract", .extract },     .{ "styles", .styles },
    .{ "compose", .compose },   .{ "plot", .skipped },        .{ "plowing", .skipped },
    .{ "wiring", .skipped },    .{ "router", .skipped },      .{ "mzrouter", .skipped },
    .{ "lef", .lef },
});

const Type = struct {
    names: []const []const u8,
    plane: u16,
    /// For a contact, the types it joins.
    residues: []const u16 = &.{},
    /// The canonical layer name, set by `finishTypes`.
    layer: ir.Name = undefined,
    /// Its `cifinput` derivation; null when no `layer` statement makes it.
    expr: ?NodeId = null,
    /// The GDS pair its first `cifinput` statement starts from.
    gds: ?[2]i64 = null,
};

const Contact = struct { t: u16, line: u32 };
const Alias = struct { text: []const u8, line: u32 };

/// What the rc script says, read lexically (it is Tcl; it is not run here).
const Rc = struct {
    given: bool = false,
    euclidean: ?bool = null,
    drc_style: ?[]const u8 = null,
    cif_istyle: ?[]const u8 = null,
    /// `scalegrid N D` (lambda × N / D is the grid) and its line.
    scalegrid: ?[2]i64 = null,
    scalegrid_line: []const u8 = "",
};

/// Rows of one kind for many lines, written as one row listing the lines.
const Agg = struct {
    severity: schema.Severity,
    code: schema.Code,
    where: []const u8,
    keyword: []const u8,
    why: []const u8,
};
const AggLine = struct { agg: u32, line: u32 };

/// A `style` of a sectioned list of styles (`cifinput`, `cifoutput`, `drc`, `extract`).
const Style = struct {
    name: []const u8,
    line: u32,
    /// The variants it declares, `(a),(b)` → a, b; empty when none.
    variants: []const []const u8,
    records: []const Record,
};

const Side = enum { input, output };

/// One `layer` or `templayer` statement and the ops after it.
const Def = struct {
    name: []const u8,
    is_type: bool,
    line: u32,
    operand: []const u8,
    ops_start: u32,
    ops_end: u32,
    state: enum { todo, busy, done } = .todo,
    expr: NodeId = undefined,
};

const OpRec = struct { rec: Record, active: bool };

const Implied = struct {
    def: u32,
    line: u32,
    border: decimal.Length,
    size: decimal.Length,
    space: decimal.Length,
    base: NodeId,
};

/// One CIF style read: its layers, the GDS numbers its names stand for, units.
const Cif = struct {
    side: Side,
    where: []const u8,
    /// nm per CIF unit (10 unless `nanometers` or `angstroms`).
    unit_nm: Decimal = Decimal.fromInt(10),
    grid_nm: ?Decimal = null,
    /// `gridlimit N`: the output grid is N layout units; 0 when the style has none.
    gridlimit: i64 = 0,
    defs: std.ArrayList(Def) = .empty,
    /// Names an operand may use: templayers (input), every layer (output).
    def_index: std.StringHashMapUnmanaged(u32) = .empty,
    ops: std.ArrayList(OpRec) = .empty,
    calma: std.StringHashMapUnmanaged([2]i64) = .empty,
    ignored: std.StringHashMapUnmanaged(void) = .empty,
    implied: std.ArrayList(Implied) = .empty,
    /// Named layers made for `cif*` rules, by CIF name.
    named: std.StringHashMapUnmanaged(ir.Name) = .empty,
};

const Ctx = struct {
    path: []const u8,
    arena: Allocator,
    report: *ir.Report,
    rules: *ir.Rules,
    doc: records.Doc,
    rc: Rc,
    layer_names: []const GdsName,
    planes: std.ArrayList([]const []const u8) = .empty,
    plane_names: std.StringHashMapUnmanaged(u16) = .empty,
    types: std.ArrayList(Type) = .empty,
    names: std.StringHashMapUnmanaged(u16) = .empty,
    contacts: std.ArrayList(Contact) = .empty,
    aliases: std.StringHashMapUnmanaged(Alias) = .empty,
    /// Type-list text → the layer it names.
    operands: std.StringHashMapUnmanaged(ir.Name) = .empty,
    lambda_nm: ?Decimal = null,
    lambda_line: u32 = 0,
    drc_cif: ?Cif = null,
    /// The cifinput layer whose shapes set a cell's abutment box (`boundary`), once read.
    abutment: ?NodeId = null,
    aggs: std.ArrayList(Agg) = .empty,
    agg_lines: std.ArrayList(AggLine) = .empty,

    fn g(c: *Ctx) *ir.Graph {
        return &c.rules.graph;
    }

    fn unknown(c: *Ctx, line: u32, comptime fmt: []const u8, args: anytype) Allocator.Error!void {
        try c.report.add(.@"error", .unknown_construct, line, fmt, args);
    }

    fn section(c: *Ctx, kind: SectionKind, s: records.Section) Allocator.Error!void {
        assert(section_kinds.get(s.name).? == kind);
        switch (kind) {
            .tech, .version => try c.onHeader(kind, s),
            .planes => try c.onPlanes(s),
            .types => try c.onTypes(s),
            .contact => try c.onContact(s),
            .aliases => try c.onAliases(s),
            .cifinput => try c.onCifinput(s),
            .cifoutput => try c.onCifoutput(s),
            .connect => try c.onConnect(s),
            .drc => try c.onDrc(s),
            .extract => try c.onExtract(s),
            .compose => {},
            .styles, .skipped => {
                const why = "display/router data, no verification meaning";
                try c.report.add(
                    .info,
                    .skipped,
                    s.line,
                    "section '{s}' skipped: {s}",
                    .{ s.name, why },
                );
            },
            .lef => {
                const why = "technology LEF names, read by the lef dialect (phase 8)";
                try c.report.add(.info, .deferred, s.line, "section 'lef': {s}", .{why});
            },
        }
    }

    fn onHeader(c: *Ctx, kind: SectionKind, s: records.Section) Allocator.Error!void {
        const words: []const []const u8 = if (kind == .tech)
            &.{"format"}
        else
            &.{ "version", "description", "requires" };
        for (s.records) |r| {
            const known = for (words) |w| {
                if (std.mem.eql(u8, r.tokens[0].text, w)) break true;
            } else kind == .tech and r.tokens.len == 1;
            if (!known) try c.unknown(
                r.line,
                "'{s}' in section '{s}'",
                .{ r.tokens[0].text, s.name },
            );
        }
    }

    fn onPlanes(c: *Ctx, s: records.Section) Allocator.Error!void {
        for (s.records) |r| {
            if (r.tokens.len != 1 or c.planes.items.len == 64) {
                try c.unknown(
                    r.line,
                    "a plane line is one comma list of names (64 planes at most)",
                    .{},
                );
                continue;
            }
            const names = try splitTop(c.arena, r.tokens[0].text);
            const id: u16 = @intCast(c.planes.items.len);
            try c.planes.append(c.arena, names);
            for (names) |n| try c.plane_names.put(c.arena, n, id);
        }
        assert(c.planes.items.len <= 64);
    }

    fn onTypes(c: *Ctx, s: records.Section) Allocator.Error!void {
        for (s.records) |r| {
            if (r.tokens.len != 2) {
                try c.unknown(r.line, "a type line is a plane and a comma list of names", .{});
                continue;
            }
            const pname = std.mem.trimStart(u8, r.tokens[0].text, "-");
            const plane = c.plane_names.get(pname) orelse {
                try c.unknown(r.line, "unknown plane '{s}'", .{pname});
                continue;
            };
            const names = try splitTop(c.arena, r.tokens[1].text);
            const id: u16 = @intCast(c.types.items.len);
            for (names) |n| {
                const got = try c.names.getOrPut(c.arena, n);
                if (got.found_existing) try c.unknown(r.line, "type name '{s}' given twice", .{n});
                got.value_ptr.* = id;
            }
            try c.types.append(c.arena, .{ .names = names, .plane = plane });
        }
        assert(c.types.items.len < std.math.maxInt(u16));
    }

    fn onContact(c: *Ctx, s: records.Section) Allocator.Error!void {
        for (s.records) |r| {
            // Stacked contacts are overlapping contact layers: nothing to add.
            if (std.mem.eql(u8, r.tokens[0].text, "stackable")) continue;
            if (r.tokens.len < 3) {
                try c.unknown(
                    r.line,
                    "a contact line names the contact and at least two types",
                    .{},
                );
                continue;
            }
            var ids: [3 + 16]u16 = undefined;
            if (r.tokens.len > ids.len) {
                try c.unknown(r.line, "a contact joins at most {d} types", .{ids.len - 1});
                continue;
            }
            const all = for (r.tokens, 0..) |tok, i| {
                ids[i] = c.names.get(tok.text) orelse break false;
            } else true;
            if (!all) {
                try c.unknown(r.line, "a contact line names an unknown type", .{});
                continue;
            }
            const t = ids[0];
            c.types.items[t].residues = try c.arena.dupe(u16, ids[1..r.tokens.len]);
            try c.contacts.append(c.arena, .{ .t = t, .line = r.line });
        }
        assert(c.contacts.items.len <= s.records.len);
    }

    fn onAliases(c: *Ctx, s: records.Section) Allocator.Error!void {
        for (s.records) |r| {
            if (r.tokens.len != 2) {
                try c.unknown(r.line, "an alias line is a name and a type list", .{});
                continue;
            }
            try c.aliases.put(
                c.arena,
                r.tokens[0].text,
                .{ .text = r.tokens[1].text, .line = r.line },
            );
        }
        // Each alias read once here, so a wrong one is reported at its own line.
        for (s.records) |r| {
            if (r.tokens.len == 2) _ = try c.evalSet(r.tokens[1].text, r.line, 0, .report);
        }
    }

    // ---- type lists ----

    const Mode = enum { report, quiet };

    /// A type list read: `types` (or, when `neg`, everything but them) and
    /// the empty space of the planes in `spaces`.
    const Set = struct { neg: bool = false, types: []const u16 = &.{}, spaces: u64 = 0 };

    fn setError(
        c: *Ctx,
        mode: Mode,
        line: u32,
        comptime fmt: []const u8,
        args: anytype,
    ) Allocator.Error!void {
        if (mode == .report) try c.unknown(line, fmt, args);
    }

    /// `a,b,*c,~(d)/plane,(e,f)/plane,alias,space/plane,0`, or null after a row.
    // Mutual recursion with evalItem and evalName is bounded by `depth`.
    fn evalSet(c: *Ctx, text: []const u8, line: u32, depth: u32, mode: Mode) Allocator.Error!?Set {
        if (depth > nesting_max) {
            try c.setError(
                mode,
                line,
                "type list '{s}' nests deeper than {d}: an alias naming itself?",
                .{ text, nesting_max },
            );
            return null;
        }
        var types: std.ArrayList(u16) = .empty;
        var spaces: u64 = 0;
        var neg = false;
        const items = try splitTop(c.arena, text);
        for (items) |item| {
            const one = try c.evalItem(item, line, depth, mode) orelse return null;
            if (one.neg and items.len > 1) {
                try c.setError(
                    mode,
                    line,
                    "'{s}': a complement '~' beside other types has no reading here",
                    .{text},
                );
                return null;
            }
            neg = one.neg;
            for (one.types) |t| if (std.mem.indexOfScalar(
                u16,
                types.items,
                t,
            ) == null) try types.append(
                c.arena,
                t,
            );
            spaces |= one.spaces;
        }
        if (neg) assert(spaces == 0);
        return .{ .neg = neg, .types = types.items, .spaces = spaces };
    }

    fn evalItem(c: *Ctx, item: []const u8, line: u32, depth: u32, mode: Mode) Allocator.Error!?Set {
        assert(depth <= nesting_max);
        var body = item;
        const neg = body.len > 0 and body[0] == '~';
        if (neg) body = body[1..];
        var plane: ?u16 = null;
        if (lastTopSlash(body)) |slash| {
            plane = c.plane_names.get(body[slash + 1 ..]) orelse {
                try c.setError(
                    mode,
                    line,
                    "unknown plane '{s}' in '{s}'",
                    .{ body[slash + 1 ..], item },
                );
                return null;
            };
            body = body[0..slash];
        }
        const group = body.len >= 2 and body[0] == '(' and body[body.len - 1] == ')';
        var set = if (group)
            try c.evalSet(body[1 .. body.len - 1], line, depth + 1, mode) orelse return null
        else
            try c.evalName(body, line, depth, mode) orelse return null;
        if (plane) |p| set = try c.onPlane(set, p);
        if (!neg) return set;
        if (set.neg or set.spaces != 0) {
            try c.setError(
                mode,
                line,
                "'{s}': the complement of space or of a complement",
                .{item},
            );
            return null;
        }
        return .{ .neg = true, .types = set.types };
    }

    fn evalName(c: *Ctx, name: []const u8, line: u32, depth: u32, mode: Mode) Allocator.Error!?Set {
        const star = name.len > 0 and name[0] == '*';
        const base = if (star) name[1..] else name;
        if (std.mem.eql(u8, base, "0")) return .{};
        if (std.mem.eql(u8, base, "space")) return .{ .spaces = c.allPlanes() };
        var set: Set = if (c.names.get(base)) |t|
            .{ .types = try c.arena.dupe(u16, &.{t}) }
        else if (c.aliases.get(base)) |a|
            try c.evalSet(a.text, line, depth + 1, mode) orelse return null
        else {
            try c.setError(mode, line, "unknown type '{s}'", .{base});
            return null;
        };
        if (star) set.types = try c.withContacts(set.types);
        return set;
    }

    fn allPlanes(c: *const Ctx) u64 {
        const n = c.planes.items.len;
        assert(n <= 64);
        return if (n == 64) std.math.maxInt(u64) else (@as(u64, 1) << @intCast(n)) - 1;
    }

    /// `*t`: each type followed by the contacts that hold it.
    fn withContacts(c: *Ctx, types: []const u16) Allocator.Error![]const u16 {
        var out: std.ArrayList(u16) = .empty;
        for (types) |t| {
            if (std.mem.indexOfScalar(u16, out.items, t) == null) try out.append(c.arena, t);
            for (c.contacts.items) |k| {
                const holds = std.mem.indexOfScalar(u16, c.types.items[k.t].residues, t) != null;
                if (holds and std.mem.indexOfScalar(u16, out.items, k.t) == null) try out.append(
                    c.arena,
                    k.t,
                );
            }
        }
        assert(out.items.len >= types.len);
        return out.items;
    }

    /// Is type `t` on plane `p`: its own, or one a contact's residue lies on.
    fn onPlaneOf(c: *const Ctx, t: u16, p: u16) bool {
        const ty = c.types.items[t];
        if (ty.plane == p) return true;
        for (ty.residues) |r| if (c.types.items[r].plane == p) return true;
        return false;
    }

    fn onPlane(c: *Ctx, set: Set, p: u16) Allocator.Error!Set {
        var out: std.ArrayList(u16) = .empty;
        for (set.types) |t| if (c.onPlaneOf(t, p)) try out.append(c.arena, t);
        return .{
            .neg = set.neg,
            .types = out.items,
            .spaces = set.spaces & (@as(u64, 1) << @intCast(p)),
        };
    }

    fn setNode(c: *Ctx, set: Set) Allocator.Error!NodeId {
        if (set.neg) assert(set.spaces == 0);
        var parts: std.ArrayList(NodeId) = .empty;
        for (set.types) |t| try parts.append(
            c.arena,
            try c.g().ref(c.arena, c.types.items[t].layer),
        );
        if (set.neg) {
            const ext = try c.g().node(c.arena, .extent, &.{}, &.{});
            if (parts.items.len == 0) return ext;
            const any = try c.g().node(c.arena, .@"or", parts.items, &.{});
            return c.g().node(c.arena, .not, &.{ ext, any }, &.{});
        }
        for (0..c.planes.items.len) |p| {
            if (set.spaces & (@as(u64, 1) << @intCast(p)) != 0) try parts.append(
                c.arena,
                try c.spaceNode(@intCast(p)),
            );
        }
        if (parts.items.len == 0) return c.g().node(c.arena, .empty, &.{}, &.{});
        return c.g().node(c.arena, .@"or", parts.items, &.{});
    }

    /// Empty space on plane `p`: the layout minus every type on it.
    fn spaceNode(c: *Ctx, p: u16) Allocator.Error!NodeId {
        var parts: std.ArrayList(NodeId) = .empty;
        for (c.types.items, 0..) |ty, t| {
            if (c.onPlaneOf(@intCast(t), p)) try parts.append(
                c.arena,
                try c.g().ref(c.arena, ty.layer),
            );
        }
        const ext = try c.g().node(c.arena, .extent, &.{}, &.{});
        if (parts.items.len == 0) return ext;
        const any = try c.g().node(c.arena, .@"or", parts.items, &.{});
        return c.g().node(c.arena, .not, &.{ ext, any }, &.{});
    }

    /// The layer a type list names: the type's own for one type, else a
    /// derived layer named by the text. Null after an error row.
    fn operandLayer(c: *Ctx, text: []const u8, line: u32) Allocator.Error!?ir.Name {
        if (c.operands.get(text)) |n| return n;
        const set = try c.evalSet(text, line, 0, .report) orelse return null;
        // `mcon/m1` is not `mcon`: Magic checks a contact on the plane named.
        const plane = lastTopSlash(text) != null;
        const single = !set.neg and set.types.len == 1 and set.spaces == 0 and !plane;
        const name = if (single) c.types.items[set.types[0]].layer else blk: {
            const n = try c.g().intern(c.arena, text);
            try c.rules.layers.append(c.arena, .{ .name = n, .expr = try c.setNode(set) });
            break :blk n;
        };
        try c.operands.put(c.arena, text, name);
        return name;
    }

    // ---- styles ----

    fn styles(c: *Ctx, recs: []const Record) Allocator.Error![]const Style {
        var out: std.ArrayList(Style) = .empty;
        var start: usize = 0;
        for (recs, 0..) |r, i| {
            if (!std.mem.eql(u8, r.tokens[0].text, "style")) continue;
            if (i > start) {
                if (out.items.len == 0) {
                    try out.append(
                        c.arena,
                        .{
                            .name = "",
                            .line = recs[0].line,
                            .variants = &.{},
                            .records = recs[start..i],
                        },
                    );
                } else out.items[out.items.len - 1].records = recs[start..i];
            }
            var variants: []const []const u8 = &.{};
            if (r.tokens.len > 3 and std.mem.eql(u8, r.tokens[2].text, "variants")) {
                variants = try variantList(c.arena, r.tokens[3..]) orelse &.{};
            }
            const name = if (r.tokens.len > 1) r.tokens[1].text else "";
            try out.append(
                c.arena,
                .{ .name = name, .line = r.line, .variants = variants, .records = &.{} },
            );
            start = i + 1;
        }
        if (out.items.len == 0) {
            if (recs.len > 0) try out.append(
                c.arena,
                .{ .name = "", .line = recs[0].line, .variants = &.{}, .records = recs },
            );
        } else out.items[out.items.len - 1].records = recs[start..];
        assert(out.items.len <= recs.len);
        return out.items;
    }

    /// The style `wanted` names (`name` or `name(variant)`), else the first.
    fn pick(all: []const Style, wanted: ?[]const u8) usize {
        const w = wanted orelse return 0;
        const name = w[0 .. std.mem.indexOfScalar(u8, w, '(') orelse w.len];
        for (all, 0..) |s, i| if (std.mem.eql(u8, s.name, name)) return i;
        return 0;
    }

    /// The default variant of the style `wanted` picks: the one it names, else the first declared.
    fn defaultVariant(st: Style, wanted: ?[]const u8) ?[]const u8 {
        if (wanted) |w| if (std.mem.indexOfScalar(u8, w, '(')) |open| {
            return std.mem.trimEnd(u8, w[open + 1 ..], ")");
        };
        return if (st.variants.len > 0) st.variants[0] else null;
    }

    /// One canonical switch for a style's variants; null when it has none.
    fn addSwitch(
        c: *Ctx,
        section_name: []const u8,
        st: Style,
        default: ?[]const u8,
    ) Allocator.Error!?ir.Name {
        if (st.variants.len == 0) return null;
        const name = try c.g().intern(c.arena, try c.arena.print("{s}_variant", .{section_name}));
        var values: std.ArrayList(ir.Name) = .empty;
        for (st.variants) |v| try values.append(c.arena, try c.g().intern(c.arena, v));
        const d = try c.g().intern(c.arena, default orelse st.variants[0]);
        try c.rules.switches.append(
            c.arena,
            .{ .name = name, .values = values.items, .default = d },
        );
        return name;
    }

    fn otherStyles(
        c: *Ctx,
        section_name: []const u8,
        all: []const Style,
        chosen: usize,
        why: []const u8,
    ) Allocator.Error!void {
        for (all, 0..) |s, i| {
            if (i == chosen) continue;
            try c.report.add(
                .info,
                .deferred,
                s.line,
                "{s} style '{s}' not read: {s}",
                .{ section_name, s.name, why },
            );
        }
    }

    // ---- aggregated rows ----

    fn aggregate(c: *Ctx, a: Agg, line: u32) Allocator.Error!void {
        const i = for (c.aggs.items, 0..) |x, i| {
            const same_text = std.mem.eql(u8, x.where, a.where) and
                std.mem.eql(u8, x.keyword, a.keyword) and std.mem.eql(u8, x.why, a.why);
            if (x.code == a.code and same_text) break i;
        } else blk: {
            try c.aggs.append(c.arena, a);
            break :blk c.aggs.items.len - 1;
        };
        try c.agg_lines.append(c.arena, .{ .agg = @intCast(i), .line = line });
    }

    fn flushAggregates(c: *Ctx) Allocator.Error!void {
        for (c.aggs.items, 0..) |a, i| {
            var lines: std.ArrayList(u8) = .empty;
            var first: u32 = 0;
            var count: u32 = 0;
            for (c.agg_lines.items) |l| {
                if (l.agg != i) continue;
                if (count == 0) first = l.line;
                try lines.print(c.arena, "{s}{d}", .{ if (count == 0) "" else ", ", l.line });
                count += 1;
            }
            assert(count > 0);
            try c.report.add(a.severity, a.code, first, "{s}: '{s}' ({d} line{s}: {s}): {s}", .{
                a.where, a.keyword, count, if (count == 1) "" else "s", lines.items, a.why,
            });
        }
    }

    // ---- cifinput, cifoutput ----

    fn onCifinput(c: *Ctx, s: records.Section) Allocator.Error!void {
        const all = try c.styles(s.records);
        if (all.len == 0) return;
        const chosen = pick(all, c.rc.cif_istyle);
        try c.otherStyles("cifinput", all, chosen, "only the default import style is read (the " ++
            "first, or the rc's `cif istyle`)");
        const st = all[chosen];
        const default = defaultVariant(st, c.rc.cif_istyle);
        _ = try c.addSwitch("cifinput", st, default);
        var cif = try c.collect(st, .input, default);
        const paint = "each type is its own derivation; Magic's paint order (a later type " ++
            "over an earlier one on the same plane) is not modelled";
        try c.report.add(
            .warning,
            .assumed,
            st.line,
            "cifinput style '{s}': {s}",
            .{ st.name, paint },
        );
        for (0..cif.defs.items.len) |d| _ = try c.defExpr(&cif, @intCast(d), 0);
        for (cif.defs.items, 0..) |d, i| {
            if (!d.is_type) continue;
            const t = c.names.get(d.name) orelse {
                try c.unknown(d.line, "cifinput 'layer {s}': no such type", .{d.name});
                continue;
            };
            const ty = &c.types.items[t];
            ty.expr = if (ty.expr) |e| try c.g().node(
                c.arena,
                .@"or",
                &.{ e, d.expr },
                &.{},
            ) else d.expr;
            if (ty.gds == null) ty.gds = principalGds(&cif, @intCast(i), 0);
        }
        if (cif.grid_nm) |grid| c.rules.dbu_nm = grid;
        assert(cif.defs.items.len <= st.records.len);
    }

    fn onCifoutput(c: *Ctx, s: records.Section) Allocator.Error!void {
        const all = try c.styles(s.records);
        if (all.len == 0) return;
        const want = c.drcCifStyle();
        for (all, 0..) |st, i| {
            if (i == 0) try c.lambda(st);
            if (want != null and std.mem.eql(u8, st.name, want.?.tokens[1].text)) {
                var cif = try c.collect(st, .output, null);
                for (0..cif.defs.items.len) |d| _ = try c.defExpr(&cif, @intCast(d), 0);
                c.drc_cif = cif;
                try c.impliedRules(&c.drc_cif.?, false);
            } else if (i == 0) {
                // Magic writes GDS with the first cifoutput style, which holds
                // the cut arrays (`squares-grid`) the drc style may lack.
                var cif = try c.collect(st, .output, null);
                for (cif.defs.items, 0..) |def, d| {
                    if (!c.hasSquares(&cif, def)) continue;
                    _ = try c.defExpr(&cif, @intCast(d), 0);
                }
                try c.impliedRules(&cif, true);
            } else {
                const why = "the GDS output mapping, for the layer map writer (phase 7)";
                const fmt = "cifoutput style '{s}' not read: {s}";
                try c.report.add(.info, .deferred, st.line, fmt, .{ st.name, why });
            }
        }
        if (want != null and c.drc_cif == null) {
            try c.unknown(
                want.?.line,
                "drc 'cifstyle {s}': no such cifoutput style",
                .{want.?.tokens[1].text},
            );
        }
        assert(c.drc_cif == null or want != null);
    }

    /// The `cifstyle` line of the default drc style, if any.
    fn drcCifStyle(c: *Ctx) ?Record {
        assert(c.rc.drc_style == null or c.rc.given);
        for (c.doc.sections) |s| {
            if (!std.mem.eql(u8, s.name, "drc")) continue;
            var in_default = true;
            var seen_style = false;
            for (s.records) |r| {
                const w = r.tokens[0].text;
                if (std.mem.eql(u8, w, "style")) {
                    const named = r.tokens.len > 1 and c.rc.drc_style != null and
                        std.mem.eql(u8, r.tokens[1].text, c.rc.drc_style.?);
                    in_default = if (c.rc.drc_style == null) !seen_style else named;
                    seen_style = true;
                } else if (in_default and std.mem.eql(
                    u8,
                    w,
                    "cifstyle",
                ) and r.tokens.len == 2) return r;
            }
        }
        return null;
    }

    /// The layout grid: lambda, scaled by the rc's `scalegrid N D` when it has one.
    fn gridRow(c: *Ctx) Allocator.Error!void {
        const lam = c.lambda_nm orelse return;
        const sg = c.rc.scalegrid orelse {
            c.rules.grid_nm = lam;
            return;
        };
        const scaled = lam.mul(Decimal.fromInt(sg[0])) orelse return;
        c.rules.grid_nm = scaled.divInt(sg[1]) orelse return;
        try c.report.add(.info, .assumed, c.lambda_line, "layout grid {f} nm: lambda {f} nm, " ++
            "from the rc line `{s}`", .{ c.rules.grid_nm.?, lam, c.rc.scalegrid_line });
    }

    /// Lambda from the first cifoutput style: `scalefactor N [nanometers|angstroms]`.
    fn lambda(c: *Ctx, st: Style) Allocator.Error!void {
        for (st.records) |r| {
            if (!std.mem.eql(u8, r.tokens[0].text, "scalefactor")) continue;
            const s = try c.scalefactor(r) orelse return;
            c.lambda_nm = s.scale.mul(s.unit) orelse return;
            c.lambda_line = r.line;
            return;
        }
        try c.unknown(
            st.line,
            "the first cifoutput style has no scalefactor: lambda is unknown",
            .{},
        );
    }

    const Scale = struct { scale: Decimal, unit: Decimal };

    fn scalefactor(c: *Ctx, r: Record) Allocator.Error!?Scale {
        const n = if (r.tokens.len > 1) Decimal.parse(r.tokens[1].text) else null;
        if (n == null or r.tokens.len > 4) {
            try c.unknown(r.line, "scalefactor takes a number, a reducer and a unit", .{});
            return null;
        }
        const last = r.tokens[r.tokens.len - 1].text;
        const unit: Decimal = if (std.mem.eql(u8, last, "nanometers"))
            Decimal.fromInt(1)
        else if (std.mem.eql(u8, last, "angstroms"))
            Decimal.parse("0.1").?
        else
            Decimal.fromInt(10);
        return .{ .scale = n.?, .unit = unit };
    }

    fn collect(c: *Ctx, st: Style, side: Side, default: ?[]const u8) Allocator.Error!Cif {
        const section_name = if (side == .input) "cifinput" else "cifoutput";
        var cif: Cif = .{
            .side = side,
            .where = try c.arena.print("{s} style '{s}'", .{ section_name, st.name }),
        };
        var active = true;
        for (st.records) |r| {
            const w = r.tokens[0].text;
            if (std.mem.eql(u8, w, "variants")) {
                active = try variantActive(c.arena, r.tokens[1..], default);
            } else if (std.mem.eql(u8, w, "layer") or std.mem.eql(u8, w, "templayer")) {
                try c.startDef(&cif, r);
            } else if (cif_ops.get(
                w,
            ) != null and !(side == .input and std.mem.eql(u8, w, "calma"))) {
                if (cif.defs.items.len == 0) {
                    try c.unknown(r.line, "'{s}' before any layer", .{w});
                    continue;
                }
                try cif.ops.append(c.arena, .{ .rec = r, .active = active });
                cif.defs.items[cif.defs.items.len - 1].ops_end = @intCast(cif.ops.items.len);
            } else try c.styleWord(&cif, r);
        }
        assert(cif.ops.items.len <= st.records.len);
        return cif;
    }

    fn startDef(c: *Ctx, cif: *Cif, r: Record) Allocator.Error!void {
        if (r.tokens.len < 2 or r.tokens.len > 3) {
            try c.unknown(
                r.line,
                "'{s}' takes a name and an optional operand list",
                .{r.tokens[0].text},
            );
            return;
        }
        const is_type = cif.side == .input and std.mem.eql(u8, r.tokens[0].text, "layer");
        const at: u32 = @intCast(cif.ops.items.len);
        const d: u32 = @intCast(cif.defs.items.len);
        const operand = if (r.tokens.len == 3) r.tokens[2].text else "";
        try cif.defs.append(
            c.arena,
            .{
                .name = r.tokens[1].text,
                .is_type = is_type,
                .line = r.line,
                .operand = operand,
                .ops_start = at,
                .ops_end = at,
            },
        );
        if (!is_type) try cif.def_index.put(c.arena, r.tokens[1].text, d);
        assert(cif.defs.items.len == d + 1);
    }

    /// A style-level line of a CIF style.
    fn styleWord(c: *Ctx, cif: *Cif, r: Record) Allocator.Error!void {
        assert(cif_ops.get(r.tokens[0].text) == null or cif.side == .input);
        const w = r.tokens[0].text;
        if (std.mem.eql(u8, w, "scalefactor")) {
            if (try c.scalefactor(r)) |s| cif.unit_nm = s.unit;
        } else if (std.mem.eql(u8, w, "gridlimit") and r.tokens.len == 2) {
            const n = Decimal.parse(r.tokens[1].text) orelse return c.unknown(
                r.line,
                "gridlimit takes a number",
                .{},
            );
            cif.grid_nm = n.mul(cif.unit_nm);
            cif.gridlimit = n.toInt() orelse 0;
        } else if (std.mem.eql(u8, w, "options")) {
            try c.aggregate(
                .{
                    .severity = .info,
                    .code = .deferred,
                    .where = cif.where,
                    .keyword = w,
                    .why = "label and reading options, read with connectivity (phase 6)",
                },
                r.line,
            );
        } else if (std.mem.eql(u8, w, "calma") and r.tokens.len == 4) {
            const l = std.fmt.parseInt(i64, r.tokens[2].text, 10) catch return c.unknown(
                r.line,
                "calma takes a layer and a datatype number",
                .{},
            );
            const d = std.fmt.parseInt(i64, r.tokens[3].text, 10) catch return c.unknown(
                r.line,
                "calma takes a layer and a datatype number",
                .{},
            );
            for (try splitTop(c.arena, r.tokens[1].text)) |name| try cif.calma.put(
                c.arena,
                name,
                .{ l, d },
            );
        } else if (std.mem.eql(u8, w, "ignore") and r.tokens.len == 2) {
            for (try splitTop(c.arena, r.tokens[1].text)) |name| try cif.ignored.put(
                c.arena,
                name,
                {},
            );
        } else {
            try c.unknown(r.line, "'{s}' in {s}", .{ w, cif.where });
        }
    }

    /// The derivation of def `d`, made once. A def that names itself, or
    /// nests deeper than `nesting_max`, is an error and `unsupported`.
    // Mutual recursion with operandNode is bounded by `depth`.
    fn defExpr(c: *Ctx, cif: *Cif, d: u32, depth: u32) Allocator.Error!NodeId {
        const def = &cif.defs.items[d];
        switch (def.state) {
            .done => return def.expr,
            .busy => {
                try c.unknown(
                    def.line,
                    "{s} layer '{s}' refers to itself",
                    .{ cif.where, def.name },
                );
                return c.unsupportedNode("cycle");
            },
            .todo => {},
        }
        if (depth > nesting_max) {
            try c.unknown(
                def.line,
                "{s} layer '{s}' nests deeper than {d}",
                .{ cif.where, def.name, nesting_max },
            );
            return c.unsupportedNode("nesting");
        }
        def.state = .busy;
        var cur = if (def.operand.len > 0 and !try c.namesNoLayer(cif, def.operand, def.line))
            try c.operandNode(cif, def.operand, def.line, depth + 1)
        else
            try c.g().node(c.arena, .empty, &.{}, &.{});
        for (cif.ops.items[def.ops_start..def.ops_end]) |o| cur = try c.applyOp(
            cif,
            d,
            cur,
            o,
            depth,
        );
        const again = &cif.defs.items[d];
        again.state = .done;
        again.expr = cur;
        assert(cif.defs.items[d].state == .done);
        return cur;
    }

    fn unsupportedNode(c: *Ctx, what: []const u8) Allocator.Error!NodeId {
        const n = try c.g().intern(c.arena, what);
        return c.g().node(
            c.arena,
            .unsupported,
            &.{},
            &.{.{ .key = .what, .value = .{ .name = n } }},
        );
    }

    /// The union an operand list names: CIF names (input side), or this
    /// style's layers and Magic type lists (output side).
    fn operandNode(
        c: *Ctx,
        cif: *Cif,
        text: []const u8,
        line: u32,
        depth: u32,
    ) Allocator.Error!NodeId {
        var parts: std.ArrayList(NodeId) = .empty;
        var types: std.ArrayList(u8) = .empty;
        for (try splitTop(c.arena, text)) |name| {
            if (cif.def_index.get(name)) |d| {
                try parts.append(c.arena, try c.defExpr(cif, d, depth));
            } else if (cif.side == .output) {
                try types.print(
                    c.arena,
                    "{s}{s}",
                    .{ if (types.items.len == 0) "" else ",", name },
                );
            } else try parts.append(c.arena, try c.cifName(cif, name, line));
        }
        if (types.items.len > 0) {
            const layer = try c.operandLayer(types.items, line);
            try parts.append(
                c.arena,
                if (layer) |l| try c.g().ref(c.arena, l) else try c.unsupportedNode(types.items),
            );
        }
        assert(parts.items.len > 0);
        return c.g().node(c.arena, .@"or", parts.items, &.{});
    }

    /// A cifinput name: a GDS layer (`calma`), or one only `copyup` makes
    /// (empty on a flat layout).
    fn cifName(c: *Ctx, cif: *Cif, name: []const u8, line: u32) Allocator.Error!NodeId {
        if (cif.calma.get(name)) |p| {
            if (cif.ignored.contains(name)) {
                const fmt = "'{s}' is listed in 'ignore' but used here: " ++
                    "read as its GDS layer {d}/{d}";
                try c.report.add(.warning, .assumed, line, fmt, .{ name, p[0], p[1] });
            }
            return c.g().node(c.arena, .gds, &.{}, &.{
                .{ .key = .layer, .value = .{ .int = p[0] } },
                .{ .key = .datatype, .value = .{ .int = p[1] } },
            });
        }
        if (copiedUp(cif, name)) return c.g().node(c.arena, .empty, &.{}, &.{});
        try c.unknown(line, "'{s}' is not a layer of {s}", .{ name, cif.where });
        return c.unsupportedNode(name);
    }

    /// Does a `copyup` line of this style name `name`?
    fn copiedUp(cif: *const Cif, name: []const u8) bool {
        for (cif.ops.items) |o| {
            if (!std.mem.eql(u8, o.rec.tokens[0].text, "copyup") or o.rec.tokens.len != 2) continue;
            var it = std.mem.splitScalar(u8, o.rec.tokens[1].text, ',');
            while (it.next()) |n| if (std.mem.eql(u8, n, name)) return true;
        }
        return false;
    }

    fn cifLength(c: *Ctx, cif: *const Cif, tok: Token, line: u32) Allocator.Error!?decimal.Length {
        const v = Decimal.parse(tok.text) orelse {
            try c.unknown(line, "'{s}' is not a number", .{tok.text});
            return null;
        };
        const nm = v.mul(cif.unit_nm) orelse return null;
        return .{ .um = nm.shift(-3) };
    }

    fn applyOp(
        c: *Ctx,
        cif: *Cif,
        d: u32,
        cur: NodeId,
        o: OpRec,
        depth: u32,
    ) Allocator.Error!NodeId {
        const r = o.rec;
        assert(r.tokens.len > 0);
        if (!o.active) {
            try c.note(cif, .info, .deferred, "inactive under the default variant", r);
            return cur;
        }
        const kind = cif_ops.get(r.tokens[0].text).?;
        switch (kind) {
            .@"and", .and_not, .@"or" => {
                if (r.tokens.len != 2) return c.badOp(r, "takes one operand list");
                if (try c.namesNoLayer(cif, r.tokens[1].text, r.line)) return cur;
                const arg = try c.operandNode(cif, r.tokens[1].text, r.line, depth + 1);
                const op: schema.Op = switch (kind) {
                    .@"or" => .@"or",
                    .@"and" => .@"and",
                    else => .not,
                };
                return c.g().node(c.arena, op, &.{ cur, arg }, &.{});
            },
            .grow, .shrink => return c.sizeOp(cif, cur, r, kind),
            .close => return c.closeOp(cif, cur, r),
            .squares, .squares_grid => return c.squaresOp(cif, d, cur, r, kind),
            .copyup => try c.note(cif, .warning, .approximated, "copies the layer to parent " ++
                "cells; read flat, where the copied layer is empty, so on a hierarchical " ++
                "layout Magic may see more", r),
            .labels => try c.note(cif, .info, .deferred, "labels attached to types, read " ++
                "with connectivity (phase 6)", r),
            .output_data => try c.note(cif, .info, .deferred, "GDS output data, for the " ++
                "layer map writer (phase 7)", r),
            .grow_min => return c.growMinOp(cif, cur, r),
            .bridge => return c.bridgeOp(cif, cur, r),
            .mask_hints => {
                // Hints are stored only when `gds read` is told to (`gds maskhints`) and only
                // for a layer whose output style has a mask-hints operation; the PDK's rc
                // does not, so the geometry is empty (measured, docs/verification.md 18).
                if (cif.side == .output) try c.note(cif, .warning, .assumed, "reads no " ++
                    "geometry: mask hints exist only when `gds read` is asked to make them, " ++
                    "which sky130's rc does not (measured: empty)", r);
            },
            .boundary => return c.boundaryOp(cif, cur, r),
            .bloat_all => {
                if (cif.side == .input or r.tokens.len != 3) return c.unsupportedOp(cif, r);
                // `bloat-all seeds into`: the material of `into` connected to `seeds`,
                // or'ed with the layer (docs/verification.md 7).
                const seeds = try c.operandNode(cif, r.tokens[1].text, r.line, depth + 1);
                const into = try c.operandNode(cif, r.tokens[2].text, r.line, depth + 1);
                const grown = try c.g().node(c.arena, .interacting, &.{ into, seeds }, &.{});
                return c.g().node(c.arena, .@"or", &.{ cur, grown }, &.{});
            },
            .unsupported => return c.unsupportedOp(cif, r),
        }
        return cur;
    }

    fn unsupportedOp(c: *Ctx, cif: *const Cif, r: Record) Allocator.Error!NodeId {
        const w = r.tokens[0].text;
        const why = unsupported_why.get(w) orelse "no general geometric meaning";
        const fmt = "'{s}' in {s} has no canonical operation: {s}. Dialects that can say it: none";
        try c.report.add(.@"error", .unsupported, r.line, fmt, .{ w, cif.where, why });
        return c.unsupportedNode(w);
    }

    /// Is `text` a cifinput list of names no line of the style defines? Magic
    /// ignores such an operation (measured, docs/verification.md 7).
    fn namesNoLayer(c: *Ctx, cif: *const Cif, text: []const u8, line: u32) Allocator.Error!bool {
        if (cif.side != .input) return false;
        var it = std.mem.splitScalar(u8, text, ',');
        while (it.next()) |n| {
            if (cif.calma.get(n) != null or cif.def_index.get(n) != null) return false;
            if (copiedUp(cif, n)) return false;
        }
        const fmt = "'{s}' names no layer of {s}: Magic ignores the operation (measured)";
        try c.report.add(.warning, .assumed, line, fmt, .{ text, cif.where });
        return true;
    }

    /// One more line for the aggregated row of `r`'s keyword in this style.
    fn note(
        c: *Ctx,
        cif: *const Cif,
        severity: schema.Severity,
        code: schema.Code,
        why: []const u8,
        r: Record,
    ) Allocator.Error!void {
        const a: Agg = .{
            .severity = severity,
            .code = code,
            .where = cif.where,
            .keyword = r.tokens[0].text,
            .why = why,
        };
        try c.aggregate(a, r.line);
    }

    /// `grow d` / `shrink d`: every edge out (in) by d, corners square as Magic's tiles are.
    fn sizeOp(
        c: *Ctx,
        cif: *const Cif,
        cur: NodeId,
        r: Record,
        kind: OpKind,
    ) Allocator.Error!NodeId {
        assert(kind == .grow or kind == .shrink);
        if (r.tokens.len != 2) return c.badOp(r, "takes one distance");
        const got = try c.cifLength(cif, r.tokens[1], r.line);
        var len = got orelse return c.badOp(r, "takes one distance");
        if (kind == .shrink) len.um = len.um.negate();
        const corner = try c.g().intern(c.arena, "square");
        return c.g().node(c.arena, .size, &.{cur}, &.{
            .{ .key = .dx, .value = .{ .len = len } },
            .{ .key = .dy, .value = .{ .len = len } },
            .{ .key = .corner, .value = .{ .name = corner } },
        });
    }

    /// Magic's integer unit in micrometres: the layout grid, `lambda * N / D` for the rc's
    /// `scalegrid N D`, else half of lambda, which is what sky130's rc sets.
    fn layoutUnit(c: *Ctx, cif: *const Cif, r: Record) Allocator.Error!?decimal.Length {
        const lam = c.lambda_nm orelse {
            try c.unknown(r.line, "'{s}': lambda is unknown", .{r.tokens[0].text});
            return null;
        };
        var nm = lam.divInt(2) orelse return null;
        if (c.rc.scalegrid) |sg| {
            const scaled = lam.mul(Decimal.fromInt(sg[0])) orelse return null;
            nm = scaled.divInt(sg[1]) orelse return null;
        } else try c.note(cif, .warning, .assumed, "the layout unit its arithmetic runs in is " ++
            "taken as half of lambda (what sky130's rc sets with `scalegrid 1 2`): no rc " ++
            "was read", r);
        return .{ .um = nm.shift(-3) };
    }

    /// The options `grow_min` and `bridge` share: the layout unit and the output grid.
    fn cifGridOpts(
        c: *Ctx,
        cif: *const Cif,
        r: Record,
        opts: *std.ArrayList(Opt),
    ) Allocator.Error!bool {
        const unit = try c.layoutUnit(cif, r) orelse return false;
        try opts.append(c.arena, .{ .key = .unit, .value = .{ .len = unit } });
        if (cif.gridlimit > 1) {
            const grid = unit.um.mul(Decimal.fromInt(cif.gridlimit)) orelse return false;
            try opts.append(c.arena, .{ .key = .grid, .value = .{ .len = .{ .um = grid } } });
        }
        return true;
    }

    /// `grow-min d`: narrow or short tiles grow to `d` (docs/verification.md 18).
    fn growMinOp(c: *Ctx, cif: *const Cif, cur: NodeId, r: Record) Allocator.Error!NodeId {
        if (r.tokens.len != 2) return c.badOp(r, "takes one distance");
        const got = try c.cifLength(cif, r.tokens[1], r.line);
        const d = got orelse return c.badOp(r, "takes one distance");
        var opts: std.ArrayList(Opt) = .empty;
        try opts.append(c.arena, .{ .key = .value, .value = .{ .len = d } });
        if (!try c.cifGridOpts(cif, r, &opts)) return c.unsupportedNode("grow-min");
        return c.g().node(c.arena, .grow_min, &.{cur}, opts.items);
    }

    /// `bridge spacing width`: the gap and overlap limits of a bridge between corners.
    fn bridgeOp(c: *Ctx, cif: *const Cif, cur: NodeId, r: Record) Allocator.Error!NodeId {
        if (r.tokens.len != 3) return c.badOp(r, "takes a spacing and a width");
        const g1 = try c.cifLength(cif, r.tokens[1], r.line);
        const g2 = try c.cifLength(cif, r.tokens[2], r.line);
        const gap = g1 orelse return c.badOp(r, "takes distances");
        const width = g2 orelse return c.badOp(r, "takes distances");
        var opts: std.ArrayList(Opt) = .empty;
        try opts.append(c.arena, .{ .key = .value, .value = .{ .len = width } });
        try opts.append(c.arena, .{ .key = .spacing, .value = .{ .len = gap } });
        if (!try c.cifGridOpts(cif, r, &opts)) return c.unsupportedNode("bridge");
        return c.g().node(c.arena, .bridge, &.{cur}, opts.items);
    }

    /// Input side: the layer so far sets each cell's abutment box. Output side: that box.
    fn boundaryOp(c: *Ctx, cif: *const Cif, cur: NodeId, r: Record) Allocator.Error!NodeId {
        if (cif.side == .input) {
            c.abutment = cur;
            return cur;
        }
        const from = c.abutment orelse {
            try c.note(cif, .warning, .assumed, "no cifinput layer sets the abutment box: " ++
                "read as empty", r);
            return cur;
        };
        const box = try c.g().node(c.arena, .boundary, &.{from}, &.{});
        if (c.g().opOf(cur) == .empty) return box;
        return c.g().node(c.arena, .@"or", &.{ cur, box }, &.{});
    }

    fn badOp(c: *Ctx, r: Record, why: []const u8) Allocator.Error!NodeId {
        try c.unknown(r.line, "'{s}' {s}", .{ r.tokens[0].text, why });
        return c.unsupportedNode(r.tokens[0].text);
    }

    /// `close A`: holes under area A filled.
    fn closeOp(c: *Ctx, cif: *const Cif, cur: NodeId, r: Record) Allocator.Error!NodeId {
        assert(std.mem.eql(u8, r.tokens[0].text, "close"));
        const v = if (r.tokens.len == 2) Decimal.parse(r.tokens[1].text) else null;
        const unit2 = cif.unit_nm.mul(cif.unit_nm).?;
        const nm2 = (v orelse return c.badOp(r, "takes one area")).mul(unit2) orelse return c.badOp(
            r,
            "takes one area",
        );
        try c.aggregate(
            .{
                .severity = .warning,
                .code = .assumed,
                .where = cif.where,
                .keyword = "close",
                .why = "fills holes whose area is below the value: strictly below (lt) " ++
                    "is assumed, not measured",
            },
            r.line,
        );
        const lt = try c.g().intern(c.arena, "lt");
        const holes = try c.g().node(c.arena, .holes, &.{cur}, &.{});
        const small = try c.g().node(c.arena, .with_area, &.{holes}, &.{
            .{ .key = .value, .value = .{ .area = nm2.shift(-6) } },
            .{ .key = .cmp, .value = .{ .name = lt } },
        });
        return c.g().node(c.arena, .@"or", &.{ cur, small }, &.{});
    }

    /// `squares[-grid] border size space [xpitch ypitch]`: contact cuts.
    fn squaresOp(
        c: *Ctx,
        cif: *Cif,
        d: u32,
        cur: NodeId,
        r: Record,
        kind: OpKind,
    ) Allocator.Error!NodeId {
        assert(kind == .squares or kind == .squares_grid);
        if (r.tokens.len != 4 and r.tokens.len != 6) return c.badOp(
            r,
            "takes border, size, space and an optional grid",
        );
        var v: [5]decimal.Length = undefined;
        for (r.tokens[1..], 0..) |t, i| v[i] = try c.cifLength(
            cif,
            t,
            r.line,
        ) orelse return c.badOp(
            r,
            "takes distances",
        );
        var opts: std.ArrayList(Opt) = .empty;
        try opts.appendSlice(c.arena, &.{
            .{ .key = .border, .value = .{ .len = v[0] } },
            .{ .key = .size, .value = .{ .len = v[1] } },
            .{ .key = .spacing, .value = .{ .len = v[2] } },
        });
        if (r.tokens.len == 6) try opts.appendSlice(c.arena, &.{
            .{ .key = .grid_x, .value = .{ .len = v[3] } },
            .{ .key = .grid_y, .value = .{ .len = v[4] } },
        });
        if (kind == .squares) try opts.append(
            c.arena,
            .{ .key = .centered, .value = .{ .flag = true } },
        );
        if (cif.side == .output) try cif.implied.append(
            c.arena,
            .{ .def = d, .line = r.line, .border = v[0], .size = v[1], .space = v[2], .base = cur },
        );
        return c.g().node(c.arena, .squares_grid, &.{cur}, opts.items);
    }

    /// The GDS pair the first name of def `d`'s operand list stands for.
    // tidy: allow-fn(recursion) depth bound: nesting_max, checked on entry
    fn principalGds(cif: *const Cif, d: u32, depth: u32) ?[2]i64 {
        if (depth > nesting_max) return null;
        const op = cif.defs.items[d].operand;
        const first = op[0 .. std.mem.indexOfScalar(u8, op, ',') orelse op.len];
        if (cif.calma.get(first)) |p| return p;
        if (cif.def_index.get(first)) |i| return principalGds(cif, i, depth + 1);
        return null;
    }

    /// Names every type, makes its layer, and the connections its contacts
    /// make. A type takes a GDS table name when its first `cifinput` operand
    /// is that GDS pair and the name is one of its own Magic names (`met1`
    /// of `metal1,m1,met1`); otherwise it keeps its first Magic name. (Many
    /// types read from one pair, `diff` or `tap`, so the pair alone names none.)
    fn finishTypes(c: *Ctx) Allocator.Error!void {
        var chosen = try c.arena.alloc(?[]const u8, c.types.items.len);
        @memset(chosen, null);
        for (c.layer_names) |row| {
            const owner = c.names.get(row.name) orelse continue;
            const gds = c.types.items[owner].gds orelse continue;
            if (gds[0] == row.layer and gds[1] == row.datatype) chosen[owner] = row.name;
        }
        for (c.types.items, chosen) |*ty, ch| {
            const name = ch orelse ty.names[0];
            ty.layer = try c.g().intern(c.arena, name);
            var aliases: std.ArrayList(ir.Name) = .empty;
            for (ty.names) |n| if (!std.mem.eql(u8, n, name)) try aliases.append(
                c.arena,
                try c.g().intern(c.arena, n),
            );
            const expr = ty.expr orelse try c.g().node(c.arena, .empty, &.{}, &.{});
            try c.rules.layers.append(
                c.arena,
                .{ .name = ty.layer, .expr = expr, .aliases = aliases.items },
            );
        }
        for (c.contacts.items) |k| {
            const res = c.types.items[k.t].residues;
            for (res[0 .. res.len - 1], res[1..]) |a, b| try c.rules.connects.append(c.arena, .{
                .a = c.types.items[a].layer,
                .b = c.types.items[b].layer,
                .via = c.types.items[k.t].layer,
                .line = k.line,
            });
        }
        assert(c.rules.layers.items.len >= c.types.items.len);
    }

    fn onConnect(c: *Ctx, s: records.Section) Allocator.Error!void {
        for (s.records) |r| {
            if (r.tokens.len != 2) {
                try c.unknown(r.line, "a connect line is two type lists", .{});
                continue;
            }
            const a = try c.operandLayer(r.tokens[0].text, r.line) orelse continue;
            const b = try c.operandLayer(r.tokens[1].text, r.line) orelse continue;
            try c.rules.connects.append(c.arena, .{ .a = a, .b = b, .via = null, .line = r.line });
        }
    }

    // ---- drc ----

    const Drc = struct {
        unit_nm: Decimal,
        cond: []const ir.Cond = &.{},
        switch_name: ?ir.Name,
        metric: ir.Name,
    };

    fn onDrc(c: *Ctx, s: records.Section) Allocator.Error!void {
        const all = try c.styles(s.records);
        if (all.len == 0) return;
        const chosen = pick(all, c.rc.drc_style);
        try c.otherStyles(
            "drc",
            all,
            chosen,
            "only the default drc style is read (the first, or the rc's `drc style`)",
        );
        const st = all[chosen];
        const lam = c.lambda_nm orelse blk: {
            try c.unknown(
                s.line,
                "drc values have no unit: no cifoutput scalefactor gives lambda; read as nm",
                .{},
            );
            break :blk Decimal.fromInt(1);
        };
        var drc: Drc = .{
            .unit_nm = lam,
            .switch_name = try c.addSwitch("drc", st, defaultVariant(st, c.rc.drc_style)),
            .metric = try c.g().intern(
                c.arena,
                if (c.rc.euclidean orelse false) "euclidean" else "square",
            ),
        };
        if (c.rc.euclidean == null) {
            const why = if (c.rc.given)
                "the rc script does not set `drc euclidean`"
            else
                "no rc script was read";
            try c.report.add(.warning, .assumed, s.line, "metric square (Magic measures corners " ++
                "Manhattan unless the rc says `drc euclidean on`): {s}", .{why});
        }
        for (st.records) |r| try c.drcLine(&drc, r, lam);
        assert(chosen < all.len);
    }

    fn drcLine(c: *Ctx, drc: *Drc, r: Record, lam: Decimal) Allocator.Error!void {
        assert(!drc.unit_nm.isZero());
        const w = r.tokens[0].text;
        if (std.mem.eql(u8, w, "scalefactor")) {
            const n = if (r.tokens.len == 2) std.fmt.parseInt(
                i64,
                r.tokens[1].text,
                10,
            ) catch 0 else 0;
            if (n <= 0) return c.unknown(
                r.line,
                "drc scalefactor takes a whole number above 0",
                .{},
            );
            drc.unit_nm = lam.divInt(n) orelse return c.unknown(
                r.line,
                "lambda / {d} has no exact decimal",
                .{n},
            );
        } else if (std.mem.eql(u8, w, "cifstyle")) {
            // Read before cifoutput (`drcCifStyle`).
        } else if (std.mem.eql(u8, w, "variants")) {
            drc.cond = try c.condition(drc.switch_name, r);
        } else if (drc_rules.get(w)) |spec| {
            try c.lowerRule(drc, spec, r);
        } else try c.unknown(r.line, "unknown drc rule '{s}'", .{w});
    }

    fn condition(c: *Ctx, switch_name: ?ir.Name, r: Record) Allocator.Error![]const ir.Cond {
        const list = try variantList(c.arena, r.tokens[1..]) orelse return &.{};
        const name = switch_name orelse {
            try c.unknown(r.line, "'variants' in a style that declares none", .{});
            return &.{};
        };
        var values: std.ArrayList(ir.Name) = .empty;
        for (list) |v| try values.append(c.arena, try c.g().intern(c.arena, v));
        return c.arena.dupe(ir.Cond, &.{.{ .name = name, .values = values.items }});
    }

    const Arg = enum { set, cif, len, area, int, flags, plane };
    const Slot = struct { arg: Arg, key: ?Key = null };
    const RuleSpec = struct {
        op: schema.Op,
        slots: []const Slot,
        fixed: ?Key = null,
        dimensional: bool = true,
        minimum: bool = true,
    };

    fn lowerRule(c: *Ctx, drc: *const Drc, spec: RuleSpec, r: Record) Allocator.Error!void {
        assert(drc_rules.get(r.tokens[0].text) != null);
        const last = r.tokens[r.tokens.len - 1];
        const message: ?Token = if (r.tokens.len > 1 and last.quoted) last else null;
        const args = r.tokens[1 .. r.tokens.len - @intFromBool(message != null)];
        var b: Build = .{};
        if (!try c.ruleArgs(drc, spec, r, args, &b)) return;
        const g_ = c.g();
        if (spec.dimensional) {
            try b.opts.append(c.arena, .{ .key = .metric, .value = .{ .name = drc.metric } });
            try b.opts.append(
                c.arena,
                .{ .key = .angled, .value = .{ .name = try g_.intern(c.arena, "axis") } },
            );
        }
        if (spec.minimum) try b.opts.append(
            c.arena,
            .{ .key = .cmp, .value = .{ .name = try g_.intern(c.arena, "lt") } },
        );
        try c.measured(spec, &b);
        if (spec.fixed) |k| try b.opts.append(c.arena, .{ .key = k, .value = .{ .flag = true } });
        var op = spec.op;
        if (spec.fixed == .overhang) {
            if (!try c.overhangEdge(r, args, &b)) return;
            op = .edge_rule;
        }
        var inputs = b.inputs.items;
        if (spec.op == .space and inputs.len == 2 and inputs[0] == inputs[1]) inputs = inputs[0..1];
        if (spec.op == .area) inputs[0] = try c.areaOperand(args[0].text, r.line, inputs[0]);
        const expr = try g_.node(c.arena, op, inputs, b.opts.items);
        const text = if (message) |m| m.text else "";
        if (message != null and message.?.unterminated) {
            try c.report.add(
                .warning,
                .assumed,
                r.line,
                "message has no closing quote: read to the end of the line",
                .{},
            );
        }
        var ids = try ruleIds(c.arena, text);
        var fallback: [1][]const u8 = undefined;
        if (ids.len == 0) {
            fallback[0] = try c.arena.print("magic.{d}", .{r.line});
            const why = "no rule id in the message: named '{s}'";
            try c.report.add(.warning, .assumed, r.line, why, .{fallback[0]});
            ids = &fallback;
        }
        for (ids) |id| try c.rules.checks.append(c.arena, .{
            .id = id,
            .stage = .drc,
            .message = text,
            .expr = expr,
            .condition = drc.cond,
            .file = c.path,
            .line = r.line,
        });
    }

    /// `overhang layers2 layers1 d` as the edge rule Magic makes of it
    /// (`drcOverhang`): `edge4way layers1 space/p2,layers2 d layers1,layers2
    /// space/p2,layers2 d`, p2 the plane of layers2's first type. `b` holds
    /// the inputs (layers2, layers1) and the value; false after a row.
    fn overhangEdge(c: *Ctx, r: Record, args: []const Token, b: *Build) Allocator.Error!bool {
        assert(b.inputs.items.len == 2);
        const set = try c.evalSet(args[0].text, r.line, 0, .report) orelse return false;
        if (set.neg or set.types.len == 0) {
            try c.unknown(r.line, "overhang: '{s}' names no type", .{args[0].text});
            return false;
        }
        const plane = c.planes.items[c.types.items[set.types[0]].plane][0];
        const far_text = try c.arena.print("space/{s},{s}", .{ plane, args[0].text });
        const ok_text = try c.arena.print("{s},{s}", .{ args[1].text, args[0].text });
        const far = try c.operandLayer(far_text, r.line) orelse return false;
        const ok = try c.operandLayer(ok_text, r.line) orelse return false;
        const d = for (b.opts.items) |o| {
            if (o.key == .value) break o.value;
        } else unreachable; // the rule's distance slot
        const near = b.inputs.items[1];
        b.inputs.items[0] = near;
        b.inputs.items[1] = try c.g().ref(c.arena, far);
        try b.opts.appendSlice(c.arena, &.{
            .{ .key = .ok_types, .value = .{ .name = ok } },
            .{ .key = .corner_types, .value = .{ .name = far } },
            .{ .key = .corner_distance, .value = d },
            .{ .key = .four_way, .value = .{ .flag = true } },
        });
        return true;
    }

    /// The regions an `area` rule checks: those holding a type that is not
    /// a contact. A region of contact tiles alone is not checked (measured:
    /// a lone mcon is not flagged by met1.6, docs/verification.md 7).
    fn areaOperand(c: *Ctx, text: []const u8, line: u32, all: NodeId) Allocator.Error!NodeId {
        const set = try c.evalSet(text, line, 0, .quiet) orelse return all;
        if (set.neg) return all;
        var plain: std.ArrayList(u16) = .empty;
        for (set.types) |t| if (c.types.items[t].residues.len == 0) try plain.append(c.arena, t);
        if (plain.items.len == set.types.len or plain.items.len == 0) return all;
        const some = try c.setNode(.{ .types = plain.items, .spaces = set.spaces });
        assert(plain.items.len < set.types.len);
        return c.g().node(c.arena, .interacting, &.{ all, some }, &.{});
    }

    /// Magic's measured defaults (docs/verification.md 1, fixtures on type
    /// layers): no shielding; two shapes touching at a corner flagged by
    /// width and spacing; acute tips not flagged by width or spacing (only by
    /// an angle rule). `cif*` rules were not measured, so they get none.
    fn measured(c: *Ctx, spec: RuleSpec, b: *Build) Allocator.Error!void {
        if (spec.slots[0].arg != .set) return;
        const g_ = c.g();
        switch (spec.op) {
            .width, .space => {
                try b.opts.appendSlice(c.arena, &.{
                    .{ .key = .shielded, .value = .{ .flag = false } },
                    .{
                        .key = .corner_touch,
                        .value = .{ .name = try g_.intern(c.arena, "measured") },
                    },
                    .{ .key = .acute, .value = .{ .name = try g_.intern(c.arena, "ignored") } },
                });
            },
            .enclose => try b.opts.append(
                c.arena,
                .{ .key = .shielded, .value = .{ .flag = false } },
            ),
            else => {},
        }
        assert(b.opts.items.len > 0 or spec.op != .width);
    }

    const Build = struct {
        inputs: std.ArrayList(NodeId) = .empty,
        opts: std.ArrayList(Opt) = .empty,
    };

    /// Reads `args` by `spec.slots` into `b`; false after an error row.
    fn ruleArgs(
        c: *Ctx,
        drc: *const Drc,
        spec: RuleSpec,
        r: Record,
        args: []const Token,
        b: *Build,
    ) Allocator.Error!bool {
        var i: usize = 0;
        for (spec.slots) |slot| {
            if (slot.arg == .flags) {
                i = try c.ruleFlags(r, args, i, b) orelse return false;
                continue;
            }
            if (i >= args.len) {
                if (slot.arg == .plane) continue;
                try c.unknown(r.line, "'{s}' needs more arguments", .{r.tokens[0].text});
                return false;
            }
            const tok = args[i];
            i += 1;
            const value: ir.Value = switch (slot.arg) {
                .set => .{ .name = try c.operandLayer(tok.text, r.line) orelse return false },
                .cif => .{
                    .name = try c.cifRuleLayer(tok.text, r.line, drc.unit_nm) orelse return false,
                },
                .len, .area => drcValue(drc, tok, slot.arg == .area) orelse {
                    try c.unknown(r.line, "'{s}' is not a number", .{tok.text});
                    return false;
                },
                .int => .{ .int = std.fmt.parseInt(i64, tok.text, 10) catch {
                    try c.unknown(r.line, "'{s}' is not a whole number", .{tok.text});
                    return false;
                } },
                .plane => .{ .name = try c.g().intern(c.arena, tok.text) },
                .flags => unreachable,
            };
            if (slot.key) |k| {
                try b.opts.append(c.arena, .{ .key = k, .value = value });
            } else try b.inputs.append(c.arena, try c.g().ref(c.arena, value.name));
        }
        if (i < args.len) {
            try c.unknown(r.line, "'{s}': unexpected '{s}'", .{ r.tokens[0].text, args[i].text });
            return false;
        }
        assert(i == args.len);
        return true;
    }

    fn drcValue(drc: *const Drc, tok: Token, area: bool) ?ir.Value {
        const v = Decimal.parse(tok.text) orelse return null;
        if (!area) return .{ .len = .{ .um = (v.mul(drc.unit_nm) orelse return null).shift(-3) } };
        const unit2 = drc.unit_nm.mul(drc.unit_nm) orelse return null;
        return .{ .area = (v.mul(unit2) orelse return null).shift(-6) };
    }

    /// Adjacency keywords from `args[i..]`; the index after them, or null after a row.
    fn ruleFlags(
        c: *Ctx,
        r: Record,
        args: []const Token,
        start: usize,
        b: *Build,
    ) Allocator.Error!?usize {
        var i = start;
        while (i < args.len) : (i += 1) {
            const k = rule_flags.get(args[i].text) orelse break;
            if (k != .corner_ok) {
                try b.opts.append(c.arena, .{ .key = k, .value = .{ .flag = true } });
                continue;
            }
            if (i + 1 >= args.len) {
                try c.unknown(r.line, "corner_ok needs a type list", .{});
                return null;
            }
            i += 1;
            const n = try c.operandLayer(args[i].text, r.line) orelse return null;
            try b.opts.append(c.arena, .{ .key = .corner_ok, .value = .{ .name = n } });
        }
        assert(i <= args.len);
        return i;
    }

    /// The named layer for CIF layer `name` of the drc cifstyle.
    fn cifRuleLayer(
        c: *Ctx,
        name: []const u8,
        line: u32,
        unit_nm: Decimal,
    ) Allocator.Error!?ir.Name {
        const cif = if (c.drc_cif) |*x| x else {
            try c.unknown(line, "a cif rule, but no drc cifstyle was read", .{});
            return null;
        };
        if (!unit_nm.eql(cif.unit_nm)) {
            try c.report.add(
                .warning,
                .assumed,
                line,
                "cif rule values read in drc units, which differ from the cifstyle's units",
                .{},
            );
        }
        if (cif.named.get(name)) |n| return n;
        const d = cif.def_index.get(name) orelse {
            try c.unknown(line, "'{s}' is not a layer of {s}", .{ name, cif.where });
            return null;
        };
        const taken = c.names.contains(
            name,
        ) or c.operands.contains(name) or c.aliases.contains(name);
        const n = try c.g().intern(
            c.arena,
            if (taken) try c.arena.print("cif.{s}", .{name}) else name,
        );
        try c.rules.layers.append(c.arena, .{ .name = n, .expr = cif.defs.items[d].expr });
        try cif.named.put(c.arena, name, n);
        assert(cif.named.contains(name));
        return n;
    }

    fn hasSquares(c: *Ctx, cif: *const Cif, def: Def) bool {
        _ = c;
        for (cif.ops.items[def.ops_start..def.ops_end]) |o| {
            const w = o.rec.tokens[0].text;
            if (std.mem.eql(u8, w, "squares") or std.mem.eql(u8, w, "squares-grid")) return true;
        }
        return false;
    }

    /// The layer a cut layer of the export style is checked on: the one the
    /// GDS table names for the def's `calma <layer> <datatype>` line (none:
    /// the cut is not reported).
    fn exportCutLayer(c: *Ctx, cif: *const Cif, def: Def) Allocator.Error!?ir.Name {
        for (cif.ops.items[def.ops_start..def.ops_end]) |o| {
            const t = o.rec.tokens;
            if (!std.mem.eql(u8, t[0].text, "calma") or t.len != 3) continue;
            const l = std.fmt.parseInt(i64, t[1].text, 10) catch continue;
            const d = std.fmt.parseInt(i64, t[2].text, 10) catch continue;
            for (c.layer_names) |row| {
                if (row.layer != l or row.datatype != d) continue;
                return try c.g().intern(c.arena, row.name);
            }
        }
        return null;
    }

    /// Three checks per contact-cut layer of a cifoutput style (PLAN 6:
    /// cut width `eq size`, cut space `ge space`, enclosure `ge border`): the
    /// drc cifstyle's (checked on its CIF layer) or, with `gds_layer`, the GDS
    /// style's (checked on the layer its GDS pair names).
    fn impliedRules(c: *Ctx, cif: *Cif, gds_layer: bool) Allocator.Error!void {
        for (cif.implied.items) |im| {
            const name = cif.defs.items[im.def].name;
            const cut = (if (gds_layer)
                try c.exportCutLayer(cif, cif.defs.items[im.def])
            else
                try c.cifRuleLayer(name, im.line, cif.unit_nm)) orelse continue;
            const base = try c.g().intern(c.arena, try c.arena.print("{s}.cut_area", .{name}));
            try c.rules.layers.append(c.arena, .{ .name = base, .expr = im.base });
            const cut_ref = try c.g().ref(c.arena, cut);
            const base_ref = try c.g().ref(c.arena, base);
            const ne = try c.g().intern(c.arena, "ne");
            const lt = try c.g().intern(c.arena, "lt");
            const forms = [_]struct {
                what: []const u8,
                op: schema.Op,
                v: decimal.Length,
                cmp: ir.Name,
            }{
                .{ .what = "size", .op = .width, .v = im.size, .cmp = ne },
                .{ .what = "space", .op = .space, .v = im.space, .cmp = lt },
                .{ .what = "border", .op = .enclose, .v = im.border, .cmp = lt },
            };
            for (forms) |f| {
                const ins: []const NodeId = if (f.op == .enclose) &.{
                    cut_ref,
                    base_ref,
                } else &.{cut_ref};
                const expr = try c.g().node(c.arena, f.op, ins, &.{
                    .{ .key = .value, .value = .{ .len = f.v } },
                    .{ .key = .cmp, .value = .{ .name = f.cmp } },
                });
                const id = try c.arena.print("{s}.implied.{s}", .{ name, f.what });
                try c.rules.checks.append(
                    c.arena,
                    .{
                        .id = id,
                        .stage = .drc,
                        .message = "",
                        .expr = expr,
                        .file = c.path,
                        .line = im.line,
                    },
                );
            }
            const fmt = "contact cuts of '{s}' imply {s}.implied.size, .space and .border";
            try c.report.add(.info, .implied, im.line, fmt, .{ name, name });
        }
        assert(cif.side == .output);
    }

    // ---- extract ----

    fn onExtract(c: *Ctx, s: records.Section) Allocator.Error!void {
        const all = try c.styles(s.records);
        if (all.len == 0) return;
        try c.otherStyles(
            "extract",
            all,
            0,
            "only the default extraction style (the first) is read",
        );
        const st = all[0];
        const default = defaultVariant(st, null);
        _ = try c.addSwitch("extract", st, default);
        const where = try c.arena.print("extract style '{s}'", .{st.name});
        var active = true;
        for (st.records) |r| {
            const w = r.tokens[0].text;
            if (std.mem.eql(u8, w, "variants")) {
                active = try variantActive(c.arena, r.tokens[1..], default);
            } else if (std.mem.eql(u8, w, "device") or std.mem.eql(u8, w, "substrate")) {
                if (active) {
                    if (std.mem.eql(u8, w, "device")) try c.device(r) else try c.substrate(r);
                } else try c.aggregate(
                    .{
                        .severity = .info,
                        .code = .deferred,
                        .where = where,
                        .keyword = w,
                        .why = "under an extract variant other than the default",
                    },
                    r.line,
                );
            } else if (extract_deferred.get(w)) |why| {
                try c.aggregate(
                    .{
                        .severity = .info,
                        .code = .deferred,
                        .where = where,
                        .keyword = w,
                        .why = why,
                    },
                    r.line,
                );
            } else try c.unknown(r.line, "unknown extract keyword '{s}'", .{w});
        }
        assert(c.rules.devices.items.len <= s.records.len);
    }

    fn substrate(c: *Ctx, r: Record) Allocator.Error!void {
        if (r.tokens.len < 3) return c.unknown(r.line, "substrate needs types and a node", .{});
        const layer = try c.operandLayer(r.tokens[1].text, r.line) orelse return;
        const net = r.tokens[2].text;
        try c.rules.connects.append(c.arena, .{
            .a = layer,
            .b = try c.g().intern(c.arena, net),
            .via = null,
            .kind = .global,
            .line = r.line,
        });
    }

    /// `device form model seed [types | key=value | +types | -types | number | node]...`: a
    /// device rule of the canonical class `deviceForm` gives the form and the number of
    /// terminal type lists, each terminal named by its place on Magic's netlist line.
    fn device(c: *Ctx, r: Record) Allocator.Error!void {
        const form_word = if (r.tokens.len >= 2) r.tokens[1].text else "";
        const form = device_forms.get(form_word) orelse return c.unknown(
            r.line,
            "a device line is a known form, a model and a type list",
            .{},
        );
        if (r.tokens.len < 4) return c.unknown(r.line, "device {s}: no type list", .{form_word});
        const seed = try c.operandLayer(r.tokens[3].text, r.line) orelse return;
        var lists: std.ArrayList(ir.Name) = .empty;
        var magic_params: std.ArrayList(ir.Pair) = .empty;
        var options: std.ArrayList(ir.Pair) = .empty;
        try options.append(c.arena, .{ .key = "form", .value = form_word });
        for (r.tokens[4..]) |tok| {
            const t = tok.text;
            if (std.mem.indexOfScalar(u8, t, '=')) |eq| {
                try magic_params.append(c.arena, .{ .key = t[0..eq], .value = t[eq + 1 ..] });
            } else if (t[0] == '+' or (t[0] == '-' and Decimal.parse(t) == null)) {
                try putParam(c.arena, &options, if (t[0] == '+') "require" else "exclude", t[1..]);
            } else if (Decimal.parse(t) != null) {
                try putParam(c.arena, &options, "values", t);
            } else if ((try c.evalSet(t, r.line, 0, .quiet)) != null) {
                try lists.append(c.arena, try c.operandLayer(t, r.line) orelse return);
            } else try putParam(c.arena, &options, "substrate", t);
        }
        var has_lw = false;
        for (magic_params.items) |p| has_lw = has_lw or std.mem.eql(u8, p.key, "l") or
            std.mem.eql(u8, p.key, "w");
        const model = r.tokens[2].text;
        const mos = has_lw or std.mem.eql(u8, model, "Ignore");
        const shape = deviceShape(form, lists.items.len, mos);
        const sh = shape orelse return c.unknown(r.line, "device {s} with {d} terminal type " ++
            "lists: no device class has that form", .{ form_word, lists.items.len });
        const class_terms = schema.deviceTerminals(sh.class);
        var terminals: std.ArrayList(ir.Pair) = .empty;
        for (class_terms, sh.slots[0..class_terms.len]) |name, slot| {
            const layer = if (slot == seed_slot) seed else lists.items[slot];
            try terminals.append(c.arena, .{ .key = name, .value = c.g().str(layer) });
        }
        var params: std.ArrayList(ir.Pair) = .empty;
        for (magic_params.items) |p| {
            const parsed = if (p.key.len > 0) paramOf(sh.class, p.key) else null;
            const canon = parsed orelse {
                try c.unknown(r.line, "device {s}: parameter '{s}' has no canonical " ++
                    "measure for class {t}", .{ model, p.key, sh.class });
                continue;
            };
            try params.append(c.arena, .{ .key = canon.name, .value = @tagName(canon.measure) });
            // The name Magic writes it under on the netlist line (`p=pj`).
            const key = try c.arena.print("netlist.{s}", .{canon.name});
            try options.append(c.arena, .{ .key = key, .value = p.value });
        }
        if (sh.note.len > 0) try c.aggregate(.{
            .severity = .info,
            .code = .assumed,
            .where = "extract",
            .keyword = form_word,
            .why = sh.note,
        }, r.line);
        try c.rules.devices.append(c.arena, .{
            .name = model,
            .seed = seed,
            .terminals = terminals.items,
            .params = params.items,
            .class = sh.class,
            .options = options.items,
        });
        assert(terminals.items.len == class_terms.len);
    }
};

/// Adds `key=value`, or appends ` value` to a key given before.
fn putParam(
    arena: Allocator,
    params: *std.ArrayList(ir.Pair),
    key: []const u8,
    value: []const u8,
) Allocator.Error!void {
    for (params.items) |*p| if (std.mem.eql(u8, p.key, key)) {
        p.value = try arena.print("{s} {s}", .{ p.value, value });
        return;
    };
    try params.append(arena, .{ .key = key, .value = value });
}

/// Magic's device forms (`extract` section, `device` keyword).
const DeviceForm = enum {
    mosfet,
    asymmetric,
    msubcircuit,
    subcircuit,
    rsubcircuit,
    csubcircuit,
    resistor,
    capacitor,
    diode,
    pdiode,
    ndiode,
    bjt,
};

const device_forms = std.StaticStringMap(DeviceForm).initComptime(.{
    .{ "mosfet", .mosfet },
    .{ "asymmetric", .asymmetric },
    .{ "msubcircuit", .msubcircuit },
    .{ "subcircuit", .subcircuit },
    .{ "rsubcircuit", .rsubcircuit },
    .{ "csubcircuit", .csubcircuit },
    .{ "resistor", .resistor },
    .{ "capacitor", .capacitor },
    .{ "diode", .diode },
    .{ "pdiode", .pdiode },
    .{ "ndiode", .ndiode },
    .{ "bjt", .bjt },
});

/// A terminal's source: the seed, or a terminal type list by its place after the seed.
const seed_slot: u8 = 255;

/// A device line's class and, per terminal of the class (`schema.deviceTerminals` order),
/// where its layer comes from. `note`: an info row's reason when the class is a reading.
const Shape = struct { class: schema.DeviceClass, slots: [4]u8, note: []const u8 = "" };

/// The class of a `form` line with `lists` terminal type lists after the seed. Terminals
/// are named by the place Magic's netlist line gives them: `mosfet` writes D G S B (the
/// one S/D list for both), the `*subcircuit` forms their first list, the identifier (for
/// `msubcircuit`, second), then the rest, the substrate list last; `mos` tells an
/// `msubcircuit` MOS (it has `l`/`w`) from a bipolar.
fn deviceShape(form: DeviceForm, lists: usize, mos: bool) ?Shape {
    const s = seed_slot;
    const sub_note = "a subcircuit device names no class: taken as a capacitor " ++
        "(identifier, terminal, substrate: sky130's varactors)";
    const bjt_note = "a bipolar msubcircuit: terminals named by their place on the " ++
        "netlist line (first list, identifier, second list, substrate), not by their layers";
    const shape: ?Shape = switch (form) {
        .mosfet => switch (lists) {
            1 => .{ .class = .mos3, .slots = .{ 0, s, 0, 0 } },
            2 => .{ .class = .mos4, .slots = .{ 0, s, 0, 1 } },
            3 => .{ .class = .mos4, .slots = .{ 0, s, 1, 2 } },
            else => null,
        },
        .asymmetric => switch (lists) {
            2 => .{ .class = .mos3, .slots = .{ 0, s, 1, 0 } },
            3 => .{ .class = .mos4, .slots = .{ 0, s, 1, 2 } },
            else => null,
        },
        .msubcircuit => switch (lists) {
            2 => if (mos)
                .{ .class = .mos3, .slots = .{ 0, s, 1, 0 } }
            else
                .{ .class = .bjt3, .slots = .{ 0, s, 1, 0 }, .note = bjt_note },
            3 => if (mos)
                .{ .class = .mos4, .slots = .{ 0, s, 1, 2 } }
            else
                .{ .class = .bjt4, .slots = .{ 0, s, 1, 2 }, .note = bjt_note },
            else => null,
        },
        .subcircuit => switch (lists) {
            1 => .{ .class = .cap, .slots = .{ s, 0, 0, 0 }, .note = sub_note },
            2 => .{ .class = .cap3, .slots = .{ s, 0, 1, 0 }, .note = sub_note },
            else => null,
        },
        .rsubcircuit => switch (lists) {
            1 => .{ .class = .res, .slots = .{ 0, 0, 0, 0 } },
            2 => .{ .class = .res3, .slots = .{ 0, 0, 1, 0 } },
            else => null,
        },
        .csubcircuit => switch (lists) {
            1 => .{ .class = .cap, .slots = .{ s, 0, 0, 0 } },
            2 => .{ .class = .cap3, .slots = .{ s, 0, 1, 0 } },
            else => null,
        },
        .resistor => if (lists == 1) .{ .class = .res, .slots = .{ 0, 0, 0, 0 } } else null,
        .capacitor => if (lists == 1) .{ .class = .cap, .slots = .{ s, 0, 0, 0 } } else null,
        .diode, .pdiode => if (lists == 1) .{ .class = .diode, .slots = .{ s, 0, 0, 0 } } else null,
        .ndiode => if (lists == 1) .{ .class = .diode, .slots = .{ 0, s, 0, 0 } } else null,
        // `bjt base emitter collector`, written C B E.
        .bjt => if (lists == 2) .{ .class = .bjt3, .slots = .{ 1, s, 0, 0 } } else null,
    };
    if (shape) |sh| assert(schema.deviceTerminals(sh.class).len <= sh.slots.len);
    return shape;
}

const Canon = struct { name: []const u8, measure: schema.Measure };

/// The canonical parameter of Magic's parameter key `key` on a device of `class`: `l`,
/// `w`; `a`, `p` of the device; `a1`, `p1`, `a2`, `p2` of its first and second terminal.
fn paramOf(class: schema.DeviceClass, key: []const u8) ?Canon {
    assert(key.len > 0);
    const eq = std.mem.eql;
    switch (class) {
        .mos3, .mos4 => {
            if (eq(u8, key, "l")) return .{ .name = "L", .measure = .gate_length };
            if (eq(u8, key, "w")) return .{ .name = "W", .measure = .gate_width };
            if (eq(u8, key, "a1")) return .{ .name = "AS", .measure = .source_area };
            if (eq(u8, key, "p1")) return .{ .name = "PS", .measure = .source_perimeter };
            if (eq(u8, key, "a2")) return .{ .name = "AD", .measure = .drain_area };
            if (eq(u8, key, "p2")) return .{ .name = "PD", .measure = .drain_perimeter };
        },
        .bjt3, .bjt4 => {
            if (eq(u8, key, "a1")) return .{ .name = "AC", .measure = .collector_area };
            if (eq(u8, key, "p1")) return .{ .name = "PC", .measure = .collector_perimeter };
            if (eq(u8, key, "a2")) return .{ .name = "AE", .measure = .emitter_area };
            if (eq(u8, key, "p2")) return .{ .name = "PE", .measure = .emitter_perimeter };
        },
        .res, .res3, .cap, .cap3, .diode => {},
    }
    if (eq(u8, key, "l")) return .{ .name = "L", .measure = .length };
    if (eq(u8, key, "w")) return .{ .name = "W", .measure = .width };
    if (eq(u8, key, "a")) return .{ .name = "A", .measure = .area };
    if (eq(u8, key, "p")) return .{ .name = "P", .measure = .perimeter };
    return null;
}

const OpKind = enum {
    @"and",
    and_not,
    @"or",
    grow,
    shrink,
    close,
    squares,
    squares_grid,
    copyup,
    labels,
    output_data,
    unsupported,
    bloat_all,
    grow_min,
    bridge,
    mask_hints,
    boundary,
};

/// What each CIF op keyword becomes. `unsupported`: no canonical operation.
const cif_ops = std.StaticStringMap(OpKind).initComptime(.{
    .{ "and", .@"and" },            .{ "and-not", .and_not },           .{ "or", .@"or" },
    .{ "grow", .grow },             .{ "shrink", .shrink },             .{ "close", .close },
    .{ "squares", .squares },       .{ "squares-grid", .squares_grid }, .{ "copyup", .copyup },
    .{ "labels", .labels },         .{ "calma", .output_data },         .{ "render", .output_data },
    .{ "bloat-or", .unsupported },
    .{
        "bloat-all",
        .bloat_all,
    },
    .{ "bloat-min", .unsupported },
    .{
        "bloat-max",
        .unsupported,
    },
    .{ "grow-min", .grow_min },     .{ "grow-grid", .unsupported },     .{ "bridge", .bridge },
    .{ "slots", .unsupported },     .{ "boundary", .boundary },
    .{
        "mask-hints",
        .mask_hints,
    },
    .{ "bbox", .unsupported },      .{ "net", .unsupported },
    .{
        "maxrect",
        .unsupported,
    },
    .{
        "min-area",
        .unsupported,
    },
});

const unsupported_why = std.StaticStringMap([]const u8).initComptime(.{
    .{ "bloat-or", "grows by distances that depend on the types next to each edge" },
    .{ "bloat-all", "grows into the whole connected area of other types (a flood fill)" },
    .{ "bloat-min", "grows to a minimum per neighbouring type" },
    .{ "bloat-max", "grows to a maximum per neighbouring type" },
    .{ "grow-grid", "grows to a grid" },
    .{ "slots", "cuts slots by Magic's own placement rule" },
    .{ "bbox", "a cell's bounding box, which depends on the hierarchy" },
    .{ "net", "selects by net name" },
    .{ "maxrect", "the largest rectangle inside each shape" },
});

/// What a drc rule keyword becomes. Slots read the arguments in order;
/// `key == null`: an input of the check.
const drc_rules = std.StaticStringMap(Ctx.RuleSpec).initComptime(.{
    .{
        "width",
        Ctx.RuleSpec{ .op = .width, .slots = &.{
            .{ .arg = .set },
            .{ .arg = .len, .key = .value },
        } },
    },
    .{
        "spacing",
        Ctx.RuleSpec{ .op = .space, .slots = &.{
            .{ .arg = .set },
            .{ .arg = .set },
            .{ .arg = .len, .key = .value },
            .{ .arg = .flags },
        } },
    },
    .{
        "widespacing",
        Ctx.RuleSpec{ .op = .space, .slots = &.{
            .{ .arg = .set },
            .{ .arg = .len, .key = .wide_width },
            .{ .arg = .set },
            .{ .arg = .len, .key = .value },
            .{ .arg = .flags },
        } },
    },
    .{
        "surround",
        Ctx.RuleSpec{ .op = .enclose, .slots = &.{
            .{ .arg = .set },
            .{ .arg = .set },
            .{ .arg = .len, .key = .value },
            .{ .arg = .flags },
        } },
    },
    .{
        "overhang",
        Ctx.RuleSpec{ .op = .extend, .fixed = .overhang, .slots = &.{
            .{ .arg = .set },
            .{ .arg = .set },
            .{ .arg = .len, .key = .value },
        } },
    },
    .{
        "extend",
        Ctx.RuleSpec{ .op = .extend, .slots = &.{
            .{ .arg = .set },
            .{ .arg = .set },
            .{ .arg = .len, .key = .value },
            .{ .arg = .flags },
        } },
    },
    .{
        "exact_overlap",
        Ctx.RuleSpec{
            .op = .overlap,
            .fixed = .exact,
            .dimensional = false,
            .minimum = false,
            .slots = &.{.{ .arg = .set }},
        },
    },
    .{
        "rect_only",
        Ctx.RuleSpec{ .op = .rect_only, .dimensional = false, .minimum = false, .slots = &.{
            .{ .arg = .set },
        } },
    },
    .{
        "area",
        Ctx.RuleSpec{ .op = .area, .dimensional = false, .slots = &.{
            .{ .arg = .set },
            .{ .arg = .area, .key = .value },
            .{ .arg = .len, .key = .horizon },
        } },
    },
    .{
        "angles",
        Ctx.RuleSpec{ .op = .angle, .dimensional = false, .minimum = false, .slots = &.{
            .{ .arg = .set },
            .{ .arg = .int, .key = .value },
        } },
    },
    .{ "edge4way", Ctx.RuleSpec{ .op = .edge_rule, .fixed = .four_way, .slots = &edge_slots } },
    .{ "edge", Ctx.RuleSpec{ .op = .edge_rule, .slots = &edge_slots } },
    .{
        "maxwidth",
        Ctx.RuleSpec{ .op = .max_width, .minimum = false, .slots = &.{
            .{ .arg = .set },
            .{ .arg = .len, .key = .value },
            .{ .arg = .flags },
        } },
    },
    .{
        "cifwidth",
        Ctx.RuleSpec{ .op = .width, .slots = &.{
            .{ .arg = .cif },
            .{ .arg = .len, .key = .value },
        } },
    },
    .{
        "cifspacing",
        Ctx.RuleSpec{ .op = .space, .slots = &.{
            .{ .arg = .cif },
            .{ .arg = .cif },
            .{ .arg = .len, .key = .value },
            .{ .arg = .flags },
        } },
    },
    .{
        "cifmaxwidth",
        Ctx.RuleSpec{ .op = .max_width, .minimum = false, .slots = &.{
            .{ .arg = .cif },
            .{ .arg = .len, .key = .value },
            .{ .arg = .flags },
        } },
    },
    .{
        "off_grid",
        Ctx.RuleSpec{ .op = .off_grid, .dimensional = false, .minimum = false, .slots = &.{
            .{ .arg = .set },
            .{ .arg = .len, .key = .value },
        } },
    },
});

const edge_slots = [_]Ctx.Slot{
    .{ .arg = .set },                       .{ .arg = .set },
    .{ .arg = .len, .key = .value },        .{ .arg = .set, .key = .ok_types },
    .{ .arg = .set, .key = .corner_types }, .{ .arg = .len, .key = .corner_distance },
    .{ .arg = .plane, .key = .plane },
};

const rule_flags = std.StaticStringMap(Key).initComptime(.{
    .{ "touching_ok", .touching_ok },   .{ "touching_illegal", .touching_illegal },
    .{ "surround_ok", .surround_ok },   .{ "corner_ok", .corner_ok },
    .{ "absence_ok", .absence_ok },     .{ "absence_illegal", .absence_illegal },
    .{ "directional", .directional },   .{ "bend_ok", .bend_ok },
    .{ "bend_illegal", .bend_illegal }, .{ "exact_width", .exact_width },
});

const pex = "parasitic extraction data, read in phase 9 (PEX)";

/// Extract keywords other than `device`, and the phase that reads each.
const extract_deferred = std.StaticStringMap([]const u8).initComptime(.{
    .{
        "cscale",
        pex,
    },
    .{ "lambda", pex },
    .{ "units", pex },
    .{ "step", pex },
    .{ "sidehalo", pex },
    .{
        "fringeshieldhalo",
        pex,
    },
    .{ "planeorder", pex },
    .{
        "noplaneordering",
        pex,
    },
    .{ "height", pex },
    .{ "model", pex },
    .{ "resist", pex },
    .{
        "contact",
        pex,
    },
    .{ "areacap", pex },
    .{ "perimc", pex },
    .{
        "sidewall",
        pex,
    },
    .{ "sideoverlap", pex },
    .{ "overlap", pex },
    .{
        "defaultareacap",
        pex,
    },
    .{ "defaultoverlap", pex },
    .{
        "defaultperimeter",
        pex,
    },
    .{ "defaultsidewall", pex },
    .{ "defaultsideoverlap", pex },
    .{ "fetresist", pex },
    .{
        "antenna",
        "per-net antenna ratios by sidewall or surface area (`model partial`): not measured " ++
            "against Magic's antennacheck, so not read; docs/verification.md 19",
    },
    .{ "tiedown", "antenna tie-down types, read with ERC (phase 7)" },
    .{ "fet", "an old-style device line, read with devices (phase 6)" },
});

/// `(a),(b)` or `(a), (b)` → a, b; `*` → null (every variant).
fn variantList(arena: Allocator, tokens: []const Token) Allocator.Error!?[]const []const u8 {
    var joined: std.ArrayList(u8) = .empty;
    for (tokens) |t| try joined.appendSlice(arena, t.text);
    if (std.mem.eql(u8, joined.items, "*")) return null;
    var out: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, joined.items, ',');
    while (it.next()) |v| try out.append(arena, std.mem.trim(u8, v, "() \t"));
    return out.items;
}

/// Does a `variants` line include `default`?
fn variantActive(
    arena: Allocator,
    tokens: []const Token,
    default: ?[]const u8,
) Allocator.Error!bool {
    const list = try variantList(arena, tokens) orelse return true;
    const d = default orelse return true;
    for (list) |v| if (std.mem.eql(u8, v, d)) return true;
    return false;
}

/// Splits at commas outside parentheses.
fn splitTop(arena: Allocator, text: []const u8) Allocator.Error![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var depth: u32 = 0;
    var start: usize = 0;
    for (text, 0..) |ch, i| switch (ch) {
        '(' => depth += 1,
        ')' => depth -|= 1,
        ',' => if (depth == 0) {
            try out.append(arena, text[start..i]);
            start = i + 1;
        },
        else => {},
    };
    try out.append(arena, text[start..]);
    assert(out.items.len >= 1);
    return out.items;
}

fn lastTopSlash(text: []const u8) ?usize {
    var depth: u32 = 0;
    var at: ?usize = null;
    for (text, 0..) |ch, i| switch (ch) {
        '(' => depth += 1,
        ')' => depth -|= 1,
        '/' => if (depth == 0) {
            at = i;
        },
        else => {},
    };
    return at;
}

/// Rule ids from a message: the text inside its last `( ... )`. A comma
/// list takes the family of the first: `(nwell.5a, 7)` → nwell.5a, nwell.7.
pub fn ruleIds(arena: Allocator, message: []const u8) Allocator.Error![]const []const u8 {
    const close = std.mem.lastIndexOfScalar(u8, message, ')') orelse return &.{};
    const open = std.mem.lastIndexOfScalar(u8, message[0..close], '(') orelse return &.{};
    var out: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, message[open + 1 .. close], ',');
    var family: []const u8 = "";
    while (it.next()) |raw| {
        const id = std.mem.trim(u8, raw, " \t");
        if (id.len == 0) continue;
        if (out.items.len == 0) {
            const tail = id[if (std.mem.lastIndexOfScalar(u8, id, ' ')) |s| s + 1 else 0..];
            family = tail[0..if (std.mem.lastIndexOfScalar(u8, tail, '.')) |d| d + 1 else 0];
            try out.append(arena, id);
        } else if (std.mem.indexOfScalar(u8, id, '.') == null) {
            try out.append(arena, try arena.print("{s}{s}", .{ family, id }));
        } else try out.append(arena, id);
    }
    assert(out.items.len <= std.mem.count(u8, message[open + 1 .. close], ",") + 1);
    return out.items;
}

/// `drc euclidean on|off`, `drc style NAME`, `cif istyle NAME`, wherever
/// they appear in the rc text.
fn scanRc(text: ?[]const u8) Rc {
    const t = text orelse return .{};
    var rc: Rc = .{ .given = true };
    var lines = std.mem.splitScalar(u8, t, '\n');
    while (lines.next()) |line| {
        var words: [3][]const u8 = undefined;
        var n: usize = 0;
        var it = std.mem.tokenizeAny(u8, line, " \t\r");
        while (it.next()) |w| : (n += 1) {
            if (n == words.len) break;
            words[n] = w;
        }
        if (n == 3 and std.mem.eql(u8, words[0], "scalegrid")) {
            const a = std.fmt.parseInt(i64, words[1], 10) catch continue;
            const b = std.fmt.parseInt(i64, words[2], 10) catch continue;
            if (a > 0 and b > 0) {
                rc.scalegrid = .{ a, b };
                rc.scalegrid_line = std.mem.trim(u8, line, " \t\r");
            }
            continue;
        }
        if (n != 3) continue;
        if (std.mem.eql(u8, words[0], "drc") and std.mem.eql(u8, words[1], "euclidean")) {
            if (std.mem.eql(u8, words[2], "on")) rc.euclidean = true;
            if (std.mem.eql(u8, words[2], "off")) rc.euclidean = false;
        } else if (std.mem.eql(u8, words[0], "drc") and std.mem.eql(u8, words[1], "style")) {
            rc.drc_style = words[2];
        } else if (std.mem.eql(u8, words[0], "cif") and std.mem.eql(u8, words[1], "istyle")) {
            rc.cif_istyle = words[2];
        }
    }
    assert(rc.given);
    return rc;
}

const test_tech =
    \\tech
    \\ format 35
    \\ tiny
    \\end
    \\planes
    \\ metal1,m1
    \\ metal2,m2
    \\end
    \\types
    \\ metal1 metal1,m1,met1
    \\ metal2 metal2,m2
    \\ metal1 via1,v1,via
    \\end
    \\contact
    \\ via1 metal1 metal2
    \\end
    \\aliases
    \\ allm1 *m1
    \\end
    \\cifoutput
    \\style gdsii
    \\ scalefactor 10 nanometers
    \\end
    \\cifinput
    \\style s
    \\ scalefactor 10 nanometers
    \\ layer m1 MET1
    \\ grow 5
    \\ layer m2 MET2
    \\ templayer a b
    \\ templayer b a
    \\ layer v1 VIA1
    \\ and a
    \\ calma MET1 68 20
    \\ calma MET2 69 20
    \\ calma VIA1 68 44
    \\end
    \\drc
    \\ style drc variants (fast),(full)
    \\ scalefactor 10
    \\ width *m1 140 "Metal1 width < %d (met1.1)"
    \\ variants (full)
    \\ spacing allm1 allm1 140 touching_ok "Metal1 spacing < %d (met1.2, 3)"
    \\ bogus x y
    \\end
    \\
;

fn lineOf(src: []const u8, needle: []const u8) u32 {
    const at = std.mem.indexOf(u8, src, needle).?;
    return @intCast(std.mem.count(u8, src[0..at], "\n") + 1);
}

fn layerNamed(rules: *const ir.Rules, name: []const u8) ?ir.Layer {
    for (rules.layers.items) |l| if (std.mem.eql(u8, rules.graph.str(l.name), name)) return l;
    return null;
}

/// What a reference to a named layer stands for.
fn layerOf(rules: *const ir.Rules, node: NodeId) NodeId {
    const g = &rules.graph;
    if (g.opOf(node) != .ref) return node;
    return layerNamed(rules, g.str(g.opt(node, .what).?.name)).?.expr;
}

fn checkNamed(rules: *const ir.Rules, id: []const u8) ?ir.Check {
    for (rules.checks.items) |c| if (std.mem.eql(u8, c.id, id)) return c;
    return null;
}

fn hasRow(report: *const ir.Report, code: schema.Code, line: u32) bool {
    for (report.entries.items) |e| if (e.code == code and e.line == line) return true;
    return false;
}

test "a small tech file: names, type lists, ids, variants, units" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var report: ir.Report = .init(arena);
    const names = [_]GdsName{
        .{ .name = "met1", .layer = 68, .datatype = 20 },
        .{ .name = "via", .layer = 68, .datatype = 44 },
    };
    const rules = try read(arena, test_tech, .{ .layer_names = &names }, &report);
    const g = &rules.graph;
    const met1 = layerNamed(&rules, "met1").?;
    try std.testing.expectEqual(schema.Op.size, g.opOf(met1.expr));
    try std.testing.expectEqualStrings("metal1", g.str(met1.aliases[0]));
    try std.testing.expect(layerNamed(&rules, "via") != null);
    // `*m1`: metal1 and the contact that holds it.
    const star = layerNamed(&rules, "*m1").?;
    try std.testing.expectEqual(schema.Op.@"or", g.opOf(star.expr));
    try std.testing.expectEqual(@as(usize, 2), g.inputsOf(star.expr).len);
    const w = checkNamed(&rules, "met1.1").?;
    try std.testing.expectEqual(schema.Op.width, g.opOf(w.expr));
    const v = g.opt(w.expr, .value).?.len;
    try std.testing.expect(v.um.eql(Decimal.parse("0.14").?));
    try std.testing.expectEqual(@as(usize, 0), w.condition.len);
    try std.testing.expectEqualStrings("square", g.str(g.opt(w.expr, .metric).?.name));
    try std.testing.expectEqualStrings("axis", g.str(g.opt(w.expr, .angled).?.name));
    // `spacing allm1 allm1 ... touching_ok`: one layer, a flag, a condition.
    const s = checkNamed(&rules, "met1.2").?;
    try std.testing.expectEqual(@as(usize, 1), g.inputsOf(s.expr).len);
    try std.testing.expect(g.opt(s.expr, .touching_ok).?.flag);
    try std.testing.expectEqualStrings("full", g.str(s.condition[0].values[0]));
    // `(met1.2, 3)`: a second check with the first one's family.
    try std.testing.expectEqual(s.expr, checkNamed(&rules, "met1.3").?.expr);
    try std.testing.expectEqualStrings("fast", g.str(rules.switches.items[0].default));
    try std.testing.expect(hasRow(&report, .unknown_construct, lineOf(test_tech, "bogus")));
    // The cifinput cycle a -> b -> a is an error, not a hang.
    const cyc = lineOf(test_tech, "templayer a b");
    try std.testing.expect(hasRow(&report, .unknown_construct, cyc) or
        hasRow(&report, .unknown_construct, cyc + 1));
    // No rc: the metric is assumed, at the drc section's line.
    try std.testing.expect(hasRow(&report, .assumed, lineOf(test_tech, "drc\n")));
    try std.testing.expectEqual(@as(usize, 1), rules.connects.items.len);
}

test "grow-min, bridge, boundary and mask-hints read as canonical operations" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var report: ir.Report = .init(arena);
    const tech =
        \\tech
        \\ format 35
        \\ tiny
        \\end
        \\planes
        \\ metal1,m1
        \\end
        \\types
        \\ metal1 metal1,m1,met1
        \\ metal1 bound,bd
        \\end
        \\cifoutput
        \\style drc
        \\ scalefactor 10 nanometers
        \\ gridlimit 5
        \\ templayer wide met1
        \\ grow-min 840
        \\ bridge 700 600
        \\ templayer box
        \\ boundary
        \\ templayer hints
        \\ mask-hints HVI
        \\end
        \\cifinput
        \\style in
        \\ scalefactor 10 nanometers
        \\ layer bound BOUND
        \\ boundary
        \\ layer m1 M1
        \\end
        \\drc
        \\ style drc
        \\ cifstyle drc
        \\ cifmaxwidth wide 0 bend_illegal "wide (wide)"
        \\ cifmaxwidth box 0 bend_illegal "box (box)"
        \\ cifmaxwidth hints 0 bend_illegal "hints (hints)"
        \\end
        \\
    ;
    const names = [_]GdsName{.{ .name = "met1", .layer = 68, .datatype = 20 }};
    const rules = try read(arena, tech, .{ .layer_names = &names }, &report);
    const g = &rules.graph;
    const wide = checkNamed(&rules, "wide").?;
    const bridge = layerOf(&rules, g.inputsOf(wide.expr)[0]);
    try std.testing.expectEqual(schema.Op.bridge, g.opOf(bridge));
    try std.testing.expect(g.opt(bridge, .spacing).?.len.um.eql(Decimal.parse("0.7").?));
    try std.testing.expect(g.opt(bridge, .value).?.len.um.eql(Decimal.parse("0.6").?));
    // No rc: lambda is 10 nm and the unit is half of it; gridlimit 5 of those is the grid.
    try std.testing.expect(g.opt(bridge, .unit).?.len.um.eql(Decimal.parse("0.005").?));
    try std.testing.expect(g.opt(bridge, .grid).?.len.um.eql(Decimal.parse("0.025").?));
    const grow = g.inputsOf(bridge)[0];
    try std.testing.expectEqual(schema.Op.grow_min, g.opOf(grow));
    try std.testing.expect(g.opt(grow, .value).?.len.um.eql(Decimal.parse("0.84").?));
    // `boundary` is the abutment box the cifinput `boundary` layer sets; hints are empty.
    const box = checkNamed(&rules, "box").?;
    const abutment = layerOf(&rules, g.inputsOf(box.expr)[0]);
    try std.testing.expectEqual(schema.Op.boundary, g.opOf(abutment));
    const hints = checkNamed(&rules, "hints").?;
    const none = layerOf(&rules, g.inputsOf(hints.expr)[0]);
    try std.testing.expectEqual(schema.Op.empty, g.opOf(none));
    for (report.entries.items) |e| try std.testing.expect(e.code != .unsupported);
}

test "extract substrate connects its type set to the named global net" {
    const src =
        \\planes
        \\ well,w
        \\end
        \\types
        \\ well pwell,pw
        \\end
        \\extract
        \\ substrate pw,space/w well
        \\ substrate pw other -deep
        \\end
    ;
    var state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer state.deinit();
    var report: ir.Report = .init(state.allocator());
    const rules = try read(state.allocator(), src, .{}, &report);
    try std.testing.expectEqual(2, rules.connects.items.len);
    const layer = layerNamed(&rules, "pw,space/w").?;
    try std.testing.expectEqual(schema.Op.@"or", rules.graph.opOf(layer.expr));
    try std.testing.expectEqual(layer.name, rules.connects.items[0].a);
    for (rules.connects.items, [_][]const u8{ "well", "other" }) |conn, net| {
        try std.testing.expectEqual(schema.ConnectKind.global, conn.kind);
        try std.testing.expectEqualStrings(net, rules.graph.str(conn.b));
        try std.testing.expect(conn.via == null);
    }
    const line = lineOf(src, "substrate pw,space");
    try std.testing.expectEqual(line, rules.connects.items[0].line);
    try std.testing.expectEqual(lineOf(src, "substrate pw other"), rules.connects.items[1].line);
    try std.testing.expect(!hasRow(&report, .deferred, line));
}

test "sky130A.tech has one global substrate connection to well" {
    const home = std.testing.environ.getPosix("HOME") orelse return error.SkipZigTest;
    var state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    const deck = ".volare/sky130A/libs.tech/magic/sky130A.tech";
    const path = try std.fs.path.join(arena, &.{ home, deck });
    const src = std.Io.Dir.cwd().readFileAlloc(std.testing.io, path, arena, .unlimited) catch |e|
        switch (e) {
            error.FileNotFound => return error.SkipZigTest,
            else => return e,
        };
    var report: ir.Report = .init(arena);
    const rules = try read(arena, src, .{}, &report);
    var count: usize = 0;
    for (rules.connects.items) |conn| {
        if (conn.kind != .global) continue;
        try std.testing.expectEqualStrings("well", rules.graph.str(conn.b));
        try std.testing.expect(conn.line > 0);
        count += 1;
    }
    try std.testing.expectEqual(1, count);
}

test "the rc decides the metric" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var report: ir.Report = .init(arena);
    const rules = try read(arena, test_tech, .{ .rc = "# x\ndrc euclidean on\n" }, &report);
    const w = checkNamed(&rules, "met1.1").?;
    try std.testing.expectEqualStrings(
        "euclidean",
        rules.graph.str(rules.graph.opt(w.expr, .metric).?.name),
    );
    try std.testing.expect(!hasRow(&report, .assumed, lineOf(test_tech, "drc\n")));
    try std.testing.expect(layerNamed(&rules, "metal1") != null);
}

test "rule ids from messages" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const a = try ruleIds(arena, "N-well overlap < 0.4um (nwell.5a, 7)");
    try std.testing.expectEqual(@as(usize, 2), a.len);
    try std.testing.expectEqualStrings("nwell.7", a[1]);
    const b = try ruleIds(arena, "x (diff/tap.20 + diff/tap.17,19)");
    try std.testing.expectEqualStrings("diff/tap.19", b[1]);
    try std.testing.expectEqual(@as(usize, 0), (try ruleIds(arena, "no id")).len);
}

test "implied cut checks come from the export style" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var report: ir.Report = .init(arena);
    const tech =
        \\tech
        \\ format 35
        \\ tiny
        \\end
        \\planes
        \\ metal1,m1
        \\ metal2,m2
        \\end
        \\types
        \\ metal1 metal1,m1,met1
        \\ metal2 metal2,m2
        \\ metal1 via1,v1,via
        \\end
        \\contact
        \\ via1 metal1 metal2
        \\end
        \\cifoutput
        \\style gdsii
        \\ scalefactor 10 nanometers
        \\ layer VIA1 via1
        \\ squares-grid 55 150 170
        \\ calma 68 44
        \\style drc
        \\ scalefactor 10 nanometers
        \\ layer VIA1 via1
        \\end
        \\drc
        \\ style drc
        \\ cifstyle drc
        \\end
        \\
    ;
    const names = [_]GdsName{.{ .name = "via", .layer = 68, .datatype = 44 }};
    const rules = try read(arena, tech, .{ .layer_names = &names }, &report);
    const want = lineOf(tech, "squares-grid");
    const expect = [_]struct { id: []const u8, um: []const u8 }{
        .{ .id = "VIA1.implied.size", .um = "0.15" },
        .{ .id = "VIA1.implied.space", .um = "0.17" },
        .{ .id = "VIA1.implied.border", .um = "0.055" },
    };
    for (expect) |e| {
        const k = checkNamed(&rules, e.id).?;
        try std.testing.expectEqual(want, k.line);
        try std.testing.expectEqual(schema.Stage.drc, k.stage);
        const v = rules.graph.opt(k.expr, .value).?.len;
        try std.testing.expect(v.um.eql(Decimal.parse(e.um).?));
        const operand = rules.graph.inputsOf(k.expr)[0];
        const ref = rules.graph.opt(operand, .what).?.name;
        try std.testing.expectEqualStrings("via", rules.graph.str(ref));
    }
    try std.testing.expect(hasRow(&report, .implied, want));
}
