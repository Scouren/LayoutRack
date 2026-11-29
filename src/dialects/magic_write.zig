//! Canonical rules → a Magic tech file: the base tech file with its `drc`
//! section replaced by one written from the rules, and, when a rule needs a
//! layer no set of Magic types names, one cifoutput style `lrdrc` appended
//! to its `cifoutput` section. Every other byte of the base is copied.
//!
//! A rule's operand becomes a Magic type list three ways, tried in order:
//! its own name, when the base's read has a layer of that name and the same
//! GDS derivation (a Magic source written back); the set of the base's
//! types whose `cifinput` derivations make exactly that region (`typeSet`,
//! the inverse of cifinput, proved by truth table over the GDS inputs); or,
//! for width, spacing, area and maxwidth only, a `lrdrc` CIF layer built
//! from such sets with `and`, `and-not`, `or`, `grow` and `shrink`. Every
//! value is exact in the base's drc units or the rule is not written. What
//! Magic cannot say is an `unsupported` row; every approximation says which
//! way it errs.
//!
//! Cites: docs/dev/PLAN.md 6 "Magic tech" (the writer; the rc's
//! `drc euclidean`; 45° edges; grid; drc style), 4.2 (check options and
//! Magic's values); docs/dev/klayout-recipes.md (what each Magic rule
//! measures, read in reverse: one-layer space is `touching_ok`; surround
//! flags a flush edge; area does not join shapes touching at a point);
//! Magic maintainer's guide "The Technology File" (drc rule syntax; the
//! cifoutput operators and operands).
//!
//! Contents:
//! - `pub const caps: caps_mod.Caps`
//! - `pub fn write(arena: Allocator, rules: *const ir.Rules, opts: write_mod.Options,
//!   w: *std.Io.Writer, report: *ir.Report) write_mod.Error!void`

const std = @import("std");
const ir = @import("../core/ir.zig");
const schema = @import("../core/schema.zig");
const decimal = @import("../core/decimal.zig");
const records = @import("../syntax/records.zig");
const magic = @import("magic.zig");
const caps_mod = @import("../caps.zig");
const write_mod = @import("../write.zig");
const Allocator = std.mem.Allocator;
const assert = std.debug.assert;
const Decimal = decimal.Decimal;
const NodeId = ir.NodeId;
const Op = schema.Op;
const Key = schema.Key;

/// What this writer writes, and why it leaves out the rest. A layer op is
/// written only inside a `lrdrc` CIF layer, for width, spacing, area and
/// maxwidth (the CIF-level rules Magic has).
pub const caps: caps_mod.Caps = .{
    .write = .{
        .checks = &checks,
        .ops = &.{ .ref, .gds, .empty, .@"and", .@"or", .not, .size, .open, .close },
        .options = &.{
            .value,          .metric,          .angled,     .cmp,             .shielded,
            .corner_touch,   .acute,           .scope,      .touching_ok,     .touching_illegal,
            .surround_ok,    .corner_ok,       .absence_ok, .absence_illegal, .directional,
            .zero_enclosure, .outside,         .bend_ok,    .bend_illegal,    .exact_width,
            .overhang,       .exact,           .horizon,    .wide_width,      .ok_types,
            .corner_types,   .corner_distance, .four_way,   .plane,           .dx,
            .dy,             .corner,
        },
        .stages = &.{.drc},
    },
    .reasons = &.{
        .{ .construct = "squares_grid", .why = "Magic cuts contacts itself (cifoutput " ++
            "`squares`); no Magic rule reads drawn cuts" },
        .{ .construct = "unsupported", .why = "the source step has no canonical form" },
        .{ .construct = "xor", .why = "cifoutput has no exclusive or" },
        .{ .construct = "holes", .why = "cifoutput has no hole operator" },
        .{ .construct = "with_area", .why = "cifoutput selects no shapes by area" },
        .{ .construct = "gds_any", .why = "Magic types are read from GDS layer and " ++
            "datatype pairs" },
        .{ .construct = "extent", .why = "a Magic type list names material, not the whole layout" },
    },
};

/// The tech file for `rules` on `opts.base` to `w`, and the rc lines it
/// needs (`drc euclidean on|off`) to `opts.rc`. A rule Magic cannot express
/// is left out with an `unsupported` row; the rest is still written. With
/// no `opts.base` nothing is written but that row. Deterministic: the same
/// rules and base give the same bytes.
pub fn write(
    arena: Allocator,
    rules: *const ir.Rules,
    opts: write_mod.Options,
    w: *std.Io.Writer,
    report: *ir.Report,
) write_mod.Error!void {
    const why_base = "a Magic tech file is written on a base tech file (--base, Python " ++
        "base=), whose types and cifinput the rules are written in";
    const text = opts.base orelse
        return write_mod.unsupported(report, "*", "drc", "magic", why_base);
    const base = try Base.init(arena, text) orelse
        return write_mod.unsupported(report, "*", "drc", "magic", "the base has no drc section");
    var c: W = .{ .arena = arena, .rules = rules, .base = &base, .report = report, .opts = opts };
    try c.index();
    try c.pickSwitch();
    majorityEuclidean(&c);
    var i: usize = 0;
    const all = rules.checks.items;
    while (i < all.len) {
        var n: usize = 1;
        while (i + n < all.len and sameLine(all[i], all[i + n])) n += 1;
        try c.rule(all[i..][0..n]);
        i += n;
    }
    assert(i == all.len);
    const rc = try c.metricRows();
    if (opts.rc) |r| try r.writeAll(rc);
    try w.writeAll(try c.assemble());
}

// ---- private ----

const Error = Allocator.Error || error{Cannot};

const checks = [_]Op{
    .width, .space,    .enclose,   .extend,    .overlap,   .area,
    .angle, .off_grid, .max_width, .rect_only, .edge_rule,
};
const cif_checks = [_]Op{ .width, .space, .area, .max_width };

/// The most GDS inputs a truth table is built over (2^16 rows).
const vars_max = 16;
const no_var: u8 = 0xff;

/// What the base tech file says that the writer needs.
const Base = struct {
    /// Physical lines; `lines[n - 1]` is line n.
    lines: []const []const u8,
    read: ir.Rules,
    /// The type layers: `read.layers[0..types.len]`, in `types` order.
    types: []const ir.Layer,
    /// Per type: some contact holds it (`*t` adds the contacts).
    held: []bool,
    /// Per type: it is a contact.
    contact: []bool,
    /// Every type name and alias name.
    names: std.StringHashMapUnmanaged(void) = .empty,
    drc_line: u32,
    drc_end: u32,
    /// 0 when there is no cifoutput section.
    cifout_end: u32 = 0,
    style: []const u8 = "default",
    scalefactor: ?[]const u8 = null,
    /// nm per drc unit.
    unit_nm: Decimal = Decimal.fromInt(1),
    /// nm per lambda: the first cifoutput style's scalefactor; null when it has none.
    lambda_nm: ?Decimal = null,
    cifstyle: ?[]const u8 = null,
    /// The drc cifstyle's body (first, last line), or the scalefactor line
    /// of the first cifoutput style when there is no drc cifstyle.
    cif_body: [2]u32 = .{ 0, 0 },
    cif_defs: std.StringHashMapUnmanaged(void) = .empty,
    /// nm per CIF unit of the style `lrdrc` copies.
    cif_unit_nm: Decimal = Decimal.fromInt(10),

    fn init(arena: Allocator, text: []const u8) Allocator.Error!?Base {
        var scratch: ir.Report = .init(arena);
        const doc = try records.parse(arena, text, &scratch);
        var lines: std.ArrayList([]const u8) = .empty;
        var it = std.mem.splitScalar(u8, text, '\n');
        while (it.next()) |l| try lines.append(arena, l);
        const drc = findSection(doc, "drc") orelse return null;
        const read = try magic.read(arena, text, .{}, &scratch);
        const types_sec = findSection(doc, "types");
        var n_types: usize = 0;
        if (types_sec) |s| for (s.records) |r| {
            n_types += @intFromBool(r.tokens.len == 2);
        };
        n_types = @min(n_types, read.layers.items.len);
        var b: Base = .{
            .lines = lines.items,
            .read = read,
            .types = read.layers.items[0..n_types],
            .held = try arena.alloc(bool, n_types),
            .contact = try arena.alloc(bool, n_types),
            .drc_line = drc.line,
            .drc_end = sectionEnd(lines.items, drc.line),
        };
        @memset(b.held, false);
        @memset(b.contact, false);
        try b.typeFacts(arena, doc);
        b.drcStyle(drc);
        if (findSection(doc, "cifoutput")) |s| try b.cifStyle(arena, s);
        assert(b.drc_end >= b.drc_line);
        return b;
    }

    fn typeIndex(b: *const Base, name: []const u8) ?usize {
        for (b.types, 0..) |t, i| {
            if (std.mem.eql(u8, b.read.graph.str(t.name), name)) return i;
            for (t.aliases) |a| if (std.mem.eql(u8, b.read.graph.str(a), name)) return i;
        }
        return null;
    }

    /// Names, contacts and the types contacts hold.
    fn typeFacts(b: *Base, arena: Allocator, doc: records.Doc) Allocator.Error!void {
        for (b.types) |t| {
            try b.names.put(arena, b.read.graph.str(t.name), {});
            for (t.aliases) |a| try b.names.put(arena, b.read.graph.str(a), {});
        }
        if (findSection(doc, "aliases")) |s| for (s.records) |r| {
            try b.names.put(arena, r.tokens[0].text, {});
        };
        const contacts = findSection(doc, "contact") orelse return;
        for (contacts.records) |r| {
            if (r.tokens.len < 3) continue;
            const k = b.typeIndex(r.tokens[0].text) orelse continue;
            b.contact[k] = true;
            for (r.tokens[1..]) |tok| if (b.typeIndex(tok.text)) |h| {
                b.held[h] = true;
            };
        }
        assert(b.names.count() >= b.types.len);
    }

    /// The first drc style: its name, `scalefactor` and `cifstyle`.
    fn drcStyle(b: *Base, drc: records.Section) void {
        var styles: u32 = 0;
        for (drc.records) |r| {
            const w = r.tokens[0].text;
            if (std.mem.eql(u8, w, "style")) {
                styles += 1;
                if (styles == 1 and r.tokens.len > 1) b.style = r.tokens[1].text;
            } else if (styles > 1) {
                break;
            } else if (std.mem.eql(u8, w, "scalefactor") and r.tokens.len == 2) {
                b.scalefactor = r.tokens[1].text;
            } else if (std.mem.eql(u8, w, "cifstyle") and r.tokens.len == 2) {
                b.cifstyle = r.tokens[1].text;
            }
        }
        assert(b.style.len > 0);
    }

    /// Lambda from the first cifoutput style, drc units from it, and the
    /// style `lrdrc` copies.
    fn cifStyle(b: *Base, arena: Allocator, s: records.Section) Allocator.Error!void {
        b.cifout_end = sectionEnd(b.lines, s.line);
        var starts: std.ArrayList(records.Record) = .empty;
        for (s.records) |r| if (std.mem.eql(u8, r.tokens[0].text, "style")) {
            try starts.append(arena, r);
        };
        const first = if (starts.items.len > 0) starts.items[0].line else s.line;
        var lambda: ?Decimal = null;
        for (s.records) |r| {
            if (r.line < first or !isWord(r, "scalefactor") or r.tokens.len < 2) continue;
            const n = Decimal.parse(r.tokens[1].text) orelse break;
            lambda = n.mul(cifUnit(r));
            b.cif_body = .{ r.line, r.line };
            b.cif_unit_nm = cifUnit(r);
            break;
        }
        b.lambda_nm = lambda;
        if (lambda) |l| {
            const n = std.fmt.parseInt(i64, b.scalefactor orelse "1", 10) catch 1;
            if (n > 0) b.unit_nm = l.divInt(n) orelse b.unit_nm;
        }
        const want = b.cifstyle orelse return;
        for (starts.items, 0..) |st, i| {
            if (st.tokens.len < 2 or !std.mem.eql(u8, st.tokens[1].text, want)) continue;
            const next = if (i + 1 < starts.items.len) starts.items[i + 1].line else b.cifout_end;
            const last = next - 1;
            b.cif_body = .{ st.line + 1, last };
            for (s.records) |r| {
                if (r.line <= st.line or r.line > last) continue;
                if (isWord(r, "scalefactor")) b.cif_unit_nm = cifUnit(r);
                const def = isWord(r, "layer") or isWord(r, "templayer");
                if (def and r.tokens.len > 1) try b.cif_defs.put(arena, r.tokens[1].text, {});
            }
        }
        assert(b.cif_body[1] >= b.cif_body[0]);
    }
};

/// A source of nodes for `flatten`: one rule set, its layers by name.
const Src = struct {
    rules: *const ir.Rules,
    layers: std.StringHashMapUnmanaged(NodeId) = .empty,
    memo: std.AutoHashMapUnmanaged(NodeId, NodeId) = .empty,

    fn init(arena: Allocator, rules: *const ir.Rules) Allocator.Error!Src {
        var s: Src = .{ .rules = rules };
        const g = &rules.graph;
        for (rules.layers.items) |l| {
            try s.layers.put(arena, g.str(l.name), l.expr);
            for (l.aliases) |a| try s.layers.put(arena, g.str(a), l.expr);
        }
        assert(s.layers.count() <= rules.layers.items.len + g.names.count());
        return s;
    }
};

/// A layer of the base's read: its GDS derivation, and its CIF layer name
/// when it is a layer of the drc cifstyle rather than a type list.
const BaseLayer = struct { flat: NodeId, cif: ?[]const u8 };

/// An operand as Magic can name it.
const Operand = union(enum) {
    /// A Magic type list.
    types: []const u8,
    /// A layer of the base's drc cifstyle.
    cif: []const u8,
    /// A region no type list names; its GDS derivation.
    derived: NodeId,
};

/// The value placeholder a written message carries; `no_message` for a
/// rule that takes none (`exact_overlap`).
const Placeholder = enum { none, length, area, no_message };

/// One written drc line: its `variants` list, its words, its message (none
/// for `exact_overlap`) and what follows the message.
const Line = struct {
    variants: []const u8,
    words: []const u8,
    trailer: []const u8,
    message: ?[]const u8 = null,
};

/// The writer's state for one `write`.
const W = struct {
    arena: Allocator,
    rules: *const ir.Rules,
    base: *const Base,
    report: *ir.Report,
    opts: write_mod.Options,
    /// The common graph both rule sets are flattened into, down to GDS inputs.
    flat: ir.Graph = .{},
    src: Src = undefined,
    bsrc: Src = undefined,
    base_layers: std.StringHashMapUnmanaged(BaseLayer) = .empty,
    type_flat: []NodeId = &.{},
    implied: std.StringHashMapUnmanaged(NodeId) = .empty,
    typesets: std.AutoHashMapUnmanaged(NodeId, ?[]const u8) = .empty,
    cif_layers: std.AutoHashMapUnmanaged(NodeId, []const u8) = .empty,
    lrdrc: std.ArrayList(u8) = .empty,
    lr_count: u32 = 0,
    lines: std.ArrayList(Line) = .empty,
    /// The rule being written: its words, and what follows its message.
    line: std.ArrayList(u8) = .empty,
    trailer: []const u8 = "",
    ops: [2]Operand = undefined,
    switch_name: ?[]const u8 = null,
    variants: []const u8 = "",
    euclidean: bool = true,
    dimensional: u32 = 0,
    /// The ids of the rule being written, and why it cannot be written.
    label: []const u8 = "",
    why: []const u8 = "",
    construct: []const u8 = "",
    /// The rule being written is malformed (a required option missing), not
    /// merely beyond Magic.
    invalid: bool = false,

    fn index(c: *W) Allocator.Error!void {
        c.src = try .init(c.arena, c.rules);
        c.bsrc = try .init(c.arena, &c.base.read);
        const bg = &c.base.read.graph;
        for (c.base.read.layers.items) |l| {
            const f = try c.flatten(&c.bsrc, l.expr, 0);
            const bl: BaseLayer = .{ .flat = f, .cif = c.cifName(bg.str(l.name)) };
            try c.base_layers.put(c.arena, bg.str(l.name), bl);
            for (l.aliases) |a| try c.base_layers.put(c.arena, bg.str(a), bl);
        }
        c.type_flat = try c.arena.alloc(NodeId, c.base.types.len);
        for (c.base.types, c.type_flat) |t, *f| f.* = c.base_layers.get(bg.str(t.name)).?.flat;
        for (c.base.read.checks.items) |k| {
            if (std.mem.indexOf(u8, k.id, ".implied.") == null) continue;
            try c.implied.put(c.arena, k.id, try c.flatten(&c.bsrc, k.expr, 0));
        }
        assert(c.base_layers.count() >= c.base.types.len);
    }

    /// The CIF layer `name` stands for, when it is one (`magic.read` names
    /// drc cifstyle layers by their CIF name, or `cif.` + it when taken).
    fn cifName(c: *const W, name: []const u8) ?[]const u8 {
        const defs = &c.base.cif_defs;
        if (std.mem.startsWith(u8, name, "cif.") and defs.contains(name[4..])) return name[4..];
        if (defs.contains(name) and !c.base.names.contains(name)) return name;
        return null;
    }

    /// `id` of `s` in the common graph, every named layer replaced by its
    /// derivation.
    // tidy: allow-fn(recursion) depth bound: ir.Graph.depth_max, checked on entry
    fn flatten(c: *W, s: *Src, id: NodeId, depth: u32) Allocator.Error!NodeId {
        if (s.memo.get(id)) |x| return x;
        const g = &s.rules.graph;
        const fg = &c.flat;
        if (depth > ir.Graph.depth_max) return unsupportedNode(c.arena, fg, "nesting");
        const out = if (g.opOf(id) == .ref) blk: {
            const n = g.str(g.opt(id, .what).?.name);
            if (s.layers.get(n)) |e| break :blk try c.flatten(s, e, depth + 1);
            break :blk try fg.ref(c.arena, try fg.intern(c.arena, n));
        } else blk: {
            const ins = try c.arena.alloc(NodeId, g.inputsOf(id).len);
            for (g.inputsOf(id), ins) |i, *o| o.* = try c.flatten(s, i, depth + 1);
            const opts = try c.arena.dupe(ir.Opt, g.optsOf(id));
            for (opts) |*o| if (o.value == .name) {
                o.value = .{ .name = try fg.intern(c.arena, g.str(o.value.name)) };
            };
            break :blk try fg.node(c.arena, g.opOf(id), ins, opts);
        };
        try s.memo.put(c.arena, id, out);
        assert(@backingInt(out) < fg.ops.items.len);
        return out;
    }

    /// The drc switch: the first switch any check's condition names.
    fn pickSwitch(c: *W) Allocator.Error!void {
        const g = &c.rules.graph;
        const name = for (c.rules.checks.items) |k| {
            if (k.condition.len > 0) break g.str(k.condition[0].name);
        } else return;
        c.switch_name = name;
        var list: std.ArrayList(u8) = .empty;
        for (c.rules.switches.items) |s| {
            if (!std.mem.eql(u8, g.str(s.name), name)) continue;
            var default = g.str(s.default);
            for (c.opts.switches) |o| if (std.mem.eql(u8, o.name, name)) {
                default = o.value;
            };
            try list.print(c.arena, "({s})", .{default});
            for (s.values) |v| if (!std.mem.eql(u8, g.str(v), default)) {
                try list.print(c.arena, ",({s})", .{g.str(v)});
            };
        }
        if (list.items.len == 0) {
            const why = "it names no switch of the rule set";
            try c.report.add(.@"error", .unsupported, 0, "switch '{s}': {s}", .{ name, why });
        }
        c.variants = list.items;
        assert(c.switch_name != null);
    }

    /// One drc line for `group`, checks of one expression, message and condition.
    fn rule(c: *W, group: []const ir.Check) Allocator.Error!void {
        assert(group.len >= 1);
        const first = group[0];
        if (c.opts.stages) |st| if (std.mem.indexOfScalar(schema.Stage, st, first.stage) == null) {
            return;
        };
        var label: std.ArrayList(u8) = .empty;
        for (group, 0..) |k, i| {
            try label.print(c.arena, "{s}{s}", .{ if (i == 0) "" else ", ", k.id });
        }
        if (try c.isImplied(first)) return;
        c.line.clearRetainingCapacity();
        c.trailer = "";
        c.label = label.items;
        c.invalid = false;
        const ph = c.ruleText(first) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Cannot => if (c.invalid) {
                return c.row(.@"error", .invalid, label.items, "{s}", .{c.why});
            } else return c.cannot(label.items, c.why),
        };
        const want = c.variantText(first.condition) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Cannot => return c.cannot(label.items, c.why),
        };
        const words = try c.arena.dupe(u8, c.line.items);
        if (ph == .no_message) {
            try c.lines.append(c.arena, .{ .variants = want, .words = words, .trailer = "" });
            try c.row(.info, .assumed, c.label, "Magic's exact_overlap takes no message, so " ++
                "the rule id is not written: Magic reads it back as `magic.<line>`", .{});
            return;
        }
        const msg = try c.message(group, ph);
        if (try c.merge(want, words, label.items)) return;
        try c.lines.append(c.arena, .{
            .variants = want,
            .words = words,
            .trailer = c.trailer,
            .message = msg,
        });
        assert(c.lines.items.len > 0);
    }

    /// Adds `ids` to an earlier line of the same words under the same
    /// variants: Magic keeps one of two identical rules (measured: the
    /// second's markers are not reported), so one line names both.
    fn merge(
        c: *W,
        variants: []const u8,
        words: []const u8,
        ids: []const u8,
    ) Allocator.Error!bool {
        for (c.lines.items) |*l| {
            const msg = l.message orelse continue;
            if (!std.mem.eql(u8, l.variants, variants)) continue;
            if (!std.mem.eql(u8, l.words, words)) continue;
            if (!std.mem.eql(u8, l.trailer, c.trailer)) continue;
            const close = std.mem.lastIndexOfScalar(u8, msg, ')') orelse return false;
            const both = try c.arena.print("{s}, {s}{s}", .{ msg[0..close], ids, msg[close..] });
            const before = try magic.ruleIds(c.arena, msg);
            const after = try magic.ruleIds(c.arena, both);
            if (after.len != before.len + 1 + std.mem.count(u8, ids, ",")) return false;
            l.message = both;
            try c.row(.info, .assumed, ids, "the same Magic rule as an earlier one, which Magic " ++
                "would keep alone: written once, its message naming both (\"{s}\")", .{both});
            assert(l.message.?.len > msg.len);
            return true;
        }
        return false;
    }

    /// Is `k` a contact-cut rule the base's cifoutput implies? Those are
    /// not written: the copied cifoutput gives them again.
    fn isImplied(c: *W, k: ir.Check) Allocator.Error!bool {
        const want = c.implied.get(k.id) orelse return false;
        return want == try c.flatten(&c.src, k.expr, 0);
    }

    fn cannot(c: *W, label: []const u8, why: []const u8) Allocator.Error!void {
        try write_mod.unsupported(c.report, label, c.construct, "magic", why);
    }

    fn row(
        c: *W,
        severity: schema.Severity,
        code: schema.Code,
        rule_label: []const u8,
        comptime fmt: []const u8,
        args: anytype,
    ) Allocator.Error!void {
        try write_mod.row(c.report, severity, code, rule_label, fmt, args);
    }

    /// `Cannot`, with `why` and the construct it is about.
    fn fail(c: *W, comptime fmt: []const u8, args: anytype) Error {
        c.why = try c.arena.print(fmt, args);
        return error.Cannot;
    }

    /// `Cannot` for a rule that lacks a required option: an `invalid` row.
    fn missing(c: *W, op: Op, key: Key) Error {
        c.invalid = true;
        return c.fail("a '{t}' check needs '{t}', and this one has none", .{ op, key });
    }

    fn failOn(c: *W, construct: []const u8, comptime fmt: []const u8, args: anytype) Error {
        c.construct = construct;
        return c.fail(fmt, args);
    }

    /// The words of `k`'s rule into `c.line`, and what its message's value is.
    fn ruleText(c: *W, k: ir.Check) Error!Placeholder {
        const g = &c.rules.graph;
        const e = k.expr;
        const op = g.opOf(e);
        const ins = g.inputsOf(e);
        c.construct = @tagName(op);
        if (!schema.info(op).check or std.mem.indexOfScalar(Op, &checks, op) == null) {
            return c.fail("magic cannot write a '{t}' check", .{op});
        }
        if (k.stage != .drc) return c.fail("only drc rules go to a Magic drc section", .{});
        var cif = false;
        for (ins, 0..) |in, i| {
            c.ops[i] = (if (op == .area) try c.areaOperand(in) else null) orelse try c.operand(in);
            cif = cif or c.ops[i] != .types;
        }
        if (cif and std.mem.indexOfScalar(Op, &cif_checks, op) == null) {
            return c.fail("'{s}' is no set of Magic types of the base's cifinput, and Magic " ++
                "checks a derived (CIF) layer only by width, spacing, area and maxwidth", .{
                try c.layerText(ins[0]),
            });
        }
        for (g.optsOf(e)) |o| if (!typed(op, o)) {
            c.invalid = true;
            return c.fail("option '{t}' holds a {t}, not a {t}", .{
                o.key, std.meta.activeTag(o.value), schema.keyType(op, o.key),
            });
        };
        var used: std.EnumSet(Key) = .empty;
        const ph = try c.ruleWords(e, op, cif, &used);
        try c.semantics(e, op, &used);
        for (g.optsOf(e)) |o| if (!used.contains(o.key)) {
            return c.failOn(@tagName(o.key), "option '{t}' has no Magic form on '{t}'", .{
                o.key, op,
            });
        };
        assert(c.line.items.len > 0);
        return ph;
    }

    fn layerText(c: *W, in: NodeId) Allocator.Error![]const u8 {
        const g = &c.rules.graph;
        if (g.opOf(in) == .ref) return g.str(g.opt(in, .what).?.name);
        return c.arena.print("a '{t}' expression", .{g.opOf(in)});
    }

    /// The keyword and arguments of the rule `e` (an op of `caps.checks`).
    fn ruleWords(c: *W, e: NodeId, op: Op, cif: bool, used: *std.EnumSet(Key)) Error!Placeholder {
        const g = &c.rules.graph;
        const two = g.inputsOf(e).len == 2;
        switch (op) {
            .width => {
                try c.word(if (cif) "cifwidth" else "width");
                try c.layer(0, cif);
                try c.length(e, .value, used);
            },
            .space => return c.spaceWords(e, cif, used),
            .enclose => {
                try c.word("surround");
                try c.layer(0, false);
                try c.layer(1, false);
                try c.length(e, .value, used);
                try c.presence(e, used);
            },
            .extend => {
                const overhang = flagOf(g, e, .overhang);
                used.insert(.overhang);
                try c.word(if (overhang) "overhang" else "extend");
                try c.layer(0, false);
                try c.layer(1, false);
                try c.length(e, .value, used);
                if (!overhang) try c.flags(e, &.{.exact_width}, used);
            },
            .overlap => {
                if (!flagOf(g, e, .exact)) return c.fail("Magic's only overlap rule is exact", .{});
                used.insert(.exact);
                try c.word("exact_overlap");
                try c.layer(0, false);
                return .no_message;
            },
            .rect_only => {
                try c.word("rect_only");
                try c.layer(0, false);
                return .none;
            },
            .area => {
                try c.word(if (cif) "cifarea" else "area");
                try c.layer(0, cif);
                try c.areaValue(e, used);
                try c.horizon(e, used);
                return .area;
            },
            .angle => return c.angleWords(e, used),
            .edge_rule => try c.edgeWords(e, used),
            .max_width => {
                try c.word(if (cif) "cifmaxwidth" else "maxwidth");
                try c.layer(0, cif);
                try c.length(e, .value, used);
                try c.flags(e, &.{ .bend_ok, .bend_illegal }, used);
            },
            .off_grid => {
                try c.word("off_grid");
                try c.layer(0, false);
                try c.length(e, .value, used);
            },
            else => unreachable,
        }
        assert(!two or op != .width);
        return .length;
    }

    fn spaceWords(c: *W, e: NodeId, cif: bool, used: *std.EnumSet(Key)) Error!Placeholder {
        const g = &c.rules.graph;
        const second: u8 = if (g.inputsOf(e).len == 2) 1 else 0;
        if (g.opt(e, .wide_width) != null) {
            if (cif) return c.fail("Magic has no CIF-level widespacing", .{});
            try c.word("widespacing");
            try c.layer(0, false);
            try c.length(e, .wide_width, used);
        } else {
            try c.word(if (cif) "cifspacing" else "spacing");
            try c.layer(0, cif);
        }
        try c.layer(second, cif);
        try c.length(e, .value, used);
        try c.adjacency(e, second == 1, used);
        assert(c.line.items.len > 0);
        return .length;
    }

    fn angleWords(c: *W, e: NodeId, used: *std.EnumSet(Key)) Error!Placeholder {
        const v = c.rules.graph.opt(e, .value) orelse return c.missing(.angle, .value);
        used.insert(.value);
        if (v != .int or (v.int != 45 and v.int != 90)) {
            return c.fail("Magic allows only 90° or 45° edges (`angles ... 90|45`)", .{});
        }
        try c.word("angles");
        try c.layer(0, false);
        try c.line.print(c.arena, " {d}", .{v.int});
        assert(v.int == 45 or v.int == 90);
        return .none;
    }

    /// `edge4way|edge types1 types2 d OKTypes cornerTypes cornerDist "why" [plane]`.
    fn edgeWords(c: *W, e: NodeId, used: *std.EnumSet(Key)) Error!void {
        const g = &c.rules.graph;
        if (flagOf(g, e, .overhang)) return c.overhangWords(e, used);
        used.insert(.four_way);
        try c.word(if (flagOf(g, e, .four_way)) "edge4way" else "edge");
        try c.layer(0, false);
        try c.layer(1, false);
        try c.length(e, .value, used);
        for ([_]Key{ .ok_types, .corner_types }) |k| {
            const v = g.opt(e, k) orelse return c.missing(.edge_rule, k);
            used.insert(k);
            try c.typeList(g.str(v.name));
        }
        try c.length(e, .corner_distance, used);
        if (g.opt(e, .plane)) |p| {
            used.insert(.plane);
            c.trailer = try c.arena.print(" {s}", .{g.str(p.name)});
        }
        assert(c.line.items.len > 0);
    }

    /// `overhang layers2 layers1 d`, which `magic.read` reads as the edge rule
    /// from layers1 to `space/<plane>,layers2` Magic makes of it.
    fn overhangWords(c: *W, e: NodeId, used: *std.EnumSet(Key)) Error!void {
        const g = &c.rules.graph;
        const ins = g.inputsOf(e);
        const far = try c.layerText(ins[1]);
        const comma = std.mem.indexOfScalar(u8, far, ',');
        const ok = if (g.opt(e, .ok_types)) |v| g.str(v.name) else "";
        const outer = if (comma) |i| far[i + 1 ..] else "";
        // ok_types is `layers1,layers2`: layers1 as the source wrote it.
        const inner_len = ok.len -| (outer.len + 1);
        const shaped = std.mem.startsWith(u8, far, "space/") and comma != null and
            std.mem.endsWith(u8, ok, outer) and inner_len > 0 and ok[inner_len] == ',';
        if (!shaped or c.ops[0] != .types) {
            return c.fail("an overhang edge rule must run from a type list to " ++
                "`space/<plane>,<types>`, not to '{s}'", .{far});
        }
        for ([_]Key{ .overhang, .ok_types, .corner_types, .corner_distance, .four_way }) |k| {
            used.insert(k);
        }
        try c.word("overhang");
        try c.word(outer);
        try c.word(ok[0..inner_len]);
        try c.length(e, .value, used);
        assert(c.line.items.len > 0);
    }

    fn word(c: *W, w: []const u8) Allocator.Error!void {
        if (c.line.items.len > 0) try c.line.append(c.arena, ' ');
        try c.line.appendSlice(c.arena, w);
    }

    /// Operand `i` of the rule, as a type list or (when `cif`) a CIF layer.
    fn layer(c: *W, i: u8, cif: bool) Error!void {
        const o = c.ops[i];
        if (!cif) return c.word(o.types);
        switch (o) {
            .cif => |n| try c.word(n),
            .types => |t| try c.word(try c.cifTemp(t)),
            .derived => |f| try c.word(try c.cifLayer(f, 0)),
        }
    }

    /// A type list named in an option (`corner_ok`, `ok_types`): it must be one.
    fn typeList(c: *W, name: []const u8) Error!void {
        const o = try c.named(name);
        if (o != .types) return c.fail("'{s}' is no set of Magic types", .{name});
        try c.word(o.types);
    }

    fn length(c: *W, e: NodeId, key: Key, used: *std.EnumSet(Key)) Error!void {
        const g = &c.rules.graph;
        const v = g.opt(e, key) orelse return c.missing(g.opOf(e), key);
        used.insert(key);
        try c.line.print(c.arena, " {d}", .{try c.units(v.len, c.base.unit_nm)});
    }

    /// A length in whole units of `unit_nm`, else `Cannot` (never rounded).
    fn units(c: *W, l: decimal.Length, unit_nm: Decimal) Error!i64 {
        if (!l.plain()) return c.fail("{f} has a database-unit term, which Magic has no " ++
            "form for", .{l});
        const n = div(l.um.shift(3), unit_nm) orelse
            return c.fail("{f} µm is not a whole number of {f} nm units", .{ l, unit_nm });
        return n.toInt() orelse c.fail("{f} µm is not on the {f} nm grid of the drc units", .{
            l, unit_nm,
        });
    }

    fn areaValue(c: *W, e: NodeId, used: *std.EnumSet(Key)) Error!void {
        const v = c.rules.graph.opt(e, .value) orelse return c.missing(.area, .value);
        used.insert(.value);
        const u = c.base.unit_nm;
        const n = div(div(v.area.shift(6), u) orelse Decimal.fromInt(-1), u);
        const i = (if (n) |x| x.toInt() else null) orelse
            return c.fail("{f} µm² is not a whole number of {f} nm² units", .{
                v.area, u.mul(u).?,
            });
        try c.line.print(c.arena, " {d}", .{i});
    }

    /// Magic's `minedge`: the rule's horizon, else the smallest width of the
    /// same operand in the rule set (sky130 uses that), else one drc unit.
    fn horizon(c: *W, e: NodeId, used: *std.EnumSet(Key)) Error!void {
        const g = &c.rules.graph;
        if (g.opt(e, .horizon) != null) return c.length(e, .horizon, used);
        const in = g.inputsOf(e)[0];
        var best: ?decimal.Length = null;
        for (c.rules.checks.items) |k| {
            if (g.opOf(k.expr) != .width or g.inputsOf(k.expr)[0] != in) continue;
            const v = (g.opt(k.expr, .value) orelse continue).len;
            if (best == null or lessLen(v, best.?)) best = v;
        }
        const n = if (best) |b| try c.units(b, c.base.unit_nm) else 1;
        try c.line.print(c.arena, " {d}", .{n});
    }

    /// Flags written as they are, in `keys` order.
    fn flags(c: *W, e: NodeId, keys: []const Key, used: *std.EnumSet(Key)) Error!void {
        for (keys) |k| {
            used.insert(k);
            if (flagOf(&c.rules.graph, e, k)) try c.word(@tagName(k));
        }
    }

    /// Spacing's adjacency word. A source that says none (not Magic) gets
    /// the measured equivalent: one layer, `touching_ok` (material that
    /// touches is one shape); two, `touching_illegal`, which also flags overlap.
    fn adjacency(c: *W, e: NodeId, two: bool, used: *std.EnumSet(Key)) Error!void {
        const g = &c.rules.graph;
        var any = false;
        for ([_]Key{ .touching_ok, .touching_illegal, .surround_ok }) |k| {
            used.insert(k);
            if (!flagOf(g, e, k)) continue;
            try c.word(@tagName(k));
            any = true;
        }
        used.insert(.corner_ok);
        if (g.opt(e, .corner_ok)) |v| {
            try c.word("corner_ok");
            try c.typeList(g.str(v.name));
            any = true;
        }
        assert(c.line.items.len > 0);
        if (any) return;
        try c.word(if (two) "touching_illegal" else "touching_ok");
        if (two) try c.row(.warning, .conservative, c.label, "Magic's two-layer " ++
            "spacing is written `touching_illegal`, which also flags the layers overlapping", .{});
    }

    /// Surround's presence word; a source that says none gets `absence_illegal`
    /// when an inner shape outside is flagged, else `absence_ok`.
    fn presence(c: *W, e: NodeId, used: *std.EnumSet(Key)) Error!void {
        const g = &c.rules.graph;
        used.insert(.outside);
        used.insert(.zero_enclosure);
        const before = c.line.items.len;
        try c.flags(e, &.{ .absence_ok, .absence_illegal, .directional }, used);
        if (g.opt(e, .zero_enclosure)) |z| if (std.mem.eql(u8, g.str(z.name), "ignored")) {
            try c.row(.warning, .conservative, c.label, "Magic's surround flags an inner " ++
                "edge flush with the outer one (enclosure 0); the source ignores it", .{});
        };
        if (c.line.items.len > before) return;
        const outside = g.opt(e, .outside);
        const flagged = outside != null and std.mem.eql(u8, g.str(outside.?.name), "flagged");
        try c.word(if (flagged) "absence_illegal" else "absence_ok");
        if (!flagged) try c.row(.warning, .conservative, c.label, "written `absence_ok`: " ++
            "Magic also flags an inner shape partly outside the outer one", .{});
    }

    /// Rows for the check options Magic has no per-rule form of; `Cannot`
    /// when one cannot be met at all.
    fn semantics(c: *W, e: NodeId, op: Op, used: *std.EnumSet(Key)) Error!void {
        const g = &c.rules.graph;
        const dimensional = isDimensional(op);
        for ([_]Key{ .cmp, .metric, .angled, .shielded, .corner_touch, .acute, .scope }) |k| {
            used.insert(k);
        }
        if (g.opt(e, .cmp)) |v| {
            const lt = std.mem.eql(u8, g.str(v.name), "lt");
            if (!lt or !(dimensional or op == .area)) return c.fail("Magic's rules flag only " ++
                "values below their limit (`lt`); this one is `{s}`", .{g.str(v.name)});
        }
        if (g.opt(e, .metric)) |v| try c.metric(g.str(v.name));
        if (dimensional or op == .area) try c.unset(e, .cmp, "written as Magic's `<` (lt)");
        if (dimensional) {
            try c.unset(e, .metric, "measured with the run's `drc euclidean` setting");
            try c.unset(e, .angled, "Magic measures 45° edges along x and y");
        }
        if (dimensional and isName(g, e, .angled, "normal")) {
            try c.row(.@"error", .permissive, c.label, "Magic measures 45° edges along x and " ++
                "y; a 45° violation can pass", .{});
        }
        if (flagOf(g, e, .shielded)) try c.row(.warning, .conservative, c.label, "Magic shields " ++
            "nothing: it also measures across a shape in between, so it flags more", .{});
        if (isName(g, e, .corner_touch, "ignored")) {
            try c.row(.warning, .conservative, c.label, "Magic flags shapes that meet at one " ++
                "point; the source ignores them", .{});
        }
        if (g.opt(e, .acute)) |v| try c.acute(op, g.str(v.name));
        if (g.opt(e, .scope)) |v| if (!std.mem.eql(u8, g.str(v.name), "both")) {
            try c.row(.warning, .conservative, c.label, "Magic's spacing measures within a " ++
                "shape and between shapes; the source measures `{s}` only", .{g.str(v.name)});
        };
        assert(used.contains(.cmp));
    }

    /// A `warning[assumed]` row when option `k` of `e` is unset (PLAN 4.6:
    /// unset stays unset, and writing it is reported where it matters).
    fn unset(c: *W, e: NodeId, k: Key, what: []const u8) Allocator.Error!void {
        if (c.rules.graph.opt(e, k) != null) return;
        try c.row(.warning, .assumed, c.label, "option '{t}' is unset: {s}", .{ k, what });
    }

    fn metric(c: *W, m: []const u8) Allocator.Error!void {
        if (std.mem.eql(u8, m, "projection")) {
            return c.row(.warning, .conservative, c.label, "Magic measures corners, which " ++
                "`projection` does not: it flags more", .{});
        }
        const want = if (c.euclidean) "euclidean" else "square";
        if (std.mem.eql(u8, m, want)) return;
        try c.row(.warning, .approximated, c.label, "Magic's metric is one for the whole run " ++
            "(`drc euclidean` in the rc): this `{s}` rule is measured `{s}`, as most are", .{
            m, want,
        });
    }

    /// `acute = ignored` is Magic's own behaviour (only an angle rule flags a tip).
    fn acute(c: *W, op: Op, v: []const u8) Allocator.Error!void {
        const measured = std.mem.eql(u8, v, "measured");
        if (op != .width and measured) return c.row(.warning, .approximated, c.label, "Magic's " ++
            "'{t}' has no acute-tip option: `acute = {s}` is not modelled", .{ op, v });
        if (!std.mem.eql(u8, v, "measured")) return;
        try c.row(.@"error", .permissive, c.label, "Magic's width does not measure acute " ++
            "tips: a 45° wedge tip passes, and under 45° the result depends on unrelated " ++
            "shapes at the same height (tile fracturing)", .{});
    }

    /// The operand `in` as Magic names it.
    fn operand(c: *W, in: NodeId) Error!Operand {
        const g = &c.rules.graph;
        if (g.opOf(in) == .ref) return c.named(g.str(g.opt(in, .what).?.name));
        return c.region(try c.flatten(&c.src, in, 0), "");
    }

    /// `area L`'s operand when `in` is how `magic.read` reads it: the regions
    /// of L holding a type that is not a contact, `interacting(L, plain)`.
    fn areaOperand(c: *W, in: NodeId) Error!?Operand {
        const g = &c.rules.graph;
        if (g.opOf(in) != .interacting) return null;
        const ab = g.inputsOf(in);
        if (g.opOf(ab[0]) != .ref) return null;
        const name = g.str(g.opt(ab[0], .what).?.name);
        const e = c.src.layers.get(name) orelse return null;
        if (g.opOf(e) != .@"or") return null;
        var plain: std.ArrayList(NodeId) = .empty;
        for (g.inputsOf(e)) |t| {
            if (g.opOf(t) != .ref) return null;
            const k = c.base.typeIndex(g.str(g.opt(t, .what).?.name)) orelse return null;
            if (!c.base.contact[k]) try plain.append(c.arena, try c.flatten(&c.src, t, 0));
        }
        if (plain.items.len == 0) return null;
        const want = try c.flat.node(c.arena, .@"or", plain.items, &.{});
        if (want != try c.flatten(&c.src, ab[1], 0)) return null;
        assert(g.opOf(in) == .interacting);
        return try c.named(name);
    }

    fn named(c: *W, name: []const u8) Error!Operand {
        const e = c.src.layers.get(name) orelse return c.fail("no layer is named '{s}'", .{name});
        const f = try c.flatten(&c.src, e, 0);
        if (c.base_layers.get(name)) |bl| if (bl.flat == f) {
            return if (bl.cif) |n| .{ .cif = n } else .{ .types = name };
        };
        return c.region(f, name);
    }

    fn region(c: *W, f: NodeId, name: []const u8) Allocator.Error!Operand {
        if (try c.typeSet(f, name)) |t| return .{ .types = t };
        return .{ .derived = f };
    }

    /// The set of the base's types whose union is exactly `f` (memoized),
    /// or null. `name` names `f` in the row that states the assumptions.
    fn typeSet(c: *W, f: NodeId, name: []const u8) Allocator.Error!?[]const u8 {
        if (c.typesets.get(f)) |t| return t;
        const t = try c.proveTypeSet(f, name);
        try c.typesets.put(c.arena, f, t);
        return t;
    }

    /// Takes every non-contact type that lies inside `f`, then proves their
    /// union is `f`, both by truth table over the GDS inputs. Assumed, and
    /// said in a row: a layer's other datatypes (pin, text, resistor
    /// markers) lie inside it, and the contacts `*t` adds lie on it.
    fn proveTypeSet(c: *W, f: NodeId, name: []const u8) Allocator.Error!?[]const u8 {
        const fg = &c.flat;
        var vf: Vars = .{};
        if (!leaves(fg, f, &vf, 0) or vf.n == 0) return null;
        var chosen: std.ArrayList(usize) = .empty;
        for (c.type_flat, 0..) |t, i| {
            if (c.base.contact[i] or !sharesLayer(fg, vf, t)) continue;
            if (subset(fg, t, f, vf)) try chosen.append(c.arena, i);
        }
        if (chosen.items.len == 0) return null;
        var all = vf;
        for (chosen.items) |i| if (!leaves(fg, c.type_flat[i], &all, 0)) return null;
        for (chosen.items) |i| markInside(fg, &all, vf.n, c.type_flat[i]);
        if (!covers(fg, f, c.type_flat, chosen.items, all)) return null;
        var text: std.ArrayList(u8) = .empty;
        var stars = false;
        for (chosen.items, 0..) |i, k| {
            const star = c.base.held[i];
            stars = stars or star;
            const n = c.base.read.graph.str(c.base.types[i].name);
            const sep = if (k == 0) "" else ",";
            try text.print(c.arena, "{s}{s}{s}", .{ sep, if (star) "*" else "", n });
        }
        try c.typeSetRow(name, text.items, all, stars);
        assert(text.items.len > 0);
        return text.items;
    }

    fn typeSetRow(
        c: *W,
        name: []const u8,
        text: []const u8,
        v: Vars,
        stars: bool,
    ) Allocator.Error!void {
        const g = &c.flat;
        var inside: std.ArrayList(u8) = .empty;
        for (v.ids[0..v.n], v.inside[0..v.n]) |id, in| if (in != no_var) {
            const l = g.opt(id, .layer).?.int;
            const d = if (g.opt(id, .datatype)) |x| x.int else -1;
            const sep = if (inside.items.len == 0) "" else ", ";
            try inside.print(c.arena, "{s}{d}/{d}", .{ sep, l, d });
        };
        if (inside.items.len == 0 and !stars) return;
        assert(v.n > 0);
        const what = if (name.len > 0) name else "a derived operand";
        try c.row(.warning, .assumed, what, "written as the Magic types `{s}` the base's " ++
            "cifinput reads from it: the same region where its other datatypes ({s}) lie " ++
            "inside it{s}", .{
            text,
            if (inside.items.len == 0) "none" else inside.items,
            if (stars) " and every contact `*` adds lies on it" else "",
        });
    }

    /// A `lrdrc` templayer of the type list `t`.
    fn cifTemp(c: *W, t: []const u8) Error![]const u8 {
        if (std.mem.indexOfAny(u8, t, "~()/") != null) {
            return c.fail("'{s}' cannot be a cifoutput operand (no `~`, `(` or `/` there)", .{t});
        }
        if (c.base.cifout_end == 0) {
            return c.fail("the base has no cifoutput section for a CIF layer", .{});
        }
        const name = try c.newTemp();
        try c.lrdrc.print(c.arena, " templayer {s} {s}\n", .{ name, t });
        return name;
    }

    /// A `lrdrc` layer for the region `f`, built from type sets by cifoutput
    /// operators; its operands' layers are written before it.
    // tidy: allow-fn(recursion) depth bound: ir.Graph.depth_max, checked on entry
    fn cifLayer(c: *W, f: NodeId, depth: u32) Error![]const u8 {
        if (c.cif_layers.get(f)) |n| return n;
        if (depth > ir.Graph.depth_max) return c.fail("the derivation nests too deep", .{});
        if (c.base.cifout_end == 0) {
            return c.fail("the base has no cifoutput section for a CIF layer", .{});
        }
        if (try c.typeSet(f, "")) |t| return c.cifTemp(t);
        const fg = &c.flat;
        const op = fg.opOf(f);
        const step: []const u8 = switch (op) {
            .@"and" => "and",
            .@"or" => "or",
            .not => "and-not",
            .size, .open, .close => try c.sizeStep(f, op),
            .gds => return c.fail("GDS {d}/{d} is no set of Magic types: no type of the " ++
                "base's cifinput is read from it alone (its types are sized or combine other " ++
                "layers)", .{ fg.opt(f, .layer).?.int, fg.opt(f, .datatype).?.int }),
            else => return c.fail("'{t}' has no cifoutput form", .{op}),
        };
        const ins = fg.inputsOf(f);
        const args = try c.arena.alloc([]const u8, ins.len);
        for (ins, args) |i, *a| a.* = (try c.typeSet(i, "")) orelse try c.cifLayer(i, depth + 1);
        const name = try c.newTemp();
        try c.lrdrc.print(c.arena, " templayer {s} {s}\n", .{ name, args[0] });
        if (op == .size or op == .open or op == .close) try c.lrdrc.appendSlice(c.arena, step);
        for (args[1..]) |a| try c.lrdrc.print(c.arena, " {s} {s}\n", .{ step, a });
        try c.cif_layers.put(c.arena, f, name);
        assert(c.lrdrc.items.len > 0);
        return name;
    }

    /// The cifoutput lines of a sizing: `grow d` or `shrink d` (Manhattan,
    /// square corners, as Magic's CIF sizing is); `open d` is `shrink d`
    /// then `grow d`, `close d` the other way round.
    fn sizeStep(c: *W, f: NodeId, op: Op) Error![]const u8 {
        const fg = &c.flat;
        if (op != .size) {
            const v = (fg.opt(f, .value) orelse return c.fail("'{t}' has no value", .{op})).len;
            const n = try c.units(v, c.base.cif_unit_nm);
            const first = if (op == .open) "shrink" else "grow";
            const then = if (op == .open) "grow" else "shrink";
            return c.arena.print(" {s} {d}\n {s} {d}\n", .{ first, n, then, n });
        }
        const dx = (fg.opt(f, .dx) orelse return c.fail("a size with no dx", .{})).len;
        const dy = (fg.opt(f, .dy) orelse return c.fail("a size with no dy", .{})).len;
        if (!dx.eql(dy)) return c.fail("Magic's grow and shrink size x and y alike", .{});
        if (fg.opt(f, .corner)) |k| if (!std.mem.eql(u8, fg.str(k.name), "square")) {
            return c.fail("Magic's grow keeps corners square, not `{s}`", .{fg.str(k.name)});
        };
        const n = try c.units(dx, c.base.cif_unit_nm);
        assert(dx.eql(dy));
        if (n < 0) return c.arena.print(" shrink {d}\n", .{-n});
        return c.arena.print(" grow {d}\n", .{n});
    }

    fn newTemp(c: *W) Allocator.Error![]const u8 {
        var k = c.lr_count;
        for (0..1000) |_| {
            k += 1;
            const name = try c.arena.print("lr_{d}", .{k});
            if (c.base.cif_defs.contains(name) or c.base.names.contains(name)) continue;
            c.lr_count = k;
            return name;
        }
        unreachable; // a base with 1000 layers named lr_N
    }

    /// The `variants` list a rule under `cond` is written in; `*` for always.
    fn variantText(c: *W, cond: []const ir.Cond) Error![]const u8 {
        if (cond.len == 0) return "*";
        if (cond.len > 1) return c.fail("a rule under two switches: a Magic drc style has one " ++
            "list of variants", .{});
        const g = &c.rules.graph;
        const name = g.str(cond[0].name);
        if (!std.mem.eql(u8, name, c.switch_name.?)) return c.fail("switch '{s}': a Magic drc " ++
            "style has one list of variants, and this deck's is '{s}'", .{ name, c.switch_name.? });
        var t: std.ArrayList(u8) = .empty;
        for (cond[0].values, 0..) |v, i| {
            try t.print(c.arena, "{s}({s})", .{ if (i == 0) "" else ",", g.str(v) });
        }
        assert(t.items.len > 0);
        return t.items;
    }

    /// The source's message when its last `( ... )` names exactly these
    /// rules (Magic keeps ids only there); else it with the ids added, and
    /// with the value placeholder when the source had no message.
    fn message(c: *W, group: []const ir.Check, ph: Placeholder) Allocator.Error![]const u8 {
        const m = group[0].message;
        const ids = try magic.ruleIds(c.arena, m);
        var same = ids.len == group.len;
        if (same) for (ids, group) |a, k| {
            same = same and std.mem.eql(u8, a, k.id);
        };
        if (same and std.mem.indexOfScalar(u8, m, '"') == null) return m;
        var t: std.ArrayList(u8) = .empty;
        for (m) |ch| try t.append(c.arena, if (ch == '"') '\'' else ch);
        if (t.items.len == 0) try t.print(c.arena, "{t}", .{c.rules.graph.opOf(group[0].expr)});
        if (m.len == 0) switch (ph) {
            .none, .no_message => {},
            .length => try t.appendSlice(c.arena, " < %d"),
            .area => try t.appendSlice(c.arena, " < %a"),
        };
        try t.print(c.arena, " ({s})", .{c.label});
        if (m.len > 0) try c.row(.info, .assumed, c.label, "message written as \"{s}\": Magic " ++
            "names a rule only in its message", .{t.items});
        assert(t.items.len > m.len);
        return t.items;
    }

    /// The rc the rules need, and its row.
    fn metricRows(c: *W) Allocator.Error![]const u8 {
        const grid = try c.gridRc();
        if (c.dimensional == 0) return grid;
        const on = if (c.euclidean) "on" else "off";
        const rc = try c.arena.print("drc euclidean {s}\n", .{on});
        try c.report.add(.info, .assumed, 0, "requires `drc euclidean {s}` in the Magic rc " ++
            "(Magic's metric is not in the tech file): {s}", .{ on, rc[0 .. rc.len - 1] });
        assert(rc.len > 0);
        return try c.arena.print("{s}{s}", .{ grid, rc });
    }

    /// The guarded `scalegrid 1 K` that puts Magic on `rules.grid_nm`, or "".
    fn gridRc(c: *W) Allocator.Error![]const u8 {
        const g = c.rules.grid_nm orelse return "";
        const lam = c.base.lambda_nm orelse return "";
        if (div(g, lam)) |m| if (m.toInt()) |mi| if (mi >= 1) return ""; // grid coarser than lambda
        const ki = (div(lam, g) orelse return try c.grid_bad(g)).toInt() orelse
            return try c.grid_bad(g);
        if (ki < 2) return try c.grid_bad(g);
        try c.report.add(.info, .assumed, 0, "requires `scalegrid 1 {d}` in the Magic rc " ++
            "(layout grid {f} nm, lambda {f} nm)", .{ ki, g, lam });
        return try c.arena.print(
            "if {{[lindex [tech lambda] 1] < {d}}} {{\n    scalegrid 1 {d}\n}}\n",
            .{ ki, ki },
        );
    }

    fn grid_bad(c: *W, g: Decimal) Allocator.Error![]const u8 {
        try c.report.add(.warning, .unsupported, 0, "the layout grid {f} nm is not lambda " ++
            "over a whole number: no `scalegrid 1 K` can set it", .{g});
        return "";
    }

    /// The base, its drc section replaced and `lrdrc` appended to cifoutput.
    fn assemble(c: *W) Allocator.Error![]const u8 {
        const b = c.base;
        var out: std.ArrayList(u8) = .empty;
        var n: u32 = 1;
        while (n <= b.lines.len) : (n += 1) {
            if (n == b.cifout_end and c.lrdrc.items.len > 0) {
                try out.appendSlice(c.arena, "style lrdrc\n");
                for (b.lines[b.cif_body[0] - 1 .. b.cif_body[1]]) |l| {
                    try out.appendSlice(c.arena, l);
                    try out.append(c.arena, '\n');
                }
                try out.appendSlice(c.arena, c.lrdrc.items);
            }
            try out.appendSlice(c.arena, b.lines[n - 1]);
            if (n < b.lines.len) try out.append(c.arena, '\n');
            if (n == b.drc_line) {
                try c.drcHead(&out);
                try c.body(&out);
                n = b.drc_end - 1;
            }
        }
        assert(out.items.len > 0);
        return out.items;
    }

    /// The rules, each under its `variants` line when that changes.
    fn body(c: *W, out: *std.ArrayList(u8)) Allocator.Error!void {
        var state: []const u8 = "*";
        for (c.lines.items) |l| {
            if (!std.mem.eql(u8, l.variants, state)) {
                try out.print(c.arena, " variants {s}\n", .{l.variants});
                state = l.variants;
            }
            try out.print(c.arena, " {s}", .{l.words});
            if (l.message) |m| try out.print(c.arena, " \"{s}\"{s}", .{ m, l.trailer });
            try out.append(c.arena, '\n');
        }
        assert(std.mem.eql(u8, state, "*") or c.lines.items.len > 0);
    }

    fn drcHead(c: *W, out: *std.ArrayList(u8)) Allocator.Error!void {
        const b = c.base;
        try out.appendSlice(c.arena, "# Written by LayoutRack from canonical rules.\n");
        try out.print(c.arena, " style {s}", .{b.style});
        if (c.variants.len > 0) try out.print(c.arena, " variants {s}", .{c.variants});
        try out.append(c.arena, '\n');
        if (b.scalefactor) |s| try out.print(c.arena, " scalefactor {s}\n", .{s});
        const cifstyle = if (c.lrdrc.items.len > 0) "lrdrc" else b.cifstyle;
        if (cifstyle) |s| try out.print(c.arena, " cifstyle {s}\n", .{s});
    }
};

/// A truth table's variables: GDS inputs and opaque steps (sizing, ...),
/// and for each the variable it is assumed to lie inside, or `no_var`.
const Vars = struct {
    ids: [vars_max]NodeId = undefined,
    inside: [vars_max]u8 = @splat(no_var),
    n: u8 = 0,
};

fn findSection(doc: records.Doc, name: []const u8) ?records.Section {
    for (doc.sections) |s| if (std.mem.eql(u8, s.name, name)) return s;
    return null;
}

/// The line of the `end` closing the section opened at line `open`.
fn sectionEnd(lines: []const []const u8, open: u32) u32 {
    assert(open >= 1);
    var cont = false;
    for (lines[open..], open + 1..) |l, n| {
        const t = std.mem.trim(u8, l, " \t\r");
        if (!cont and std.mem.eql(u8, t, "end")) return @intCast(n);
        cont = t.len > 0 and t[t.len - 1] == '\\' and t[0] != '#';
    }
    return @intCast(lines.len);
}

fn isWord(r: records.Record, w: []const u8) bool {
    return std.mem.eql(u8, r.tokens[0].text, w);
}

/// nm per unit of a `scalefactor` line, as `magic.read` reads it.
fn cifUnit(r: records.Record) Decimal {
    const last = r.tokens[r.tokens.len - 1].text;
    if (std.mem.eql(u8, last, "nanometers")) return Decimal.fromInt(1);
    if (std.mem.eql(u8, last, "angstroms")) return Decimal.parse("0.1").?;
    return Decimal.fromInt(10);
}

/// `a / b` when exact.
fn div(a: Decimal, b: Decimal) ?Decimal {
    if (b.coef == 0) return null;
    return (a.divInt(b.coef) orelse return null).shift(-b.exp);
}

fn lessLen(a: decimal.Length, b: decimal.Length) bool {
    const e = @min(a.um.exp, b.um.exp);
    return scaled(a.um, e) < scaled(b.um, e);
}

fn scaled(d: Decimal, e: i16) i128 {
    assert(d.exp >= e);
    var v: i128 = d.coef;
    for (0..@intCast(d.exp - e)) |_| v *= 10;
    return v;
}

/// Does option `o` of an `op` node hold the type `schema.keyType` says?
fn typed(op: Op, o: ir.Opt) bool {
    return switch (schema.keyType(op, o.key)) {
        .length => o.value == .len,
        .area => o.value == .area,
        .int => o.value == .int,
        .flag => o.value == .flag,
        .name => o.value == .name,
    };
}

fn flagOf(g: *const ir.Graph, e: NodeId, k: Key) bool {
    const v = g.opt(e, k) orelse return false;
    return v == .flag and v.flag;
}

fn isName(g: *const ir.Graph, e: NodeId, k: Key, w: []const u8) bool {
    const v = g.opt(e, k) orelse return false;
    return v == .name and std.mem.eql(u8, g.str(v.name), w);
}

fn isDimensional(op: Op) bool {
    return switch (op) {
        .width, .space, .enclose, .extend, .edge_rule => true,
        else => false,
    };
}

fn unsupportedNode(arena: Allocator, g: *ir.Graph, what: []const u8) Allocator.Error!NodeId {
    const n = try g.intern(arena, what);
    return g.node(arena, .unsupported, &.{}, &.{.{ .key = .what, .value = .{ .name = n } }});
}

/// Do `a` and `b` come from one source line (one expression, message, condition)?
fn sameLine(a: ir.Check, b: ir.Check) bool {
    if (a.expr != b.expr or a.stage != b.stage) return false;
    if (!std.mem.eql(u8, a.message, b.message) or a.condition.len != b.condition.len) return false;
    for (a.condition, b.condition) |x, y| {
        if (x.name != y.name or !std.mem.eql(ir.Name, x.values, y.values)) return false;
    }
    return true;
}

/// Sets `c.euclidean` (most dimensional checks measure Euclidean) and
/// counts those checks into `c.dimensional`.
fn majorityEuclidean(c: *W) void {
    const g = &c.rules.graph;
    var euclid: u32 = 0;
    var square: u32 = 0;
    for (c.rules.checks.items) |k| {
        const v = g.opt(k.expr, .metric) orelse continue;
        if (v != .name) continue;
        euclid += @intFromBool(std.mem.eql(u8, g.str(v.name), "euclidean"));
        square += @intFromBool(std.mem.eql(u8, g.str(v.name), "square"));
    }
    c.dimensional = euclid + square;
    c.euclidean = euclid >= square;
}

/// Collects the variables of `id` into `v`; false when there are more than `vars_max`.
// tidy: allow-fn(recursion) depth bound: ir.Graph.depth_max, checked on entry
fn leaves(g: *const ir.Graph, id: NodeId, v: *Vars, depth: u32) bool {
    if (depth > ir.Graph.depth_max) return false;
    switch (g.opOf(id)) {
        .@"and", .@"or", .not, .xor => {
            for (g.inputsOf(id)) |i| if (!leaves(g, i, v, depth + 1)) return false;
            return true;
        },
        .empty, .extent => return true,
        else => {
            if (std.mem.indexOfScalar(NodeId, v.ids[0..v.n], id) != null) return true;
            if (v.n == vars_max) return false;
            v.ids[v.n] = id;
            v.n += 1;
            return true;
        },
    }
}

/// Each variable past the first `n_f` (the target's own) that type `t`
/// reads beside the target's input of the same GDS layer is another
/// datatype of it (pin, text, a resistor marker): assumed inside it.
fn markInside(g: *const ir.Graph, v: *Vars, n_f: u8, t: NodeId) void {
    assert(n_f <= v.n);
    var vt: Vars = .{};
    if (!leaves(g, t, &vt, 0)) return;
    const in_t = vt.ids[0..vt.n];
    for (n_f..v.n) |i| {
        const l = gdsLayer(g, v.ids[i]) orelse continue;
        if (std.mem.indexOfScalar(NodeId, in_t, v.ids[i]) == null) continue;
        for (0..n_f) |j| {
            if (gdsLayer(g, v.ids[j]) != l) continue;
            if (std.mem.indexOfScalar(NodeId, in_t, v.ids[j]) == null) continue;
            v.inside[i] = @intCast(j);
            break;
        }
    }
}

fn gdsLayer(g: *const ir.Graph, id: NodeId) ?i64 {
    return switch (g.opOf(id)) {
        .gds, .gds_any => g.opt(id, .layer).?.int,
        else => null,
    };
}

fn sharesLayer(g: *const ir.Graph, vf: Vars, t: NodeId) bool {
    var vt: Vars = .{};
    if (!leaves(g, t, &vt, 0)) return false;
    for (vt.ids[0..vt.n]) |a| {
        const l = gdsLayer(g, a) orelse continue;
        for (vf.ids[0..vf.n]) |b| if (gdsLayer(g, b) == l) return true;
    }
    return false;
}

fn valid(v: Vars, row: u32) bool {
    for (v.inside[0..v.n], 0..) |in, i| {
        if (in == no_var) continue;
        if (((row >> @intCast(i)) & 1) == 1 and ((row >> @intCast(in)) & 1) == 0) return false;
    }
    return true;
}

/// Is `t` inside `f`, and not empty, on every assignment of their inputs?
fn subset(g: *const ir.Graph, t: NodeId, f: NodeId, vf: Vars) bool {
    var v = vf;
    if (!leaves(g, t, &v, 0)) return false;
    markInside(g, &v, vf.n, t);
    var some = false;
    for (0..@as(u32, 1) << @intCast(v.n)) |r| {
        const row: u32 = @intCast(r);
        if (!valid(v, row) or !eval(g, t, v, row, 0)) continue;
        if (!eval(g, f, v, row, 0)) return false;
        some = true;
    }
    return some;
}

/// Is the union of `types[chosen]` exactly `f`?
fn covers(
    g: *const ir.Graph,
    f: NodeId,
    types: []const NodeId,
    chosen: []const usize,
    v: Vars,
) bool {
    assert(v.n <= vars_max);
    for (0..@as(u32, 1) << @intCast(v.n)) |r| {
        const row: u32 = @intCast(r);
        if (!valid(v, row)) continue;
        var any = false;
        for (chosen) |i| any = any or eval(g, types[i], v, row, 0);
        if (any != eval(g, f, v, row, 0)) return false;
    }
    return true;
}

// tidy: allow-fn(recursion) depth bound: ir.Graph.depth_max, checked on entry
fn eval(g: *const ir.Graph, id: NodeId, v: Vars, row: u32, depth: u32) bool {
    if (depth > ir.Graph.depth_max) return false;
    const ins = g.inputsOf(id);
    return switch (g.opOf(id)) {
        .@"and" => for (ins) |i| {
            if (!eval(g, i, v, row, depth + 1)) break false;
        } else true,
        .@"or" => for (ins) |i| {
            if (eval(g, i, v, row, depth + 1)) break true;
        } else false,
        .not => eval(g, ins[0], v, row, depth + 1) and !eval(g, ins[1], v, row, depth + 1),
        .xor => eval(g, ins[0], v, row, depth + 1) != eval(g, ins[1], v, row, depth + 1),
        .empty => false,
        .extent => true,
        else => ((row >> @intCast(std.mem.indexOfScalar(NodeId, v.ids[0..v.n], id).?)) & 1) == 1,
    };
}

const rules_json = @import("../rules_json.zig");

/// `rules` as `rules` JSON with every check message blanked, and every id
/// `magic.<line>` (which names a rule by its line) as `magic.*`.
fn shape(arena: Allocator, rules: *ir.Rules) ![]const u8 {
    for (rules.checks.items) |*k| {
        k.message = "";
        k.file = "";
        k.line = 0;
        if (std.mem.startsWith(u8, k.id, "magic.")) k.id = "magic.*";
    }
    for (rules.connects.items) |*c| c.line = 0;
    var out: std.Io.Writer.Allocating = .init(arena);
    try rules_json.write(&out.writer, rules);
    return out.written();
}

fn writeText(
    arena: Allocator,
    rules: *const ir.Rules,
    base: []const u8,
    report: *ir.Report,
) ![2][]const u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    var rc: std.Io.Writer.Allocating = .init(arena);
    try write(arena, rules, .{ .base = base, .rc = &rc.writer }, &out.writer, report);
    return .{ out.written(), rc.written() };
}

test "sky130A.tech written on itself reads back the same rules, and writes the same bytes" {
    const home = std.testing.environ.getPosix("HOME") orelse return error.SkipZigTest;
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const dir = try std.fs.path.join(arena, &.{ home, ".volare/sky130A/libs.tech/magic" });
    const cwd = std.Io.Dir.cwd();
    const io = std.testing.io;
    const tech_path = try std.fs.path.join(arena, &.{ dir, "sky130A.tech" });
    const tech = cwd.readFileAlloc(io, tech_path, arena, .limited(64 << 20)) catch
        return error.SkipZigTest;
    const rc_path = try std.fs.path.join(arena, &.{ dir, "sky130A.magicrc" });
    const rc = try cwd.readFileAlloc(io, rc_path, arena, .limited(1 << 20));
    var r0: ir.Report = .init(arena);
    var rules = try magic.read(arena, tech, .{ .rc = rc }, &r0);
    var report: ir.Report = .init(arena);
    const got = try writeText(arena, &rules, tech, &report);
    const want_rc = "if {[lindex [tech lambda] 1] < 2} {\n    scalegrid 1 2\n}\ndrc euclidean on\n";
    try std.testing.expectEqualStrings(want_rc, got[1]);
    var r1: ir.Report = .init(arena);
    var again = try magic.read(arena, got[0], .{ .rc = got[1] }, &r1);
    var report2: ir.Report = .init(arena);
    const twice = try writeText(arena, &again, tech, &report2);
    try std.testing.expectEqualStrings(got[0], twice[0]);
    var report3: ir.Report = .init(arena);
    try std.testing.expectEqualStrings(got[0], (try writeText(arena, &rules, tech, &report3))[0]);
    for (report.entries.items) |e| try std.testing.expect(e.severity == .info);
    // Messages change only where a row says so.
    for (rules.checks.items, again.checks.items) |a, b| {
        if (std.mem.eql(u8, a.message, b.message)) continue;
        const said = for (report.entries.items) |e| {
            if (std.mem.eql(u8, e.rule, a.id)) break true;
        } else false;
        try std.testing.expect(said);
    }
    try std.testing.expectEqualStrings(try shape(arena, &rules), try shape(arena, &again));
}

const tiny_tech =
    \\tech
    \\ tiny
    \\end
    \\planes
    \\ metal1,m1
    \\ metal2,m2
    \\end
    \\types
    \\ metal1 metal1,m1
    \\ metal1 rm1
    \\ metal2 metal2,m2
    \\ metal1 via1,v1
    \\end
    \\contact
    \\ via1 metal1 metal2
    \\end
    \\aliases
    \\ allm1 *m1,rm1
    \\end
    \\cifoutput
    \\style gdsii
    \\ scalefactor 10 nanometers
    \\ layer MET1 allm1
    \\ calma 68 20
    \\end
    \\cifinput
    \\style s
    \\ scalefactor 10 nanometers
    \\ layer m1 MET1,MET1PIN
    \\ and-not MET1RES
    \\ layer rm1 MET1
    \\ and MET1RES
    \\ layer m2 MET2
    \\ layer v1 VIA1
    \\ grow 50
    \\ calma MET1 68 20
    \\ calma MET1PIN 68 16
    \\ calma MET1RES 68 13
    \\ calma MET2 69 20
    \\ calma VIA1 68 44
    \\end
    \\drc
    \\ style drc variants (fast),(full)
    \\ scalefactor 10
    \\ width allm1 140 "Metal1 width < %d (met1.1)"
    \\ variants (full)
    \\ spacing allm1 allm1 140 touching_ok "Metal1 spacing < %d (met1.2, 3)"
    \\ variants *
    \\ area allm1 83000 140 "no id here"
    \\end
    \\
;

test "a small tech written on itself: same rules; foreign GDS rules become type sets or lrdrc" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var r0: ir.Report = .init(arena);
    var rules = try magic.read(arena, tiny_tech, .{ .rc = "drc euclidean on\n" }, &r0);
    var report: ir.Report = .init(arena);
    const got = try writeText(arena, &rules, tiny_tech, &report);
    var r1: ir.Report = .init(arena);
    var again = try magic.read(arena, got[0], .{ .rc = got[1] }, &r1);
    try std.testing.expectEqualStrings(try shape(arena, &rules), try shape(arena, &again));
    // Everything outside the drc section is the base's own bytes.
    const at = std.mem.indexOf(u8, tiny_tech, "drc\n style").?;
    try std.testing.expectEqualStrings(tiny_tech[0..at], got[0][0..at]);
    try std.testing.expect(std.mem.indexOf(u8, got[0], "\"no id here (magic.") != null);

    // Foreign: GDS met1 is `*m1,rm1` (pin and resistor datatypes inside it);
    // met1 & met2 is a lrdrc layer; the via cut (grown by cifinput) is no type set.
    const doc =
        \\{"format":"layoutrack-rules","version":1,"dbu_nm":1,
        \\"layers":[{"name":"met1","expr":["gds",68,20]},{"name":"met2","expr":["gds",69,20]},
        \\{"name":"via","expr":["gds",68,44]},{"name":"both","expr":["and","met1","met2"]}],
        \\"checks":[
        \\{"id":"m1.w","stage":"drc","message":"","expr":["width","met1",{"value":"0.14",
        \\"cmp":"lt","metric":"euclidean","angled":"normal"}]},
        \\{"id":"m12.w","stage":"drc","message":"","expr":["width","both",{"value":"0.14"}]},
        \\{"id":"v.e","stage":"drc","message":"","expr":["enclose","via","met1",{"value":"0.055"}]},
        \\{"id":"m1.odd","stage":"drc","message":"","expr":["width","met1",{"value":"0.1405"}]}],
        \\"connects":[],"devices":[],"stack":null,"switches":[]}
    ;
    var rj: ir.Report = .init(arena);
    const foreign = (try rules_json.parse(arena, doc, &rj)).?;
    var fr: ir.Report = .init(arena);
    const out = try writeText(arena, &foreign, tiny_tech, &fr);
    const text = out[0];
    const w = " width *metal1,rm1 140 \"width < %d (m1.w)\"";
    try std.testing.expect(std.mem.indexOf(u8, text, w) != null);
    const lr = " templayer lr_1 *metal1,rm1\n and *metal2\n";
    try std.testing.expect(std.mem.indexOf(u8, text, lr) != null);
    try std.testing.expect(std.mem.indexOf(u8, text, " cifwidth lr_1 140") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, " cifstyle lrdrc") != null);
    var seen: [3]bool = @splat(false);
    for (fr.entries.items) |e| {
        if (std.mem.eql(u8, e.rule, "v.e")) seen[0] = e.code == .unsupported;
        if (std.mem.eql(u8, e.rule, "m1.odd")) seen[1] = e.code == .unsupported;
        if (std.mem.eql(u8, e.rule, "m1.w") and e.code == .permissive) seen[2] = true;
    }
    for (seen) |x| try std.testing.expect(x);
    var rf: ir.Report = .init(arena);
    _ = try magic.read(arena, text, .{}, &rf);
    for (rf.entries.items) |e| try std.testing.expect(e.code != .unknown_construct);
}

test "a check of every kind with its options unset is a line or a row, never a panic" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var rules: ir.Rules = .init(Decimal.fromInt(1));
    const g = &rules.graph;
    const m1 = try g.intern(arena, "met1");
    const gds = try g.node(arena, .gds, &.{}, &.{
        .{ .key = .layer, .value = .{ .int = 68 } },
        .{ .key = .datatype, .value = .{ .int = 20 } },
    });
    try rules.layers.append(arena, .{ .name = m1, .expr = gds });
    const ref = try g.ref(arena, m1);
    const len: decimal.Length = .{ .um = Decimal.parse("0.14").? };
    const value: ir.Opt = .{ .key = .value, .value = .{ .len = len } };
    var n: u32 = 0;
    for (std.enums.values(Op)) |op| {
        const info = schema.info(op);
        if (!info.check) continue;
        const ins = [_]NodeId{ ref, ref };
        const v: ir.Opt = switch (info.value) {
            .area => .{ .key = .value, .value = .{ .area = Decimal.parse("0.083").? } },
            .int => .{ .key = .value, .value = .{ .int = 45 } },
            else => value,
        };
        // Bare (not even a value), then with the value only.
        for ([_][]const ir.Opt{ &.{}, &.{v} }) |opts| {
            const e = try g.node(arena, op, ins[0..info.inputs_min], opts);
            const id = try arena.print("k{d}", .{n});
            n += 1;
            try rules.checks.append(arena, .{ .id = id, .stage = .drc, .message = "", .expr = e });
        }
    }
    var report: ir.Report = .init(arena);
    const got = try writeText(arena, &rules, tiny_tech, &report);
    for (rules.checks.items) |k| {
        const said = for (report.entries.items) |e| {
            if (std.mem.indexOf(u8, e.rule, k.id) != null) break true;
        } else false;
        const quoted = try arena.print("({s})", .{k.id});
        const written = std.mem.indexOf(u8, got[0], quoted) != null;
        try std.testing.expect(said or written);
    }
    for (report.entries.items) |e| {
        if (e.code != .invalid) continue;
        try std.testing.expect(std.mem.indexOf(u8, e.message, "needs") != null);
    }
    assert(n >= 2);
}
