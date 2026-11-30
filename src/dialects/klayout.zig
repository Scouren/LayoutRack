//! Canonical rules → a KLayout DRC deck (Ruby DSL): every layer composed
//! from its GDS inputs, every check in the form measured to flag what the
//! source tool flags, every option stated, never left to KLayout's default.
//!
//! Each node of the graph a written check needs becomes one variable
//! `l<node>`; a check becomes one or more `.output("<id>", "<id> : <message>")`
//! lines. Rules under a switch condition sit in `if` blocks on `$<switch>`
//! globals whose default is the source's. A rule this writer cannot say is a
//! comment and an `unsupported` row; one it says with a known error is a
//! `conservative` or `approximated` row.
//!
//! Cites: docs/dev/klayout-recipes.md (the recipe of every form written here,
//! measured against Magic); docs/dev/PLAN.md 4.2 (options), 6 "KLayout";
//! docs/verification.md 1, 6, 7; KLayout DRC reference
//! (klayout.de/doc/about/drc_ref_layer.html).
//!
//! Contents:
//! - `pub const caps: Caps`
//! - `pub fn write(arena: Allocator, rules: *const ir.Rules, opts: write_mod.Options,
//!   w: *std.Io.Writer, report: *ir.Report) write_mod.Error!void`

const std = @import("std");
const ir = @import("../core/ir.zig");
const schema = @import("../core/schema.zig");
const decimal = @import("../core/decimal.zig");
const caps_mod = @import("../caps.zig");
const write_mod = @import("../write.zig");
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const assert = std.debug.assert;
const NodeId = ir.NodeId;
const Op = schema.Op;
const Key = schema.Key;
const Error = write_mod.Error;

/// What this writer writes, and why it leaves out the rest.
pub const caps: caps_mod.Caps = .{
    .write = .{
        .checks = &.{
            .width,     .space,   .enclose, .extend,  .edge_rule, .area, .angle, .max_width,
            .rect_only, .overlap, .antenna, .density,
        },
        .ops = &.{
            .ref,    .gds,      .gds_any, .extent,   .empty,     .@"and",      .@"or",
            .not,    .xor,      .size,    .holes,    .with_area, .interacting, .grow_min,
            .bridge, .boundary, .edges,   .extended,
        },
        .options = &.{
            .value,        .metric,     .angled,          .cmp,              .shielded,
            .corner_touch, .acute,      .touching_ok,     .touching_illegal, .surround_ok,
            .corner_ok,    .absence_ok, .absence_illegal, .directional,      .bend_illegal,
            .horizon,      .wide_width, .ok_types,        .corner_types,     .corner_distance,
            .four_way,     .plane,      .dx,              .dy,               .corner,
            .negate,       .grid,       .unit,            .spacing,          .inward,
            .outward,      .at_start,   .at_end,          .exact,            .diode,
            .diode_credit, .window,     .step,            .rect_filter,
        },
        .stages = &.{ .drc, .antenna, .density },
    },
    .reasons = &.{
        .{ .construct = "squares_grid", .why = "KLayout has no operation that cuts contact " ++
            "arrays; the cuts a tool generates itself are not in the layout it checks" },
        .{ .construct = "unsupported", .why = "the source step has no canonical form" },
        .{ .construct = "overlap", .why = "exact_overlap needs a per-cell-instance Ruby " ++
            "template (klayout-recipes.md exact_overlap), not written yet" },
        .{ .construct = "off_grid", .why = "not measured on any PDK yet (klayout-recipes.md)" },
        .{ .construct = "overhang", .why = "Magic's overhang is an edge rule against the " ++
            "empty space of a plane, which the canonical rule does not carry" },
        .{ .construct = "exact_width", .why = "not measured on any PDK yet" },
        .{ .construct = "bend_ok", .why = "not measured on any PDK yet" },
    },
};

/// The deck for `rules` on `w`: header, then the unconditional rules, then
/// one `if` block per distinct switch condition, in the order first met.
pub fn write(
    arena: Allocator,
    rules: *const ir.Rules,
    opts: write_mod.Options,
    w: *Writer,
    report: *ir.Report,
) Error!void {
    var c = try Ctx.init(arena, rules, report, w);
    var groups: std.ArrayList([]const ir.Cond) = .empty;
    try groups.append(arena, &.{});
    for (rules.checks.items) |chk| {
        if (!wanted(opts, chk)) continue;
        for (groups.items) |gc| {
            if (condEql(gc, chk.condition)) break;
        } else try groups.append(arena, chk.condition);
    }
    try c.header(groups.items, opts);
    for (groups.items, 0..) |gc, gi| {
        c.group = @intCast(gi);
        if (gi > 0) try c.condition(gc);
        for (rules.checks.items) |chk| {
            if (!wanted(opts, chk) or !condEql(gc, chk.condition)) continue;
            try c.check(chk);
        }
        if (gi > 0) try w.writeAll("end\n");
    }
    for (rules.graph.ops.items) |op| if (op == .grow_min or op == .bridge) {
        try w.writeAll("\n$lr_not_rect && RBA::Logger::warn(\"LayoutRack: grow_min/bridge met " ++
            "#{$lr_not_rect} shape(s) that are not rectangles; see the translation report\")\n");
        break;
    };
    assert(groups.items.len >= 1);
}

// ---- private ----

/// Why a node or check is not written: the construct and the reason.
const Why = struct { construct: []const u8, reason: []const u8 };

const Memo = union(enum) { todo, ok, no: Why };

/// How two type-list layers relate, by the layers they are unions of.
const Relation = enum { same, a_in_b, b_in_a, disjoint, partial };

/// Magic's tile operations for the deck (`klayout_cif.rb`), written once before the rules.
const cif_helpers = @embedFile("klayout_cif.rb");

const Ctx = struct {
    arena: Allocator,
    rules: *const ir.Rules,
    g: *const ir.Graph,
    report: *ir.Report,
    w: *Writer,
    /// Expression by layer name.
    layer_expr: std.AutoHashMapUnmanaged(ir.Name, NodeId) = .empty,
    /// The first layer named after each expression, for comments.
    label: std.AutoHashMapUnmanaged(NodeId, ir.Name) = .empty,
    memo: []Memo,
    /// Per node: 0 not written, else the group it was written in plus one
    /// (1: before every `if`, so visible to all).
    written: []u32,
    group: u32 = 0,
    /// Numbers the temporaries of checks.
    temp: u32 = 0,
    /// The `connect` statements of the rule set are written (the first antenna check does it).
    connected: bool = false,
    /// The id of the check being written, for rows about its layers.
    rule: []const u8 = "",

    fn init(arena: Allocator, rules: *const ir.Rules, report: *ir.Report, w: *Writer) !Ctx {
        const n = rules.graph.ops.items.len;
        var c: Ctx = .{
            .arena = arena,
            .rules = rules,
            .g = &rules.graph,
            .report = report,
            .w = w,
            .memo = try arena.alloc(Memo, n),
            .written = try arena.alloc(u32, n),
        };
        @memset(c.memo, .todo);
        @memset(c.written, 0);
        for (rules.layers.items) |l| {
            const got = try c.layer_expr.getOrPut(arena, l.name);
            if (!got.found_existing) got.value_ptr.* = l.expr;
            const lab = try c.label.getOrPut(arena, l.expr);
            if (!lab.found_existing) lab.value_ptr.* = l.name;
        }
        assert(c.layer_expr.count() <= rules.layers.items.len);
        return c;
    }

    fn header(c: *Ctx, groups: []const []const ir.Cond, opts: write_mod.Options) Error!void {
        try c.w.writeAll(
            \\# KLayout DRC deck written by LayoutRack from canonical rules.
            \\#   klayout -b -r THIS.drc -rd input=LAYOUT.gds [-rd top_cell=TOP]
            \\#     [-rd report=OUT.lyrdb] [-rd <switch>=<value>]
            \\# Every check states its options (metric, shielding, ...): none is left to
            \\# KLayout's defaults. Rules that could not be written are comments marked
            \\# "unsupported"; the translation report says why.
            \\
        );
        var seen: std.ArrayList(ir.Name) = .empty;
        for (groups) |gc| for (gc) |cond| {
            if (std.mem.indexOfScalar(ir.Name, seen.items, cond.name) != null) continue;
            try seen.append(c.arena, cond.name);
            try c.switchDefault(cond.name, opts);
        };
        try c.w.writeAll(
            \\$top_cell ? source($input, $top_cell) : source($input)
            \\report("LayoutRack translation", $report || "layoutrack.lyrdb")
            \\deep
            \\
        );
        assert(groups.len > 0);
        for (c.g.ops.items) |op| if (op == .grow_min or op == .bridge or op == .density) {
            try c.w.print("\n{s}\n", .{cif_helpers});
            break;
        };
    }

    /// `$name ||= "default"`, the default from `opts` when it names one.
    fn switchDefault(c: *Ctx, name: ir.Name, opts: write_mod.Options) Error!void {
        const g = c.g;
        assert(@backingInt(name) < g.names.count());
        const sw = for (c.rules.switches.items) |s| {
            if (s.name == name) break s;
        } else null;
        var value: []const u8 = if (sw) |s| g.str(s.default) else "";
        for (opts.switches) |o| if (std.mem.eql(u8, o.name, g.str(name))) {
            value = o.value;
        };
        const known = if (sw) |s| for (s.values) |v| {
            if (std.mem.eql(u8, g.str(v), value)) break true;
        } else false else false;
        if (!known) try write_mod.row(c.report, .warning, .assumed, "", "switch '{s}' " ++
            "written with default '{s}', which is not one of its values", .{ g.str(name), value });
        try c.w.print("${s} ||= {f}", .{ g.str(name), rubyStr(value) });
        if (sw) |s| {
            try c.w.writeAll("   # one of");
            for (s.values) |v| try c.w.print(" {f}", .{rubyStr(g.str(v))});
        }
        try c.w.writeByte('\n');
    }

    fn condition(c: *Ctx, conds: []const ir.Cond) Error!void {
        assert(conds.len > 0);
        try c.w.writeAll("\nif ");
        for (conds, 0..) |cond, i| {
            if (i > 0) try c.w.writeAll(" && ");
            try c.w.writeByte('[');
            for (cond.values, 0..) |v, j| try c.w.print(
                "{s}{f}",
                .{ if (j == 0) "" else ", ", rubyStr(c.g.str(v)) },
            );
            try c.w.print("].include?(${s})", .{c.g.str(cond.name)});
        }
        try c.w.writeByte('\n');
    }

    /// One rule: its layers, then its outputs; or a comment and a row.
    fn check(c: *Ctx, chk: ir.Check) Error!void {
        if (c.g.inputsOf(chk.expr).len == 0) {
            const op = c.g.opOf(chk.expr);
            return write_mod.row(c.report, .@"error", .invalid, chk.id, "'{t}' needs an " ++
                "input layer", .{op});
        }
        if (try c.checkWhy(chk)) |why| {
            try c.w.print("# {s}: unsupported: {s}: {s}\n", .{ chk.id, why.construct, why.reason });
            return write_mod.unsupported(c.report, chk.id, why.construct, "klayout", why.reason);
        }
        const g = c.g;
        const e = chk.expr;
        const ins = g.inputsOf(e);
        assert(ins.len >= 1);
        c.rule = chk.id;
        switch (g.opOf(e)) {
            .width, .space, .enclose, .extend, .edge_rule, .area => {
                if (g.opt(e, .cmp) == null) try c.assumed("cmp", "`<` (KLayout's only form)");
            },
            else => {},
        }
        for (ins) |i| try c.need(i, 0);
        for ([_]Key{ .corner_ok, .ok_types, .corner_types, .diode }) |k| {
            if (c.optLayer(e, k)) |l| try c.need(l, 0);
        }
        try c.tileRows(chk);
        switch (g.opOf(e)) {
            .width => try c.width(chk),
            .space => if (ins.len == 1) try c.space1(chk) else try c.space2(chk),
            .enclose => try c.enclose(chk),
            .extend => try c.out(chk, "(({f}.edges & {f}.edges).extended_in({f}) - ({f} | {f}))", .{
                c.lv(ins[0]), c.lv(ins[1]), c.len(e, .value), c.lv(ins[0]), c.lv(ins[1]),
            }),
            .edge_rule => try c.edgeRule(chk),
            .area => try c.areaCheck(chk),
            .angle => try c.out(chk, "{f}.edges.without_angle(0).without_angle(90){s}", .{
                c.lv(ins[0]),
                if (g.opt(e, .value).?.int == 45) ".without_angle(45).without_angle(-45)" else "",
            }),
            .max_width => try c.maxWidth(chk),
            .antenna => try c.antenna(chk),
            .density => try c.density(chk),
            .overlap => try c.out(chk, "{f}.overlap({f}, {f}, {s}, {s})", .{
                c.lv(ins[0]), c.lv(ins[1]), c.len(e, .value), try c.metric(chk), try c.shield(chk),
            }),
            .rect_only => try c.out(chk, "{f}.corners(1.0 .. 180.0)", .{c.lv(ins[0])}),
            else => unreachable, // checkWhy refused it
        }
    }

    /// The rows for the layers of `chk` that Magic builds with tile algorithms (grow-min,
    /// bridge) or from a cell's abutment box, which a flat KLayout run cannot say exactly.
    fn tileRows(c: *Ctx, chk: ir.Check) Error!void {
        assert(c.g.inputsOf(chk.expr).len >= 1);
        const rows = [_]struct { op: Op, code: schema.Code, sev: schema.Severity, why: []const u8 }{
            .{ .op = .grow_min, .code = .approximated, .sev = .warning, .why = "grow-min is " ++
                "written as Magic's tile arithmetic: measured exact on rectangles and on shapes " ++
                "whose tiles are narrow or short but not both; where a tile is both, Magic " ++
                "grows toward its bordering tile, which is not written (a run-time warning " ++
                "counts the shapes that are not rectangles)" },
            .{ .op = .bridge, .code = .approximated, .sev = .warning, .why = "bridge is " ++
                "written as Magic's corner-to-corner fill on its tile plane: measured exact " ++
                "for boxes apart and L-shaped neighbours; for tiles that overlap at a corner it " ++
                "agrees for bridge widths up to 380 nm and not at 600 nm (not understood)" },
            .{
                .op = .boundary,
                .code = .permissive,
                .sev = .@"error",
                .why = "the abutment box is each cell's own: written as the boxes of every " ++
                    "cell in the flat layout, so a shape in a cell with no box is not flagged " ++
                    "when a cell above it has one",
            },
        };
        for (rows) |r| {
            for (c.g.inputsOf(chk.expr)) |i| if (c.hasOp(c.resolve(i), r.op, 0)) {
                try write_mod.row(c.report, r.sev, r.code, chk.id, "{s}", .{r.why});
                break;
            };
        }
    }

    /// Why `chk` cannot be written, or null: its form, then its layers.
    fn checkWhy(c: *Ctx, chk: ir.Check) Error!?Why {
        const g = c.g;
        const e = chk.expr;
        if (try c.formWhy(e)) |why| return why;
        for (g.inputsOf(e)) |i| if (try c.nodeWhy(i, 0)) |why| return why;
        for ([_]Key{ .corner_ok, .ok_types, .corner_types, .diode }) |k| {
            const v = g.opt(e, k) orelse continue;
            if (k == .corner_types and std.mem.eql(u8, g.str(v.name), "0")) continue;
            const l = c.layer_expr.get(v.name) orelse return .{
                .construct = @tagName(k),
                .reason = try c.arena.print("names no layer: '{s}'", .{g.str(v.name)}),
            };
            if (try c.nodeWhy(l, 0)) |why| return why;
        }
        assert(schema.info(g.opOf(e)).check);
        return null;
    }

    /// Why this check's op and options have no measured KLayout form, or null.
    fn formWhy(c: *Ctx, e: NodeId) Error!?Why {
        const g = c.g;
        const op = g.opOf(e);
        const n = g.inputsOf(e).len;
        assert(n >= 1);
        const lt = if (g.opt(e, .cmp)) |v| std.mem.eql(u8, g.str(v.name), "lt") else true;
        const minimum = switch (op) {
            .width, .space, .enclose, .extend, .edge_rule, .area => true,
            else => false,
        };
        if (minimum and !lt) return .{ .construct = "cmp", .reason = "only `lt` (a value at the " ++
            "limit passes) is measured; KLayout's checks are `<`" };
        switch (op) {
            .width, .area, .rect_only, .antenna => {},
            .density => if (g.opt(e, .cmp) == null) return .{
                .construct = "density",
                .reason = "a density with no comparison",
            },
            .space => if (n == 2) return c.space2Why(e),
            .enclose => {},
            .extend => {
                if (flag(g, e, .overhang)) return reasonOf("overhang");
                if (flag(g, e, .exact_width)) return reasonOf("exact_width");
            },
            .edge_rule => if (!flag(g, e, .four_way)) return .{
                .construct = "edge_rule",
                .reason = "a two-way `edge` rule is not measured (klayout-recipes.md edge)",
            },
            .angle => {
                const v = g.opt(e, .value).?.int;
                if (v != 90 and v != 45) return .{
                    .construct = "angle",
                    .reason = "only 90 and 45 degrees are measured",
                };
            },
            .max_width => {
                if (flag(g, e, .bend_ok)) return reasonOf("bend_ok");
                if (!g.opt(e, .value).?.len.um.isZero()) return .{
                    .construct = "max_width",
                    .reason = "only width 0 (any material is an error) is measured",
                };
            },
            .overlap => if (n != 2 or flag(g, e, .exact)) return reasonOf("overlap"),
            .off_grid => return reasonOf(@tagName(op)),
            else => return .{ .construct = @tagName(op), .reason = "not a check written here" },
        }
        return null;
    }

    fn space2Why(c: *Ctx, e: NodeId) Error!?Why {
        const g = c.g;
        if (g.opt(e, .wide_width)) |ww| {
            if (!ww.len.plain() or ww.len.um.shift(3).toInt() == null) return .{
                .construct = "wide_width",
                .reason = "the wide threshold is not a whole number of nm",
            };
            return null;
        }
        if (flag(g, e, .surround_ok) or g.opt(e, .corner_ok) != null) return null;
        // Every relation of the two lists is measured for both flags (klayout-recipes.md
        // "Two-set spacing").
        if (flag(g, e, .touching_ok) or flag(g, e, .touching_illegal)) return null;
        return .{ .construct = "space", .reason = "spacing between two type lists with no " ++
            "adjacency flag is not measured" };
    }

    /// Why node `id`'s layer cannot be written, or null. Made once per node.
    // tidy: allow-fn(recursion) depth bound: Graph.depth_max, asserted on entry
    fn nodeWhy(c: *Ctx, id: NodeId, depth: u32) Error!?Why {
        assert(depth < ir.Graph.depth_max);
        const k = @backingInt(id);
        switch (c.memo[k]) {
            .ok => return null,
            .no => |why| return why,
            .todo => {},
        }
        const g = c.g;
        const why: ?Why = switch (g.opOf(id)) {
            .ref => if (c.layer_expr.get(g.opt(id, .what).?.name)) |l|
                try c.nodeWhy(l, depth + 1)
            else
                .{ .construct = "ref", .reason = "names no layer" },
            .gds, .gds_any, .extent, .empty => null,
            .@"and", .@"or", .not, .xor, .holes, .interacting => blk: {
                for (g.inputsOf(id)) |i| if (try c.nodeWhy(i, depth + 1)) |y| break :blk y;
                break :blk null;
            },
            .edges, .extended, .grow_min, .bridge, .boundary => blk: {
                for (g.inputsOf(id)) |i| if (try c.nodeWhy(i, depth + 1)) |y| break :blk y;
                break :blk null;
            },
            .size => if (g.opt(id, .corner) != null and !wordIs(g, id, .corner, "square"))
                .{ .construct = "size", .reason = "only square corners are written" }
            else
                try c.nodeWhy(g.inputsOf(id)[0], depth + 1),
            .with_area => if (g.opt(id, .cmp) != null and !wordIs(g, id, .cmp, "lt"))
                .{ .construct = "with_area", .reason = "only `lt` is written" }
            else
                try c.nodeWhy(g.inputsOf(id)[0], depth + 1),
            .unsupported => .{
                .construct = g.str(g.opt(id, .what).?.name),
                .reason = "a layer it needs uses a source step with no canonical form",
            },
            else => |op| reasonOf(@tagName(op)) orelse .{
                .construct = @tagName(op),
                .reason = "not written to KLayout yet",
            },
        };
        c.memo[k] = if (why) |y| .{ .no = y } else .ok;
        return why;
    }

    /// Writes the definition of `id`'s layer and of every layer it uses,
    /// once per group. Asserts `nodeWhy(id)` is null.
    // tidy: allow-fn(recursion) depth bound: Graph.depth_max, asserted on entry
    fn need(c: *Ctx, at: NodeId, depth: u32) Error!void {
        assert(depth < ir.Graph.depth_max);
        const id = c.resolve(at);
        const k = @backingInt(id);
        assert(c.memo[k] == .ok);
        if (c.written[k] == 1 or c.written[k] == c.group + 1) return;
        for (c.g.inputsOf(id)) |i| try c.need(i, depth + 1);
        try c.w.print("{f} ||= ", .{c.lv(id)});
        try c.define(id);
        if (c.label.get(id)) |name| try c.w.print("   # {s}", .{c.g.str(name)});
        try c.w.writeByte('\n');
        c.written[k] = c.group + 1;
    }

    fn define(c: *Ctx, id: NodeId) Error!void {
        const g = c.g;
        const ins = g.inputsOf(id);
        const w = c.w;
        assert(ins.len <= 1 or g.opOf(id) != .holes);
        switch (g.opOf(id)) {
            .gds => try w.print("polygons({d}, {d})", .{
                g.opt(id, .layer).?.int, g.opt(id, .datatype).?.int,
            }),
            .gds_any => try w.print("polygons({d})", .{g.opt(id, .layer).?.int}),
            .extent => try w.writeAll("extent"),
            .empty => try w.writeAll("polygon_layer"),
            .@"and", .@"or" => for (ins, 0..) |i, n| {
                const sep = if (g.opOf(id) == .@"and") " & " else " | ";
                try w.print("{s}{f}", .{ if (n == 0) "" else sep, c.lv(i) });
            },
            .not => try w.print("{f} - {f}", .{ c.lv(ins[0]), c.lv(ins[1]) }),
            .xor => try w.print("{f} ^ {f}", .{ c.lv(ins[0]), c.lv(ins[1]) }),
            .size => {
                if (g.opt(id, .corner) == null) try c.assumed("corner", "square");
                try w.print("{f}.sized({f}, {f}, square_limit)", .{
                    c.lv(ins[0]), try c.lenOrZero(id, .dx), try c.lenOrZero(id, .dy),
                });
            },
            .holes => try w.print("{f}.holes", .{c.lv(ins[0])}),
            .edges => try w.print("{f}.edges", .{c.lv(ins[0])}),
            .extended => try w.print("{f}.extended({f}, {f}, {f}, {f})", .{
                c.lv(ins[0]),             c.lenUnset(id, .at_start), c.lenUnset(id, .at_end),
                c.lenUnset(id, .outward), c.lenUnset(id, .inward),
            }),
            .grow_min => try w.print("lr_grow_min({f}, {f}, {f}, {f})", .{
                c.lv(ins[0]), c.len(id, .value), c.lenUnset(id, .grid), c.len(id, .unit),
            }),
            .bridge => try w.print("lr_bridge({f}, {f}, {f}, {f}, {f})", .{
                c.lv(ins[0]),          c.len(id, .spacing), c.len(id, .value),
                c.lenUnset(id, .grid), c.len(id, .unit),
            }),
            .boundary => try w.print("{f}.extents", .{c.lv(ins[0])}),
            .with_area => {
                if (g.opt(id, .cmp) == null) try c.assumed("cmp", "`<`");
                try w.print("{f}.with_area(nil, {f})", .{
                    c.lv(ins[0]), area(g.opt(id, .value).?.area),
                });
            },
            .interacting => {
                // KLayout's `interacting` also takes a lone corner point; the
                // canonical one takes shared area or a shared edge (measured).
                const a = c.lv(ins[0]);
                const sel = "({f}.overlapping({f}) | {f}.interacting({f}.edges & {f}.edges))";
                if (flag(g, id, .negate)) try w.print("{f} - ", .{a});
                // Edges select against polygons directly (`overlapping` needs the same kind).
                if (c.isEdges(ins[0], 0)) {
                    try w.print("{f}.interacting({f})", .{ a, c.lv(ins[1]) });
                } else try w.print(sel, .{ a, c.lv(ins[1]), a, a, c.lv(ins[1]) });
            },
            else => unreachable, // nodeWhy refused it
        }
    }

    fn width(c: *Ctx, chk: ir.Check) Error!void {
        const g = c.g;
        const e = chk.expr;
        const acute_ignored = wordIs(g, e, .acute, "ignored");
        try c.out(chk, "{f}.width({f}, {s}, angle_limit({s}), {s}{s})", .{
            c.lv(g.inputsOf(e)[0]),            c.len(e, .value),  try c.metric(chk),
            if (acute_ignored) "45" else "90", try c.shield(chk), c.corners(e),
        });
        try c.axisRow(chk, .conservative, " and on tips sharper than 45 degrees");
    }

    fn space1(c: *Ctx, chk: ir.Check) Error!void {
        const in = c.g.inputsOf(chk.expr)[0];
        // An edge layer takes the metric alone: KLayout refuses shielding and corner words there.
        if (c.isEdges(in, 0)) try c.out(chk, "{f}.space({f}, {s})", .{
            c.lv(in), c.len(chk.expr, .value), try c.metric(chk),
        }) else try c.selfSpace(chk, c.lv(in));
        try c.axisRow(chk, .conservative, "");
    }

    /// Spacing within one layer. An unshielded source (Magic) flags the corner pairs
    /// of two shapes but not the corners of one shape's two notches that face across
    /// its own material, and flags parallel edges through another shape: the
    /// shielded Euclidean check together with the projection check without shield
    /// (klayout-recipes.md "Two-set spacing", z.diag).
    fn selfSpace(c: *Ctx, chk: ir.Check, x: Var) Error!void {
        const e = chk.expr;
        const d = c.len(e, .value);
        const m = try c.metric(chk);
        const s = try c.shield(chk);
        const k = c.corners(e);
        if (std.mem.eql(u8, m, "euclidian") and std.mem.eql(u8, s, "transparent")) {
            try c.out(chk, "{f}.space({f}, euclidian, shielded{s})", .{ x, d, k });
            try c.out(chk, "{f}.space({f}, projection, transparent{s})", .{ x, d, k });
        } else try c.out(chk, "{f}.space({f}, {s}, {s}{s})", .{ x, d, m, s, k });
    }

    /// Spacing between two type lists (klayout-recipes.md spacing, widespacing).
    fn space2(c: *Ctx, chk: ir.Check) Error!void {
        const g = c.g;
        const e = chk.expr;
        const a = c.lv(g.inputsOf(e)[0]);
        const b = c.lv(g.inputsOf(e)[1]);
        const d = c.len(e, .value);
        const m = try c.metric(chk);
        const s = try c.shield(chk);
        const t = c.nextTemp();
        assert(g.inputsOf(e).len == 2);
        if (g.opt(e, .wide_width)) |ww| {
            // Opening by floor(w/2) nm keeps the parts at least w wide on a grid of 2 nm or more.
            const half_nm = @divFloor(ww.len.um.shift(3).toInt().?, 2);
            const h = fmtLen(.{ .um = decimal.Decimal.fromInt(half_nm).shift(-3) });
            const open = "t{d} = {f}.sized(-{f}, square_limit).sized({f}, square_limit) & {f}\n";
            try c.w.print(open, .{ t, a, h, h, a });
            try c.out(chk, "t{d}.separation({f} - t{d}, {f}, {s}, {s}, without_touching_edges)", .{
                t, b, t, d, m, s,
            });
        } else if (flag(g, e, .surround_ok)) {
            try c.w.print("t{d} = {f}.edges - {f}.edges.inside_part({f})\n", .{ t, a, a, b });
            try c.out(chk, "t{d}.separation({f}.edges, {f}, {s})", .{ t, b, d, m });
            try c.out(chk, "{f}.edges.inside_part({f}).start_segments({f}).interacting(t{d})" ++
                ".extended_out({f}) & {f}", .{ a, b, d, t, d, b });
        } else if (c.optLayer(e, .corner_ok)) |ok| {
            try c.out(chk, "{f}.separation({f}, {f}, {s}, {s}).not_interacting({f})", .{
                a, b, d, m, s, c.lv(ok),
            });
        } else if (flag(g, e, .touching_illegal)) {
            try c.touchingIllegal(chk, a, b);
        } else {
            try c.touchingOk(chk, a, b);
        }
        try c.axisRow(chk, .conservative, "");
    }

    /// `touching_ok` between two type lists (klayout-recipes.md "Two-set spacing").
    fn touchingOk(c: *Ctx, chk: ir.Check, a: Var, b: Var) Error!void {
        const ins = c.g.inputsOf(chk.expr);
        assert(ins.len == 2);
        try c.facing(chk, a, b, try c.relation(ins[0], ins[1]), true);
    }

    /// The facing check both flags share: one list, `space`; disjoint lists,
    /// `separation`; lists that hold one another, the separation of the outer
    /// edges of the inner list (those on the union's outline) from the union's
    /// outline, since an edge that faces material of the other list is no
    /// edge for Magic, and polygon `separation` would measure across it.
    fn facing(c: *Ctx, chk: ir.Check, a: Var, b: Var, rel: Relation, wte: bool) Error!void {
        const e = chk.expr;
        assert(rel == .same or a.id != b.id);
        if (rel == .same) return c.selfSpace(chk, a);
        const d = c.len(e, .value);
        const m = try c.metric(chk);
        const s = try c.shield(chk);
        const edge = "({f}.edges & {f}.edges).separation({f}.edges & {f}.edges, {f}, {s})";
        switch (rel) {
            .same => unreachable,
            .disjoint => if (wte) {
                try c.out(chk, "{f}.separation({f}, {f}, {s}, {s}, without_touching_edges)", .{
                    a, b, d, m, s,
                });
            } else try c.out(chk, "{f}.separation({f}, {f}, {s}, {s})", .{ a, b, d, m, s }),
            .a_in_b => try c.out(chk, edge, .{ a, b, b, b, d, m }),
            .b_in_a => try c.out(chk, edge, .{ b, a, a, a, d, m }),
            .partial => {
                const u = c.nextTemp();
                try c.w.print("t{d} = {f} | {f}\n", .{ u, a, b });
                const f = "({f}.edges & t{d}.edges).separation({f}.edges & t{d}.edges, {f}, {s})";
                try c.out(chk, f, .{ a, u, b, u, d, m });
            },
        }
    }

    /// `touching_illegal` (same recipe section): the `touching_ok` flags, plus the
    /// first list's material touching the second's other material: the edges they
    /// share, and their overlap where the lists are on different planes.
    fn touchingIllegal(c: *Ctx, chk: ir.Check, a: Var, b: Var) Error!void {
        const ins = c.g.inputsOf(chk.expr);
        assert(ins.len == 2);
        const rel = try c.relation(ins[0], ins[1]);
        try c.facing(chk, a, b, rel, false);
        switch (rel) {
            .same => {},
            .disjoint => {
                try c.out(chk, "{f} & {f}", .{ a, b });
                try c.out(chk, "{f}.edges & {f}.edges", .{ a, b });
            },
            .a_in_b => try c.out(chk, "{f}.edges & ({f} - {f}).edges", .{ a, b, a }),
            .b_in_a => try c.out(chk, "({f} - {f}).edges & {f}.edges", .{ a, b, b }),
            .partial => try c.out(chk, "({f} - {f}).edges & ({f} - {f}).edges", .{ a, b, b, a }),
        }
    }

    /// Enclosure of the first input by the second (klayout-recipes.md surround).
    fn enclose(c: *Ctx, chk: ir.Check) Error!void {
        const g = c.g;
        const e = chk.expr;
        const a = c.lv(g.inputsOf(e)[0]);
        const b = c.lv(g.inputsOf(e)[1]);
        const d = c.len(e, .value);
        assert(g.inputsOf(e).len == 2);
        if (flag(g, e, .directional)) {
            // Cut edges short of d that meet another such edge at a corner (the
            // recipe's `dir.corner` form: it needs no rectangular tiles).
            // Only cuts with outer material beyond them: the outer list may hold the
            // cut's own type (`*met1` holds mcon), and a lone cut is no error here.
            try c.out(chk, "{f}.interacting({f} - {f}).interacting({f}.enclosing({f}, {f}, " ++
                "projection).second_edges.width(angle_limit(100.0), 1.dbu).polygons(1.dbu))", .{
                a, b, a, b, a, d,
            });
            return c.axisRow(chk, .approximated, "");
        }
        try c.out(chk, "{f}.enclosing({f}, {f}, {s}, {s}{s})", .{
            b, a, d, try c.metric(chk), try c.shield(chk), try c.rectAllowed(e),
        });
        if (flag(g, e, .absence_illegal)) {
            try c.out(chk, "{f} - {f}", .{ a, b });
        } else if (!wordIs(g, e, .outside, "ignored")) {
            // A source that says the inner shape outside the outer one is ignored (KLayout's
            // own `enclosing`) gets no such line; Magic's surround flags it.
            try c.out(chk, "{f}.interacting({f}) - {f}", .{ a, b, b });
        }
        try c.axisRow(chk, .conservative, "");
    }

    /// `antenna_check` (docs/verification.md 19): the metal of the nets whose metal area over gate
    /// area is above `value`, with the rule set's connections stated first.
    fn antenna(c: *Ctx, chk: ir.Check) Error!void {
        const g = c.g;
        const e = chk.expr;
        const ins = g.inputsOf(e);
        assert(ins.len == 2);
        try c.connectStatements();
        const ratio = g.opt(e, .value).?.int;
        const diode = c.optLayer(e, .diode) orelse {
            return c.out(chk, "antenna_check({f}, {f}, {d})", .{
                c.lv(ins[0]), c.lv(ins[1]), ratio,
            });
        };
        const credit = g.opt(e, .diode_credit) orelse {
            try c.assumed("diode_credit", "0");
            return c.out(chk, "antenna_check({f}, {f}, {d})", .{
                c.lv(ins[0]), c.lv(ins[1]), ratio,
            });
        };
        try c.out(chk, "antenna_check({f}, {f}, {d}, [{f}, {d}])", .{
            c.lv(ins[0]), c.lv(ins[1]), ratio, c.lv(diode), credit.int,
        });
    }

    /// `lr_density` (klayout_cif.rb): the windows whose density compares to `value` as `cmp` says.
    /// KLayout's range is closed at both ends and compared with a tolerance, so a strict bound
    /// moves by 1e-6 (1e-12 still flags a window of exactly the bound; densities differ by 1e-4).
    fn density(c: *Ctx, chk: ir.Check) Error!void {
        const g = c.g;
        const e = chk.expr;
        assert(g.inputsOf(e).len == 1);
        const v = g.opt(e, .value).?.int;
        const whole: u64 = @intCast(@divTrunc(v, 10000));
        const part: u64 = @intCast(@mod(v, 10000));
        const cmp = g.str(g.opt(e, .cmp).?.name);
        const lo: []const u8 = if (std.mem.eql(u8, cmp, "lt") or std.mem.eql(u8, cmp, "le"))
            "0.0"
        else
            try c.arena.print("{d}.{d:0>4}{s}", .{
                whole,                                             part,
                if (std.mem.eql(u8, cmp, "gt")) " + 1e-6" else "",
            });
        const hi: []const u8 = if (std.mem.eql(u8, cmp, "gt") or std.mem.eql(u8, cmp, "ge"))
            "1.0"
        else
            try c.arena.print("{d}.{d:0>4}{s}", .{
                whole,                                             part,
                if (std.mem.eql(u8, cmp, "lt")) " - 1e-6" else "",
            });
        try c.out(chk, "lr_density({f}, {f}, {f}, {s}, {s})", .{
            c.lv(g.inputsOf(e)[0]), c.len(e, .window), c.len(e, .step), lo, hi,
        });
    }

    /// `connect` for every hard connection (through its via when it has one), once.
    fn connectStatements(c: *Ctx) Error!void {
        assert(c.rules.layers.items.len >= c.layer_expr.count());
        if (c.connected) return;
        c.connected = true;
        for (c.rules.connects.items) |k| {
            if (k.kind != .hard) continue;
            const la = c.layer_expr.get(k.a) orelse continue;
            const lb = c.layer_expr.get(k.b) orelse continue;
            if (try c.nodeWhy(la, 0) != null or try c.nodeWhy(lb, 0) != null) continue;
            try c.need(la, 0);
            try c.need(lb, 0);
            const via = k.via orelse {
                try c.w.print("connect({f}, {f})\n", .{ c.lv(la), c.lv(lb) });
                continue;
            };
            const lv_ = c.layer_expr.get(via) orelse continue;
            if (try c.nodeWhy(lv_, 0) != null) continue;
            try c.need(lv_, 0);
            try c.w.print("connect({f}, {f})\nconnect({f}, {f})\n", .{
                c.lv(la), c.lv(lv_), c.lv(lv_), c.lv(lb),
            });
        }
    }

    /// `edge4way` (klayout-recipes.md edge4way): the area `value` deep on
    /// the second input's side of their shared edges may hold only
    /// `ok_types`; with corner types, `corner_distance` past each end of
    /// the first input's edges against them.
    fn edgeRule(c: *Ctx, chk: ir.Check) Error!void {
        const g = c.g;
        const e = chk.expr;
        const t1 = c.lv(g.inputsOf(e)[0]);
        const t2 = c.lv(g.inputsOf(e)[1]);
        const bad = c.nextTemp();
        assert(flag(g, e, .four_way));
        if (g.opt(e, .ok_types) == null) try c.assumed("ok_types", "none (all material errs)");
        // The complement of ok_types; `~(x)` lists are `extent - x` already.
        if (c.optLayer(e, .ok_types)) |ok| {
            const ok_expr = c.resolve(ok);
            if (g.opOf(ok_expr) == .not and g.opOf(g.inputsOf(ok_expr)[0]) == .extent) {
                try c.w.print("t{d} = {f}\n", .{ bad, c.lv(g.inputsOf(ok_expr)[1]) });
            } else try c.w.print("t{d} = extent - {f}\n", .{ bad, c.lv(ok) });
        } else try c.w.print("t{d} = extent\n", .{bad});
        const d = c.len(e, .value);
        try c.out(chk, "({f}.edges & {f}.edges).extended_in({f}) & t{d}", .{ t2, t1, d, bad });
        const corner = c.optLayer(e, .corner_types);
        if (corner != null and g.opt(e, .corner_distance) == null) {
            try c.assumed("corner_distance", "0 (no corner extension)");
        }
        const cd = (g.opt(e, .corner_distance) orelse return c.axisRow(chk, .approximated, "")).len;
        if (corner == null or cd.um.isZero()) return c.axisRow(chk, .approximated, "");
        if (c.resolve(corner.?) == c.resolve(g.inputsOf(e)[1])) {
            // Corner types that are the far side itself (Magic's `overhang`): the
            // extension adds nothing measured (klayout-recipes.md overhang, ovh.*).
            try write_mod.row(c.report, .warning, .approximated, chk.id, "corner " ++
                "extension not written: its corner types are the far side, as in Magic's " ++
                "overhang, measured without it", .{});
            return c.axisRow(chk, .approximated, "");
        }
        const butt = c.nextTemp();
        try c.w.print("t{d} = {f}.edges & {f}.edges\n", .{ butt, t1, c.lv(corner.?) });
        try c.out(chk, "(t{d}.extended({f}, {f}, {f}, 0) - t{d}.extended_out({f})) & t{d}", .{
            butt, d, d, fmtLen(cd), butt, fmtLen(cd), bad,
        });
        if (try c.relation(corner.?, g.inputsOf(e)[0]) != .disjoint) {
            try write_mod.row(c.report, .warning, .approximated, chk.id, "corner " ++
                "extension written as for corner types across a butted edge (measured on " ++
                "psd.5b); here the corner types overlap the first types, which is not " ++
                "measured", .{});
        }
        try c.axisRow(chk, .approximated, "");
    }

    /// Area of each region, shapes touching at one corner kept apart
    /// (`Region#merged(true, 0)`, klayout-recipes.md area). An operand
    /// `interacting(L, X)` is checked as L's small regions that meet X, so
    /// the selection does not merge the corner-touching shapes first.
    fn areaCheck(c: *Ctx, chk: ir.Check) Error!void {
        const g = c.g;
        const e = chk.expr;
        const in0 = c.resolve(g.inputsOf(e)[0]);
        const v = area(g.opt(e, .value).?.area);
        const fmt = "DRC::DRCLayer::new(self, {f}.data.merged(true, 0)).raw.with_area(nil, {f})";
        if (g.opOf(in0) == .interacting and !flag(g, in0, .negate)) {
            const sel = g.inputsOf(in0);
            const t = c.nextTemp();
            try c.w.print("t{d} = " ++ fmt ++ "\n", .{ t, c.lv(sel[0]), v });
            return c.out(chk, "t{d}.overlapping({f}) | t{d}.interacting(t{d}.edges & {f}.edges)", .{
                t, c.lv(sel[1]), t, t, c.lv(sel[1]),
            });
        }
        try c.out(chk, fmt, .{ c.lv(in0), v });
    }

    fn maxWidth(c: *Ctx, chk: ir.Check) Error!void {
        const a = c.g.inputsOf(chk.expr)[0];
        try c.out(chk, "{f}", .{c.lv(a)});
        if (!c.hasOp(c.resolve(a), .holes, 0)) return;
        const why = "written as its layer, which fills holes by area; Magic's `close` was " ++
            "measured to fill none, so Magic never flags this rule and KLayout may " ++
            "(klayout-recipes.md met1.7)";
        try write_mod.row(c.report, .warning, .conservative, chk.id, "{s}", .{why});
    }

    /// `(<fmt>).output("<id>", "<id> : <message>")`.
    fn out(c: *Ctx, chk: ir.Check, comptime fmt: []const u8, args: anytype) Error!void {
        try c.w.writeByte('(');
        try c.w.print(fmt, args);
        const msg = try c.arena.print("{s} : {s}", .{ chk.id, chk.message });
        try c.w.print(").output({f}, {f})\n", .{ rubyStr(chk.id), rubyStr(msg) });
    }

    /// The metric keyword; unset is written `euclidian` with a row.
    fn metric(c: *Ctx, chk: ir.Check) Error![]const u8 {
        const v = c.g.opt(chk.expr, .metric) orelse {
            try write_mod.row(c.report, .warning, .assumed, chk.id, "metric unset: " ++
                "written euclidian", .{});
            return "euclidian";
        };
        const m = c.g.str(v.name);
        if (std.mem.eql(u8, m, "euclidean")) return "euclidian";
        return m; // square, projection: KLayout's own words
    }

    /// `transparent` for an unshielded source; unset is written `shielded` with a row.
    fn shield(c: *Ctx, chk: ir.Check) Error![]const u8 {
        const v = c.g.opt(chk.expr, .shielded) orelse {
            try write_mod.row(c.report, .warning, .assumed, chk.id, "shielding unset: " ++
                "written shielded", .{});
            return "shielded";
        };
        return if (v.flag) "shielded" else "transparent";
    }

    fn corners(c: *Ctx, e: NodeId) []const u8 {
        return if (wordIs(c.g, e, .corner_touch, "ignored")) ", without_touching_corners" else "";
    }

    /// The row for a source that measures along x and y (`angled = axis`).
    fn axisRow(
        c: *Ctx,
        chk: ir.Check,
        code: schema.Code,
        comptime more: []const u8,
    ) Error!void {
        if (!wordIs(c.g, chk.expr, .angled, "axis")) return;
        const why = if (code == .conservative)
            "KLayout measures normal to the edges, so it flags more on 45-degree geometry" ++ more
        else
            "this form was not measured on 45-degree geometry";
        try write_mod.row(c.report, .warning, code, chk.id, "the source measures along " ++
            "x and y (angled = axis); {s}", .{why});
    }

    /// `rect_filter` as KLayout's `, one_side_allowed`...: the sides on which a check may fail.
    fn rectAllowed(c: *Ctx, e: NodeId) Allocator.Error![]const u8 {
        const v = c.g.opt(e, .rect_filter) orelse return "";
        var buf: std.ArrayList(u8) = .empty;
        var it = std.mem.tokenizeScalar(u8, c.g.str(v.name), ' ');
        while (it.next()) |tok| try buf.print(c.arena, ", {s}_allowed", .{tok});
        return buf.items;
    }

    /// The expression a layer-name option names, or null.
    fn optLayer(c: *Ctx, e: NodeId, k: Key) ?NodeId {
        const v = c.g.opt(e, k) orelse return null;
        if (std.mem.eql(u8, c.g.str(v.name), "0")) return null;
        return c.layer_expr.get(v.name);
    }

    fn resolve(c: *Ctx, at: NodeId) NodeId {
        var id = at;
        var n: u32 = 0;
        while (c.g.opOf(id) == .ref) : (n += 1) {
            assert(n < ir.Graph.depth_max);
            id = c.layer_expr.get(c.g.opt(id, .what).?.name).?;
        }
        return id;
    }

    /// Is `id` a layer of edges, not polygons?
    // tidy: allow-fn(recursion) depth bound: Graph.depth_max, asserted on entry
    fn isEdges(c: *Ctx, id: NodeId, depth: u32) bool {
        assert(depth < ir.Graph.depth_max);
        const r = c.resolve(id);
        return switch (c.g.opOf(r)) {
            .edges, .extended, .edge_filter, .inside_part, .outside_part => true,
            .coincident, .first, .second => true,
            .@"and", .@"or", .not, .xor, .interacting, .inside, .outside, .covering => {
                return c.isEdges(c.g.inputsOf(r)[0], depth + 1);
            },
            else => false,
        };
    }

    /// Does `id`'s tree contain `op`?
    // tidy: allow-fn(recursion) depth bound: Graph.depth_max, asserted on entry
    fn hasOp(c: *Ctx, id: NodeId, op: Op, depth: u32) bool {
        assert(depth < ir.Graph.depth_max);
        if (c.g.opOf(id) == op) return true;
        for (c.g.inputsOf(id)) |i| if (c.hasOp(c.resolve(i), op, depth + 1)) return true;
        return false;
    }

    /// How the layers `a` and `b`, each a union of named layers, relate.
    fn relation(c: *Ctx, a: NodeId, b: NodeId) Error!Relation {
        if (c.resolve(a) == c.resolve(b)) return .same;
        var la: std.ArrayList(NodeId) = .empty;
        var lb: std.ArrayList(NodeId) = .empty;
        try c.leaves(a, &la, 0);
        try c.leaves(b, &lb, 0);
        const a_in_b = subset(la.items, lb.items);
        const b_in_a = subset(lb.items, la.items);
        if (a_in_b and b_in_a) return .same;
        if (a_in_b) return .a_in_b;
        if (b_in_a) return .b_in_a;
        for (la.items) |x| if (std.mem.indexOfScalar(NodeId, lb.items, x) != null) return .partial;
        return .disjoint;
    }

    /// The layers a union of named layers is made of, through references
    /// and nested unions.
    // tidy: allow-fn(recursion) depth bound: Graph.depth_max, asserted on entry
    fn leaves(c: *Ctx, at: NodeId, acc: *std.ArrayList(NodeId), depth: u32) Error!void {
        assert(depth < ir.Graph.depth_max);
        const id = c.resolve(at);
        if (c.g.opOf(id) == .@"or" and c.g.opOf(c.g.inputsOf(id)[0]) == .ref) {
            for (c.g.inputsOf(id)) |i| try c.leaves(i, acc, depth + 1);
            return;
        }
        if (std.mem.indexOfScalar(NodeId, acc.items, id) == null) try acc.append(c.arena, id);
    }

    fn lv(c: *Ctx, id: NodeId) Var {
        return .{ .id = c.resolve(id) };
    }

    fn len(c: *Ctx, e: NodeId, k: Key) LenFmt {
        return fmtLen(c.g.opt(e, k).?.len);
    }

    /// `warning[assumed]` for the check being written: option `key` is unset, `meaning` written.
    fn assumed(c: *Ctx, key: []const u8, meaning: []const u8) Error!void {
        try write_mod.row(c.report, .warning, .assumed, c.rule, "option '{s}' unset: " ++
            "written as {s}", .{ key, meaning });
    }

    /// An optional length that means "none" when unset: 0.
    fn lenUnset(c: *Ctx, e: NodeId, k: Key) LenFmt {
        const v = c.g.opt(e, k) orelse return fmtLen(.{ .um = decimal.Decimal.fromInt(0) });
        return fmtLen(v.len);
    }

    /// An optional length: unset is 0, with a row.
    fn lenOrZero(c: *Ctx, e: NodeId, k: Key) Error!LenFmt {
        const v = c.g.opt(e, k) orelse {
            try c.assumed(@tagName(k), "0");
            return fmtLen(.{ .um = decimal.Decimal.fromInt(0) });
        };
        return fmtLen(v.len);
    }

    fn nextTemp(c: *Ctx) u32 {
        c.temp += 1;
        return c.temp;
    }
};

/// A layer's variable, `l<node>`.
const Var = struct {
    id: NodeId,
    pub fn format(x: Var, w: *Writer) Writer.Error!void {
        try w.print("l{d}", .{@backingInt(x.id)});
    }
};

/// A length in µm, a database-unit term as `+ N.dbu`. Always with a point:
/// KLayout reads a bare integer as database units.
const LenFmt = struct {
    l: decimal.Length,
    pub fn format(x: LenFmt, w: *Writer) Writer.Error!void {
        try floatFormat(x.l.um, w);
        if (x.l.plain()) return;
        try w.writeAll(if (x.l.dbu.coef > 0) " + " else " - ");
        try (if (x.l.dbu.coef > 0) x.l.dbu else x.l.dbu.negate()).format(w);
        try w.writeAll(".dbu");
    }
};

const AreaFmt = struct {
    a: decimal.Decimal,
    pub fn format(x: AreaFmt, w: *Writer) Writer.Error!void {
        try floatFormat(x.a, w);
    }
};

/// `d` as a Ruby float literal: `1.0`, never `1`.
fn floatFormat(d: decimal.Decimal, w: *Writer) Writer.Error!void {
    try d.format(w);
    if (d.exp >= 0) try w.writeAll(".0");
}

/// A Ruby double-quoted string literal: `\`, `"` and `#` escaped.
const RubyStr = struct {
    s: []const u8,
    pub fn format(x: RubyStr, w: *Writer) Writer.Error!void {
        try w.writeByte('"');
        for (x.s) |ch| switch (ch) {
            '\\', '"', '#' => try w.print("\\{c}", .{ch}),
            '\n' => try w.writeAll("\\n"),
            0...9, 11...31, 127 => try w.writeByte(' '),
            else => try w.writeByte(ch),
        };
        try w.writeByte('"');
    }
};

fn fmtLen(l: decimal.Length) LenFmt {
    return .{ .l = l };
}

fn area(a: decimal.Decimal) AreaFmt {
    return .{ .a = a };
}

fn rubyStr(s: []const u8) RubyStr {
    return .{ .s = s };
}

fn wanted(opts: write_mod.Options, chk: ir.Check) bool {
    const stages = opts.stages orelse return true;
    return std.mem.indexOfScalar(schema.Stage, stages, chk.stage) != null;
}

fn condEql(a: []const ir.Cond, b: []const ir.Cond) bool {
    if (a.len != b.len) return false;
    for (a, b) |x, y| {
        if (x.name != y.name or x.values.len != y.values.len) return false;
        for (x.values, y.values) |p, q| if (p != q) return false;
    }
    return true;
}

fn flag(g: *const ir.Graph, e: NodeId, k: Key) bool {
    const v = g.opt(e, k) orelse return false;
    return v.flag;
}

fn wordIs(g: *const ir.Graph, e: NodeId, k: Key, word: []const u8) bool {
    const v = g.opt(e, k) orelse return false;
    return std.mem.eql(u8, g.str(v.name), word);
}

fn reasonOf(construct: []const u8) ?Why {
    for (caps.reasons) |r| if (std.mem.eql(u8, r.construct, construct)) return .{
        .construct = r.construct,
        .reason = r.why,
    };
    return null;
}

fn subset(a: []const NodeId, b: []const NodeId) bool {
    for (a) |x| if (std.mem.indexOfScalar(NodeId, b, x) == null) return false;
    return true;
}

test "a width rule is written with every option stated" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var report: ir.Report = .init(arena);
    const rules_json = @import("../rules_json.zig");
    const doc =
        \\{"format":"layoutrack-rules","version":1,"dbu_nm":1,
        \\"layers":[{"name":"met1","expr":["gds",68,20],"purpose":"","aliases":[]}],
        \\"checks":[{"id":"met1.1","stage":"drc","message":"Metal1 width < %d (met1.1)",
        \\"expr":["width","met1",{"value":"0.14","cmp":"lt","metric":"euclidean",
        \\"angled":"axis","shielded":false,"corner_touch":"measured","acute":"ignored"}],
        \\"condition":[]}],"connects":[],"devices":[],"stack":null,"switches":[]}
    ;
    const rules = (try rules_json.parse(arena, doc, &report)).?;
    var out: Writer.Allocating = .init(arena);
    try write(arena, &rules, .{}, &out.writer, &report);
    const text = out.written();
    const want = "width(0.14, euclidian, angle_limit(45), transparent)).output(\"met1.1\"";
    try std.testing.expect(std.mem.indexOf(u8, text, want) != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "polygons(68, 20)") != null);
    try std.testing.expect(!report.hasErrors());
}

test "a check of every kind with its options unset is a line or a row, never a panic" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var rules: ir.Rules = .init(decimal.Decimal.fromInt(1));
    const g = &rules.graph;
    const m1 = try g.intern(arena, "met1");
    const gds = try g.node(arena, .gds, &.{}, &.{
        .{ .key = .layer, .value = .{ .int = 68 } },
        .{ .key = .datatype, .value = .{ .int = 20 } },
    });
    try rules.layers.append(arena, .{ .name = m1, .expr = gds });
    const ref = try g.ref(arena, m1);
    const len: decimal.Length = .{ .um = decimal.Decimal.parse("0.14").? };
    var n: u32 = 0;
    for (std.enums.values(Op)) |op| {
        const info = schema.info(op);
        if (!info.check) continue;
        const ins = [_]NodeId{ ref, ref };
        const v: ir.Opt = switch (info.value) {
            .area => .{ .key = .value, .value = .{ .area = decimal.Decimal.parse("0.083").? } },
            .int => .{ .key = .value, .value = .{ .int = 45 } },
            else => .{ .key = .value, .value = .{ .len = len } },
        };
        // Bare (not even a value), then with the value only; edge_rule also four-way.
        const four: ir.Opt = .{ .key = .four_way, .value = .{ .flag = true } };
        for ([_][]const ir.Opt{ &.{}, &.{v}, &.{ v, four } }) |opts| {
            const e = try g.node(arena, op, ins[0..info.inputs_min], opts);
            const id = try arena.print("k{d}", .{n});
            n += 1;
            try rules.checks.append(arena, .{ .id = id, .stage = .drc, .message = "", .expr = e });
        }
    }
    var report: ir.Report = .init(arena);
    var out: Writer.Allocating = .init(arena);
    try write_mod.write(arena, .klayout, &rules, .{}, &out.writer, &report);
    for (rules.checks.items) |k| {
        const said = for (report.entries.items) |e| {
            if (std.mem.indexOf(u8, e.rule, k.id) != null) break true;
        } else false;
        const quoted = try arena.print("\"{s}\"", .{k.id});
        const written = std.mem.indexOf(u8, out.written(), quoted) != null;
        try std.testing.expect(said or written);
    }
    assert(n >= 2);
}

test "two-set spacing is written in the measured form for each relation" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var report: ir.Report = .init(arena);
    const rules_json = @import("../rules_json.zig");
    const opts = "\"value\":\"0.1\",\"cmp\":\"lt\",\"metric\":\"euclidean\",\"shielded\":false";
    const doc = try arena.print(
        \\{{"format":"layoutrack-rules","version":1,"dbu_nm":1,
        \\"layers":[{{"name":"a","expr":["gds",1,0],"purpose":"","aliases":[]}},
        \\{{"name":"b","expr":["gds",2,0],"purpose":"","aliases":[]}},
        \\{{"name":"ab","expr":["or","a","b"],"purpose":"","aliases":[]}}],
        \\"checks":[
        \\{{"id":"in.ok","stage":"drc","message":"m","condition":[],
        \\ "expr":["space","a","ab",{{{[o]s},"touching_ok":true}}]}},
        \\{{"id":"in.ill","stage":"drc","message":"m","condition":[],
        \\ "expr":["space","a","ab",{{{[o]s},"touching_illegal":true}}]}},
        \\{{"id":"same.ill","stage":"drc","message":"m","condition":[],
        \\ "expr":["space","a","a",{{{[o]s},"touching_illegal":true}}]}}],
        \\"connects":[],"devices":[],"stack":null,"switches":[]}}
    , .{ .o = opts });
    const rules = (try rules_json.parse(arena, doc, &report)).?;
    var out: Writer.Allocating = .init(arena);
    try write_mod.write(arena, .klayout, &rules, .{}, &out.writer, &report);
    const text = out.written();
    try std.testing.expect(!report.hasErrors());
    // a inside a|b: separation of a from the union, no self-space of a.
    try std.testing.expect(std.mem.indexOf(u8, text, "separation(l") != null);
    const self_space = ".space(0.1, projection, transparent)).output(\"";
    try std.testing.expect(std.mem.indexOf(u8, text, self_space ++ "in.ok") == null);
    try std.testing.expect(std.mem.indexOf(u8, text, ".edges & (l") != null);
    // one list, either flag: the self-space.
    try std.testing.expect(std.mem.indexOf(u8, text, self_space ++ "same.ill") != null);
}

test "an unset cmp is written as less-than with an assumed row, a set one other than lt is not" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var report: ir.Report = .init(arena);
    const rules_json = @import("../rules_json.zig");
    const doc =
        \\{"format":"layoutrack-rules","version":1,"dbu_nm":1,
        \\"layers":[{"name":"met1","expr":["gds",68,20],"purpose":"","aliases":[]}],
        \\"checks":[
        \\{"id":"m1.w","stage":"drc","message":"m","condition":[],
        \\ "expr":["width","met1",{"value":"0.14"}]},
        \\{"id":"m1.x","stage":"drc","message":"m","condition":[],
        \\ "expr":["width","met1",{"value":"0.14","cmp":"le"}]}],
        \\"connects":[],"devices":[],"stack":null,"switches":[]}
    ;
    const rules = (try rules_json.parse(arena, doc, &report)).?;
    var out: Writer.Allocating = .init(arena);
    try write_mod.write(arena, .klayout, &rules, .{}, &out.writer, &report);
    var assumed_cmp = false;
    var unsupported_x = false;
    for (report.entries.items) |e| {
        if (std.mem.eql(u8, e.rule, "m1.w") and e.code == .assumed and
            std.mem.indexOf(u8, e.message, "cmp") != null) assumed_cmp = true;
        if (std.mem.eql(u8, e.rule, "m1.x") and e.code == .unsupported) unsupported_x = true;
        try std.testing.expect(std.mem.indexOf(u8, e.message, e.rule) == null or e.rule.len == 0);
    }
    try std.testing.expect(assumed_cmp and unsupported_x);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), ".output(\"m1.w\"") != null);
}
