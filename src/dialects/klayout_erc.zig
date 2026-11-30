//! ERC checks as KLayout Ruby: a fixed template per check, appended to the LVS script that
//! `klayout_lvs.zig` writes. A template walks the extracted netlist and writes markers into a
//! report database, one category per rule id, each marker with its anchor (PLAN 4.4, 6, 7.3).
//! The templates are `klayout_erc.rb`; this file only says which are called and with what.
//!
//! Contents:
//! - `pub const ops: []const schema.Op`: the ERC checks this writer writes
//! - `pub fn write(arena: Allocator, rules: *const ir.Rules, w: *Writer, report: *ir.Report,
//!   c: anytype) Error!void`
//! - `pub fn copies(rules: *const ir.Rules, w: *Writer, c: anytype) Error!void`
//! - `pub fn any(rules: *const ir.Rules) bool`: whether `rules` has an ERC check to write

const std = @import("std");
const ir = @import("../core/ir.zig");
const schema = @import("../core/schema.zig");
const output = @import("../write.zig");
const lvs = @import("klayout_lvs.zig");
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const Error = output.Error;
const assert = std.debug.assert;

const templates = @embedFile("klayout_erc.rb");

/// The ERC checks that have a template.
pub const ops: []const schema.Op = &.{
    .label_short,  .label_open, .label_off_shape, .floating, .floating_gate, .floating_well,
    .well_tie,     .bulk,       .soft_connect,    .path_to,  .supply_short,  .overvoltage,
    .tap_distance, .esd_path,   .domain_crossing,
};

/// The options the templates read.
pub const options: []const schema.Key = &.{ .net_kind, .device, .ports, .pin_labels };

pub fn any(rules: *const ir.Rules) bool {
    for (rules.checks.items) |chk| if (chk.stage == .erc) return true;
    return false;
}

/// Copies of every check input, before device extraction: KLayout adds the terminal shapes of the
/// devices it recognises to the layers they name (a pMOS gate lands in the n-well layer), so
/// geometry checks read the copies `lr_in_<check>_<input>`.
pub fn copies(rules: *const ir.Rules, w: *Writer, c: anytype) Error!void {
    assert(any(rules));
    for (rules.checks.items, 0..) |chk, i| {
        if (chk.stage != .erc) continue;
        for (rules.graph.inputsOf(chk.expr), 0..) |node, j| {
            const v = try c.expr(node, .input, 0) orelse continue;
            try w.print("lr_in_{d}_{d} = {s}.dup\n", .{ i, j, v });
        }
    }
}

/// The net facts, then the templates, then one call per ERC check, then the save. `c` is the
/// LVS writer's context: `c.layer(name)` and `c.expr(node, source, depth)` give a layer's
/// Ruby variable (null, after an `unsupported` row, when it has none).
pub fn write(
    arena: Allocator,
    rules: *const ir.Rules,
    w: *Writer,
    report: *ir.Report,
    c: anytype,
) Error!void {
    const g = &rules.graph;
    assert(any(rules));
    try w.writeAll("lr_net_classes = [");
    for (rules.net_classes.items) |n| {
        try w.print("[{f}, \"{t}\", ", .{ lvs.ruby(n.pattern), n.kind });
        if (n.voltage) |v| try w.print("{f}", .{v}) else try w.writeAll("nil");
        try w.writeAll("], ");
    }
    try w.writeAll("]\nlr_ratings = {");
    for (rules.device_ratings.items) |d| {
        const lower = try std.ascii.allocLowerString(arena, d.spice_name);
        try w.print("{f} => [", .{lvs.ruby(lower)});
        inline for (.{ d.v_gate_max, d.v_ds_max }) |v| {
            if (v) |x| try w.print("{f}, ", .{x}) else try w.writeAll("nil, ");
        }
        try w.writeAll("], ");
    }
    try w.writeAll("}\nlr_layers = [");
    var label_pairs: std.ArrayList(u8) = .empty;
    for (rules.connects.items) |cn| {
        const an = g.str(cn.a);
        const bn = g.str(cn.b);
        switch (cn.kind) {
            .hard, .soft => for ([_][]const u8{ an, bn }) |name| {
                const v = try c.layer(name) orelse continue;
                try w.print("{s}, ", .{v});
            },
            .label => {
                const cond = try c.layer(an) orelse continue;
                const text_layer = c.layers.get(bn) orelse continue;
                const text = try c.expr(text_layer.expr, .labels, 0) orelse continue;
                try label_pairs.print(arena, "[{s}, {s}], ", .{ text, cond });
                try w.print("{s}, ", .{cond});
            },
            else => {},
        }
    }
    try w.print("]\nlr_label_pairs = [{s}]\n", .{label_pairs.items});
    try w.writeAll(templates);
    for (rules.checks.items, 0..) |chk, i| {
        if (chk.stage == .erc) try check(arena, rules, w, report, c, i);
    }
    try w.writeAll("lr_rdb.save($erc_report) if $erc_report\n");
    try w.writeAll("puts(lr_failed ? 'ERC failed' : 'ERC done')\n");
}

fn check(
    arena: Allocator,
    rules: *const ir.Rules,
    w: *Writer,
    report: *ir.Report,
    c: anytype,
    index: usize,
) Error!void {
    const g = &rules.graph;
    const chk = rules.checks.items[index];
    assert(chk.stage == .erc);
    const op = g.opOf(chk.expr);
    if (std.mem.indexOfScalar(schema.Op, ops, op) == null) {
        try output.unsupported(report, chk.id, @tagName(op), "klayout", "no ERC template for it");
        return;
    }
    var inputs: std.ArrayList(u8) = .empty;
    var copied: std.ArrayList(u8) = .empty;
    for (g.inputsOf(chk.expr), 0..) |node, j| {
        const v = try c.expr(node, .input, 0) orelse return;
        try inputs.print(arena, "{s}, ", .{v});
        try copied.print(arena, "lr_in_{d}_{d}, ", .{ index, j });
    }
    const text = if (chk.message.len > 0) chk.message else chk.id;
    try w.print("lr_check.call({f}, {f}, lr_t_{t}, {{", .{ lvs.ruby(chk.id), lvs.ruby(text), op });
    // A port or a labelled pin counts as a driver unless the rule says it does not.
    var ports = true;
    var pin_labels = true;
    for (g.optsOf(chk.expr)) |o| switch (o.key) {
        .ports => ports = o.value.flag,
        .pin_labels => pin_labels = o.value.flag,
        .value => try w.print("\"value\" => ({f}).to_f, ", .{o.value.len.um}),
        .net_kind, .device => {
            try w.print("\"{t}\" => {f}, ", .{ o.key, lvs.ruby(g.str(o.value.name)) });
        },
        else => {},
    };
    try w.print("\"ports\" => {}, \"pin_labels\" => {}}}, lr_layers, [{s}], [{s}])\n", .{
        ports, pin_labels, inputs.items, copied.items,
    });
}

test "an ERC check is one call of its template, after the net facts" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var r: ir.Rules = .init(@import("../core/decimal.zig").Decimal.fromInt(1));
    const g = &r.graph;
    const gate = try g.node(arena, .floating_gate, &.{}, &.{
        .{ .key = .pin_labels, .value = .{ .flag = false } },
    });
    try r.checks.append(arena, .{ .id = "erc.fg", .stage = .erc, .message = "", .expr = gate });
    try r.net_classes.append(arena, .{
        .pattern = "VPWR",
        .kind = .power,
        .voltage = @import("../core/decimal.zig").Decimal.parse("1.8"),
    });
    try std.testing.expect(any(&r));
    var out: Writer.Allocating = .init(arena);
    var report: ir.Report = .init(arena);
    try lvs.write(arena, &r, &out.writer, &report);
    const text = out.written();
    try std.testing.expect(std.mem.indexOf(u8, text, "[\"VPWR\", \"power\", 1.8]") != null);
    const call = "lr_check.call(\"erc.fg\", \"erc.fg\", lr_t_floating_gate, {\"ports\" => true, " ++
        "\"pin_labels\" => false}, lr_layers, [], [])";
    try std.testing.expect(std.mem.indexOf(u8, text, call) != null);
    const guard = "schematic($schematic) if $schematic";
    try std.testing.expect(std.mem.indexOf(u8, text, guard) != null);
}
