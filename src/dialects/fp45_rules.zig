//! FreePDK45's rule table (`ncsu_basekit/techfile/rules.txt`) → canonical
//! rules. Each line is tab-separated: `RuleNo RuleType Desc Type Layers
//! Value Rel Layers2 Extra DerLayerName`.
//!
//! A `drc` row whose `Type` names a check becomes that check, with `Rel <`
//! as `cmp lt`: `width` and `area` on `Layers`, `sep` on `Layers` (and
//! `Layers2` when given: the spacing between the two), `enc` with `Layers`
//! the outer layer and `Layers2` the inner (`Poly.4 enc active ... poly`:
//! active encloses poly). A quoted list (`"nwell,pwell"`) is a derived
//! layer named by its text, the `or` of its members, as Magic's type lists
//! are. Layer names are kept as written (`polyEdge` too); one gets the GDS
//! pair `layer_names` gives it, else a `named` placeholder with an
//! `assumed` row.
//!
//! Not values, so left out with a row at their line: `com` rows with a value
//! (rules commented out; FreePDK45's Calibre deck has none of them),
//! `saveDerived` rows (layer derivations), `drc` rows with `Extra` set or a
//! `Rel` other than `<`. Section headings (`com` with no value) have no row.
//!
//! Cites: docs/dev/PLAN.md 6 ("value sources ... absent, not guessed").
//!
//! Contents:
//! - `pub const caps: caps_mod.Caps`
//! - `pub fn read(arena: Allocator, source: []const u8, layer_names: []const GdsName,
//!   report: *ir.Report) Allocator.Error!ir.Rules`

const std = @import("std");
const ir = @import("../core/ir.zig");
const schema = @import("../core/schema.zig");
const decimal = @import("../core/decimal.zig");
const caps_mod = @import("../caps.zig");
const GdsName = @import("magic.zig").GdsName;
const Allocator = std.mem.Allocator;
const assert = std.debug.assert;
const Decimal = decimal.Decimal;
const NodeId = ir.NodeId;

/// What `read` produces.
pub const caps: caps_mod.Caps = .{ .read = .{
    .checks = &.{ .width, .space, .enclose, .area },
    .ops = &.{ .ref, .gds, .named, .@"or" },
    .options = &.{ .value, .cmp },
    .stages = &.{.drc},
} };

/// The rules of a `rules.txt`. Every line not read has a row in `report`.
pub fn read(
    arena: Allocator,
    source: []const u8,
    layer_names: []const GdsName,
    report: *ir.Report,
) Allocator.Error!ir.Rules {
    return readPath(arena, source, "", layer_names, report);
}

pub fn readPath(
    arena: Allocator,
    source: []const u8,
    path: []const u8,
    layer_names: []const GdsName,
    report: *ir.Report,
) Allocator.Error!ir.Rules {
    var rules: ir.Rules = .init(Decimal.fromInt(1));
    var c: Ctx = .{
        .arena = arena,
        .report = report,
        .rules = &rules,
        .names = layer_names,
        .path = path,
    };
    var it = std.mem.splitScalar(u8, source, '\n');
    var line: u32 = 0;
    while (it.next()) |raw| {
        line += 1;
        const text = std.mem.trimEnd(u8, raw, "\r");
        if (std.mem.trim(u8, text, " \t").len == 0) continue;
        var f: [field_count][]const u8 = @splat("");
        var cols = std.mem.splitScalar(u8, text, '\t');
        for (&f) |*x| x.* = std.mem.trim(u8, cols.next() orelse break, " ");
        if (line == 1 and std.mem.eql(u8, f[0], "RuleNo")) continue;
        try c.row(f, line);
    }
    assert(line >= 1);
    return rules;
}

// ---- private ----

const field_count = 10;

/// Columns of a row.
const col = struct {
    const id = 0;
    const rule_type = 1;
    const desc = 2;
    const kind = 3;
    const layers = 4;
    const value = 5;
    const rel = 6;
    const layers2 = 7;
    const extra = 8;
};

const Ctx = struct {
    path: []const u8,
    arena: Allocator,
    report: *ir.Report,
    rules: *ir.Rules,
    names: []const GdsName,

    fn row(c: *Ctx, f: [field_count][]const u8, line: u32) Allocator.Error!void {
        assert(line >= 1);
        const rt = f[col.rule_type];
        const id = f[col.id];
        if (std.mem.eql(u8, rt, "com")) {
            if (f[col.value].len == 0 or Decimal.parse(f[col.value]) == null) return; // a heading
            return c.report.add(.info, .skipped, line, "{s}: commented out (RuleType com)", .{id});
        }
        if (std.mem.eql(u8, rt, "saveDerived")) {
            return c.lost(line, "{s}: a layer derivation ({s}), not a value", .{ id, f[col.kind] });
        }
        if (!std.mem.eql(u8, rt, "drc")) {
            const why = "{s}: RuleType '{s}'";
            return c.report.add(.@"error", .unknown_construct, line, why, .{ id, rt });
        }
        if (f[col.extra].len > 0) {
            return c.lost(line, "{s}: Extra '{s}' has no canonical form", .{ id, f[col.extra] });
        }
        if (!std.mem.eql(u8, f[col.rel], "<")) {
            return c.lost(line, "{s}: Rel '{s}' (only '<' is a minimum)", .{ id, f[col.rel] });
        }
        const v = Decimal.parse(f[col.value]) orelse {
            const why = "{s}: value '{s}' is not a number";
            return c.report.add(.@"error", .unknown_construct, line, why, .{ id, f[col.value] });
        };
        try c.drc(f, line, v);
    }

    /// An `unsupported` row: the line says something with no canonical form.
    fn lost(c: *Ctx, line: u32, comptime fmt: []const u8, args: anytype) Allocator.Error!void {
        try c.report.add(.@"error", .unsupported, line, fmt, args);
    }

    fn drc(c: *Ctx, f: [field_count][]const u8, line: u32, v: Decimal) Allocator.Error!void {
        const g = &c.rules.graph;
        const kind = f[col.kind];
        const op: schema.Op = if (std.mem.eql(u8, kind, "width"))
            .width
        else if (std.mem.eql(u8, kind, "sep"))
            .space
        else if (std.mem.eql(u8, kind, "enc"))
            .enclose
        else if (std.mem.eql(u8, kind, "area"))
            .area
        else
            return c.lost(line, "{s}: Type '{s}'", .{ f[col.id], kind });
        const two = f[col.layers2].len > 0;
        if (op == .enclose and !two) {
            return c.lost(line, "{s}: enc without Layers2, the inner layer", .{f[col.id]});
        }
        if ((op == .width or op == .area) and two) {
            return c.lost(line, "{s}: {s} of two layers", .{ f[col.id], kind });
        }
        const a = try c.operand(f[col.layers], line);
        var inputs: [2]NodeId = .{ a, a };
        if (two) inputs = if (op == .enclose)
            .{ try c.operand(f[col.layers2], line), a }
        else
            .{ a, try c.operand(f[col.layers2], line) };
        const value: ir.Value = if (op == .area) .{ .area = v } else .{ .len = .{ .um = v } };
        const lt = try g.intern(c.arena, "lt");
        const expr = try g.node(c.arena, op, inputs[0..if (two) 2 else 1], &.{
            .{ .key = .value, .value = value },
            .{ .key = .cmp, .value = .{ .name = lt } },
        });
        const msg = try c.arena.print("{s} (line {d})", .{ f[col.desc], line });
        try c.rules.checks.append(
            c.arena,
            .{
                .id = f[col.id],
                .stage = .drc,
                .message = msg,
                .expr = expr,
                .file = c.path,
                .line = line,
            },
        );
        assert(schema.info(op).check);
    }

    /// A layer, or a quoted list of them, as a node; layers are made on first use.
    fn operand(c: *Ctx, text: []const u8, line: u32) Allocator.Error!NodeId {
        const g = &c.rules.graph;
        const list = std.mem.trim(u8, text, "\"");
        var refs: std.ArrayList(NodeId) = .empty;
        var it = std.mem.splitScalar(u8, list, ',');
        while (it.next()) |name| {
            try refs.append(c.arena, try c.drawn(std.mem.trim(u8, name, " "), line));
        }
        const expr = try g.node(c.arena, .@"or", refs.items, &.{});
        if (g.opOf(expr) == .ref) return expr; // one layer, or one repeated
        const n = try g.intern(c.arena, list);
        if (!c.has(n)) try c.rules.layers.append(c.arena, .{ .name = n, .expr = expr });
        assert(refs.items.len >= 2);
        return g.ref(c.arena, n);
    }

    fn drawn(c: *Ctx, name: []const u8, line: u32) Allocator.Error!NodeId {
        assert(line >= 1);
        const g = &c.rules.graph;
        const n = try g.intern(c.arena, name);
        if (!c.has(n)) {
            const gds = for (c.names) |x| {
                if (std.mem.eql(u8, x.name, name)) break x;
            } else null;
            const expr = if (gds) |x| try g.node(c.arena, .gds, &.{}, &.{
                .{ .key = .layer, .value = .{ .int = x.layer } },
                .{ .key = .datatype, .value = .{ .int = x.datatype } },
            }) else try g.node(c.arena, .named, &.{}, &.{
                .{ .key = .what, .value = .{ .name = n } },
            });
            if (gds == null) try c.report.add(.warning, .assumed, line, "layer '{s}' has no GDS " ++
                "number (give layer_names): a named placeholder", .{name});
            try c.rules.layers.append(c.arena, .{ .name = n, .expr = expr });
        }
        return g.ref(c.arena, n);
    }

    fn has(c: *const Ctx, n: ir.Name) bool {
        for (c.rules.layers.items) |l| if (l.name == n) return true;
        return false;
    }
};

test "rows become checks; derivations and commented rules are rows" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const text = "RuleNo\tRuleType\tDesc\tType\tLayers\tValue\tRel\tLayers2\tExtra\t" ++
        "DerLayerName\n" ++
        "Well\tcom\t\t\t\tWell Rules\t\t\t\t\n" ++
        "Well.1\tsaveDerived\tno overlap\tgeomAnd\tnwell\t\t\tpwell\t\t\n" ++
        "Well.2\tdrc\tmin spacing\tsep\t\"nwell,pwell\"\t0.225\t<\t\t\t\n" ++
        "Well.3\tcom\tmin spacing\tsep\t\"nwell,pwell\"\t0.135\t<\t\tsameNet\t\n" ++
        "Poly.4\tdrc\tmin enclosure of\tenc\tactive\t0.07\t<\tpoly\t\t\n" ++
        "Metal1.4\tdrc\tmin area\tarea\tmetal1\t0.00845\t<\n";
    const names = [_]GdsName{.{ .name = "metal1", .layer = 11, .datatype = 0 }};
    var report: ir.Report = .init(arena);
    const r = try read(arena, text, &names, &report);
    const g = &r.graph;
    try std.testing.expectEqual(@as(usize, 3), r.checks.items.len);
    const sep = r.checks.items[0];
    const wells = g.opt(g.inputsOf(sep.expr)[0], .what).?.name;
    try std.testing.expectEqualStrings("nwell,pwell", g.str(wells));
    const enc = r.checks.items[1].expr;
    try std.testing.expectEqualStrings("poly", g.str(g.opt(g.inputsOf(enc)[0], .what).?.name));
    const area = g.opt(r.checks.items[2].expr, .value).?.area;
    try std.testing.expect(area.eql(Decimal.parse("0.00845").?));
    const m1 = for (r.layers.items) |l| {
        if (std.mem.eql(u8, g.str(l.name), "metal1")) break l;
    } else return error.TestUnexpectedResult;
    try std.testing.expectEqual(schema.Op.gds, g.opOf(m1.expr));
    var codes: [3]u32 = .{ 0, 0, 0 };
    for (report.entries.items) |e| switch (e.code) {
        .unsupported => codes[0] = e.line,
        .skipped => codes[1] = e.line,
        .assumed => codes[2] += 1,
        else => return error.TestUnexpectedResult,
    };
    try std.testing.expectEqual(@as(u32, 3), codes[0]);
    try std.testing.expectEqual(@as(u32, 5), codes[1]);
    try std.testing.expectEqual(@as(u32, 4), codes[2]); // nwell, pwell, active, poly
}
