//! What each dialect reads and writes: check kinds, layer operations,
//! options and stages, by dialect name, and why a dialect cannot write a
//! construct. Every name of Python's `layoutrack.DIALECTS` has a row; a
//! dialect with no reader or writer yet lists nothing.
//!
//! Cites: docs/dev/PLAN.md 3 (every loss names the dialects that can say
//! it), 5.4 (`caps`, `why-not`).
//!
//! Contents:
//! - `pub const Sets = struct`, `pub const Caps = struct`, `pub const Reason = struct`
//! - `pub const dialects: []const Row`, `pub const Row = struct`
//! - `pub fn of(name: []const u8) ?Caps`
//! - `pub fn whyNot(arena: Allocator, name: []const u8,
//!   construct: []const u8) Allocator.Error!?[]const u8`
//! - `pub fn writers(arena: Allocator, construct: []const u8,
//!   except: []const u8) Allocator.Error![]const u8`
//! - `pub fn writeJson(w: *std.Io.Writer) std.Io.Writer.Error!void`

const std = @import("std");
const schema = @import("core/schema.zig");
const klayout = @import("dialects/klayout.zig");
const klayout_erc = @import("dialects/klayout_erc.zig");
const magic_write = @import("dialects/magic_write.zig");
const svrf = @import("dialects/svrf.zig");
const lef_write = @import("dialects/lef_write.zig");
const ihp_json = @import("dialects/ihp_json.zig");
const fp45_rules = @import("dialects/fp45_rules.zig");
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const assert = std.debug.assert;
const Op = schema.Op;
const Key = schema.Key;
const Stage = schema.Stage;

/// One direction's constructs: check ops, layer ops, option keys, stages.
pub const Sets = struct {
    checks: []const Op = &.{},
    ops: []const Op = &.{},
    options: []const Key = &.{},
    stages: []const Stage = &.{},
};

/// Why a writer leaves out `construct` (an op or option name).
pub const Reason = struct { construct: []const u8, why: []const u8 };

pub const Caps = struct {
    read: Sets = .{},
    write: Sets = .{},
    /// For constructs not in `write`: why not.
    reasons: []const Reason = &.{},
};

pub const Row = struct { name: []const u8, caps: Caps };

/// Every dialect name, in Python's `DIALECTS` order.
pub const dialects: []const Row = &.{
    .{ .name = "rules", .caps = .{ .read = all, .write = all } },
    .{ .name = "magic", .caps = .{
        .read = magic_read,
        .write = magic_write.caps.write,
        .reasons = magic_write.caps.reasons,
    } },
    .{ .name = "klayout", .caps = .{
        .read = klayout_read,
        .write = .{
            .checks = klayout.caps.write.checks ++ klayout_erc.ops,
            .ops = klayout.caps.write.ops,
            .options = klayout.caps.write.options ++ klayout_erc.options,
            .stages = &.{ .drc, .lvs, .erc },
        },
        .reasons = klayout.caps.reasons,
    } },
    .{ .name = "netgen", .caps = .{ .read = .{ .stages = &.{.lvs} } } },
    .{ .name = "ihp-json", .caps = ihp_json.caps },
    .{ .name = "fp45-rules", .caps = fp45_rules.caps },
    .{ .name = "lef", .caps = lef_write.caps },
    .{ .name = "itf", .caps = .{} },
    .{ .name = "svrf", .caps = svrf.caps },
};

pub fn of(name: []const u8) ?Caps {
    for (dialects) |d| if (std.mem.eql(u8, d.name, name)) return d.caps;
    return null;
}

/// Null when dialect `name` writes `construct` (a check kind, layer op or
/// option); otherwise why not. Asserts that `name` is a dialect.
pub fn whyNot(
    arena: Allocator,
    name: []const u8,
    construct: []const u8,
) Allocator.Error!?[]const u8 {
    const c = of(name).?;
    if (has(c.write, construct)) return null;
    if (empty(c.write)) return try arena.print("no {s} writer yet", .{name});
    for (c.reasons) |r| if (std.mem.eql(u8, r.construct, construct)) return r.why;
    if (schema.opByName(construct) == null and schema.keyByName(construct) == null) {
        const fmt = "'{s}' is not a construct of the canonical vocabulary";
        return try arena.print(fmt, .{construct});
    }
    return try arena.print("the {s} writer has no form for '{s}' yet", .{ name, construct });
}

/// The tool dialects other than `except` that write `construct`, comma
/// separated, or `none`. The `rules` dialect (LayoutRack's own JSON) is not
/// a tool, so it is left out.
pub fn writers(
    arena: Allocator,
    construct: []const u8,
    except: []const u8,
) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (dialects) |d| {
        if (std.mem.eql(u8, d.name, "rules") or std.mem.eql(u8, d.name, except)) continue;
        if (!has(d.caps.write, construct)) continue;
        try out.print(arena, "{s}{s}", .{ if (out.items.len == 0) "" else ", ", d.name });
    }
    if (out.items.len == 0) return "none";
    return out.items;
}

/// `{"<dialect>": {"read": {"checks": [...], "ops": [...], "options": [...],
/// "stages": [...]}, "write": {...}}, ...}`.
pub fn writeJson(w: *Writer) Writer.Error!void {
    try w.writeByte('{');
    for (dialects, 0..) |d, i| {
        try w.print("{s}\"{s}\":{{\"read\":", .{ if (i == 0) "" else ",", d.name });
        try sets(w, d.caps.read);
        try w.writeAll(",\"write\":");
        try sets(w, d.caps.write);
        try w.writeByte('}');
    }
    try w.writeAll("}\n");
}

// ---- private ----

const all: Sets = .{
    .checks = &checks_all,
    .ops = &ops_all,
    .options = std.enums.values(Key),
    .stages = std.enums.values(Stage),
};

const checks_all = blk: {
    var out: []const Op = &.{};
    for (std.enums.values(Op)) |op| {
        if (schema.info(op).check) out = out ++ &[_]Op{op};
    }
    break :blk out[0..out.len].*;
};

const ops_all = blk: {
    var out: []const Op = &.{};
    for (std.enums.values(Op)) |op| {
        if (!schema.info(op).check) out = out ++ &[_]Op{op};
    }
    break :blk out[0..out.len].*;
};

/// What the KLayout reader produces (`dialects/klayout_read.zig`).
const klayout_read: Sets = .{
    .checks = &.{ .width, .space, .enclose, .off_grid, .overlap, .antenna },
    .ops = &.{
        .ref,          .gds,        .gds_any,  .empty,      .@"and",      .@"or",
        .not,          .xor,        .size,     .holes,      .with_area,   .interacting,
        .inside,       .outside,    .covering, .edges,      .edge_filter, .merge,
        .snap,         .rectangles, .squares,  .with_holes, .with_angle,  .inside_part,
        .outside_part, .first,      .second,   .to_region,  .predicate,   .@"opaque",
        .extended,
    },
    .options = &.{
        .value,          .layer,          .datatype,     .dx,
        .dy,             .corner,         .cmp,          .metric,
        .angled,         .shielded,       .corner_touch, .acute,
        .zero_enclosure, .outside,        .scope,        .negate,
        .min_count,      .angle_limit,    .whole_edges,  .rect_filter,
        .min_projection, .max_projection, .cells,        .what,
        .language,       .grid_x,         .grid_y,       .inward,
        .outward,        .at_start,       .at_end,       .diode,
        .diode_credit,
    },
    .stages = &.{ .drc, .lvs, .antenna },
};

/// What the Magic reader produces (`dialects/magic.zig`).
const magic_read: Sets = .{
    .checks = &.{
        .width, .space,   .enclose,   .extend,    .edge_rule, .area,
        .angle, .overlap, .rect_only, .max_width, .off_grid,
    },
    .ops = &.{
        .ref,    .gds,      .extent, .empty,     .unsupported,  .@"and",      .@"or",
        .not,    .size,     .holes,  .with_area, .squares_grid, .interacting, .grow_min,
        .bridge, .boundary,
    },
    .options = &.{
        .value,        .metric,      .angled,          .cmp,              .shielded,
        .corner_touch, .acute,       .touching_ok,     .touching_illegal, .surround_ok,
        .corner_ok,    .absence_ok,  .absence_illegal, .directional,      .bend_ok,
        .bend_illegal, .exact_width, .overhang,        .exact,            .horizon,
        .wide_width,   .ok_types,    .corner_types,    .corner_distance,  .four_way,
        .plane,        .dx,          .dy,              .corner,           .border,
        .size,         .spacing,     .grid_x,          .grid_y,           .centered,
        .grid,         .unit,
    },
    .stages = &.{ .drc, .lvs },
};

fn has(s: Sets, construct: []const u8) bool {
    if (schema.opByName(construct)) |op| {
        return std.mem.indexOfScalar(Op, s.checks, op) != null or
            std.mem.indexOfScalar(Op, s.ops, op) != null;
    }
    if (schema.keyByName(construct)) |k| return std.mem.indexOfScalar(Key, s.options, k) != null;
    return false;
}

fn empty(s: Sets) bool {
    return s.checks.len == 0 and s.ops.len == 0 and s.options.len == 0;
}

fn sets(w: *Writer, s: Sets) Writer.Error!void {
    try w.writeAll("{\"checks\":[");
    for (s.checks, 0..) |op, i| try w.print("{s}\"{t}\"", .{ if (i == 0) "" else ",", op });
    try w.writeAll("],\"ops\":[");
    for (s.ops, 0..) |op, i| try w.print("{s}\"{t}\"", .{ if (i == 0) "" else ",", op });
    try w.writeAll("],\"options\":[");
    for (s.options, 0..) |k, i| try w.print("{s}\"{t}\"", .{ if (i == 0) "" else ",", k });
    try w.writeAll("],\"stages\":[");
    for (s.stages, 0..) |st, i| try w.print("{s}\"{t}\"", .{ if (i == 0) "" else ",", st });
    try w.writeAll("]}");
}

test "why_not: klayout writes width; a dialect with no writer says so" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try std.testing.expectEqual(@as(?[]const u8, null), try whyNot(arena, "klayout", "width"));
    const itf = (try whyNot(arena, "itf", "width")).?;
    try std.testing.expectEqualStrings("no itf writer yet", itf);
    try std.testing.expect((try whyNot(arena, "klayout", "squares_grid")) != null);
    try std.testing.expectEqualStrings("none", try writers(arena, "squares_grid", "klayout"));
    try std.testing.expectEqualStrings("magic, klayout, lef", try writers(arena, "width", "svrf"));
    assert(of("magic") != null);
}
