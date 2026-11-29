//! Canonical compare settings (PLAN 4.3) → a Netgen LVS setup (Tcl), the inverse of
//! `netgen.zig`'s reader: reading the written setup gives the same settings back.
//!
//! The setup's form, per setting:
//! - a setting of no class (`permute default`, `property default`, `property parallel none`)
//!   is written as it was read;
//! - a setting of a named class is written once per netlist it applies to, inside
//!   `if {[lsearch $cellsN C] >= 0}`, with the class listed (`lappend lr_cells C`) so the
//!   reader's cell list names it;
//! - a pattern rule is a `foreach cell $cellsN` loop with `regexp {P} $cell` (no test for
//!   the pattern `.*`);
//! - a setting under the switch `blackbox` sits inside `if {[model blackbox]}` (or `!`).
//!
//! Cites: docs/dev/PLAN.md 4.3 (compare settings), 6 "Netgen"; docs/verification.md 14
//! (a written sky130 setup gives Netgen's verdicts of the original).
//!
//! Contents:
//! - `pub fn write(arena: Allocator, rules: *const ir.Rules, w: *std.Io.Writer,
//!   report: *ir.Report) Error!void`
//! - `pub const Error`

const std = @import("std");
const ir = @import("../core/ir.zig");
const schema = @import("../core/schema.zig");
const write_mod = @import("../write.zig");
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const assert = std.debug.assert;

pub const Error = Allocator.Error || Writer.Error;

/// `rules.compare` as a Netgen setup on `w`. A setting Netgen's setup cannot say (a
/// condition on a switch other than `blackbox`, a pattern equated with another pattern,
/// a class-less setting of a kind that needs a class) is an `unsupported` row and a
/// comment; the rest is written. Layers, checks and devices are not Netgen's: one `info`
/// row says how many were left out.
pub fn write(
    arena: Allocator,
    rules: *const ir.Rules,
    w: *Writer,
    report: *ir.Report,
) Error!void {
    const n = rules.compare.items.len;
    try w.writeAll("# Netgen LVS setup written by LayoutRack from canonical compare settings.\n");
    try w.writeAll("set cells1 [cells list -all -circuit1]\n");
    try w.writeAll("set cells2 [cells list -all -circuit2]\n");
    const done = try arena.alloc(bool, n);
    @memset(done, false);
    var c: Ctx = .{ .arena = arena, .rules = rules, .w = w, .report = report };
    for (rules.compare.items, 0..) |s, i| {
        if (done[i]) continue;
        if (noForm(s)) |why| {
            try c.unsupported(s, why);
            done[i] = true;
            continue;
        }
        const guard = try c.guardOf(s) orelse {
            done[i] = true;
            continue;
        };
        // Every later setting of the same block (class, pattern, condition) goes with it.
        var group: std.ArrayList(ir.Compare) = .empty;
        for (rules.compare.items[i..], i..) |t, j| {
            if (done[j] or !sameBlock(s, t)) continue;
            try group.append(arena, t);
            done[j] = true;
        }
        try c.block(guard, group.items);
    }
    const others = rules.layers.items.len + rules.checks.items.len + rules.devices.items.len;
    if (others > 0) try write_mod.row(report, .info, .skipped, "", "{d} layers, checks and " ++
        "devices are not part of a Netgen setup: only the {d} compare settings are written", .{
        others, n,
    });
    assert(std.mem.indexOfScalar(bool, done, false) == null);
}

// ---- private ----

/// Which `model blackbox` answer a block is written under.
const Guard = enum { always, blackbox, not_blackbox };

const Ctx = struct {
    arena: Allocator,
    rules: *const ir.Rules,
    w: *Writer,
    report: *ir.Report,

    /// The block guard of `s`'s condition; null (after a row and a comment) when Netgen's
    /// setup has none for it.
    fn guardOf(c: *Ctx, s: ir.Compare) Error!?Guard {
        if (s.condition.len == 0) return .always;
        const g = &c.rules.graph;
        const cd = s.condition[0];
        const ok = s.condition.len == 1 and std.mem.eql(u8, g.str(cd.name), "blackbox") and
            cd.values.len == 1;
        if (ok) {
            const v = g.str(cd.values[0]);
            if (std.mem.eql(u8, v, "true")) return .blackbox;
            if (std.mem.eql(u8, v, "false")) return .not_blackbox;
        }
        try c.unsupported(s, "a condition on a switch other than Netgen's black-box mode");
        return null;
    }

    fn unsupported(c: *Ctx, s: ir.Compare, why: []const u8) Error!void {
        try c.w.print("# unsupported: {t} {s}: {s}\n", .{ s.kind, s.class, why });
        try write_mod.unsupported(c.report, s.class, @tagName(s.kind), "netgen", why);
    }

    /// One block: the settings of one class (or pattern) under one guard.
    fn block(c: *Ctx, guard: Guard, group: []const ir.Compare) Error!void {
        assert(group.len > 0);
        const s = group[0];
        const w = c.w;
        const indent: []const u8 = if (guard == .always) "" else "    ";
        switch (guard) {
            .always => {},
            .blackbox => try w.writeAll("if {[model blackbox]} {\n"),
            .not_blackbox => try w.writeAll("if {![model blackbox]} {\n"),
        }
        if (s.class.len == 0 and !s.pattern) {
            for (group) |t| try c.global(t, indent);
        } else if (s.pattern) {
            for ([_]u8{ 1, 2 }) |n| try c.loop(group, n, indent);
        } else {
            try w.print("{s}lappend lr_cells {s}\n", .{ indent, s.class });
            for ([_]u8{ 1, 2 }) |n| try c.named(group, n, indent);
        }
        if (guard != .always) try w.writeAll("}\n");
    }

    /// A class-less setting: Netgen's own defaults.
    fn global(c: *Ctx, s: ir.Compare, indent: []const u8) Error!void {
        const head: []const u8 = switch (s.kind) {
            .permute => "permute",
            .tolerance => "property",
            .parallel => "property parallel",
            .series => "property series",
            else => return c.unsupported(s, "a setting of this kind needs a class"),
        };
        try c.w.print("{s}{s}", .{ indent, head });
        for (s.args) |a| try c.w.print(" {s}", .{a});
        try c.w.writeByte('\n');
    }

    /// The settings of a named class for netlist `n` (1 or 2), guarded by its presence.
    fn named(c: *Ctx, group: []const ir.Compare, n: u8, indent: []const u8) Error!void {
        assert(n == 1 or n == 2);
        const class = group[0].class;
        var any = false;
        for (group) |s| any = any or applies(s, n);
        if (!any) return;
        try c.w.print("{s}if {{[lsearch $cells{d} {s}] >= 0}} {{\n", .{ indent, n, class });
        const who = try c.arena.print("\"-circuit{d} {s}\"", .{ n, class });
        for (group) |s| if (applies(s, n)) try c.command(s, who, try c.otherOf(s), indent);
        try c.w.print("{s}}}\n", .{indent});
    }

    /// The settings of a pattern for netlist `n`: a loop over that netlist's cells.
    fn loop(c: *Ctx, group: []const ir.Compare, n: u8, indent: []const u8) Error!void {
        assert(n == 1 or n == 2);
        const pat = group[0].class;
        var any = false;
        for (group) |s| any = any or applies(s, n);
        if (!any) return;
        const all = std.mem.eql(u8, pat, ".*");
        try c.w.print("{s}foreach cell $cells{d} {{\n", .{ indent, n });
        const test_fmt = "{s}    if {{[regexp {{{s}}} $cell match]}} {{\n";
        if (!all) try c.w.print(test_fmt, .{ indent, pat });
        const in = try c.arena.print("{s}{s}", .{ indent, if (all) "    " else "        " });
        const who = try c.arena.print("\"-circuit{d} $cell\"", .{n});
        for (group) |s| if (applies(s, n)) {
            const equate = s.kind == .equate_classes or s.kind == .equate_pins;
            if (!equate) {
                try c.command(s, who, "", in);
                continue;
            }
            if (s.args.len != 1 or !std.mem.eql(u8, s.args[0], pat)) {
                try c.unsupported(s, "a pattern equated with a different pattern");
                continue;
            }
            // Each cell of netlist 1 that netlist 2 also has, equated with itself.
            if (n == 2) continue;
            try c.w.print("{s}if {{[lsearch $cells2 $cell] >= 0}} {{\n", .{in});
            const inner = try c.arena.print("{s}    ", .{in});
            try c.command(s, who, "\"-circuit2 $cell\"", inner);
            try c.w.print("{s}}}\n", .{in});
        };
        if (!all) try c.w.print("{s}    }}\n", .{indent});
        try c.w.print("{s}}}\n", .{indent});
    }

    /// The netlist-2 word of an equate setting on a named class (else unused).
    fn otherOf(c: *Ctx, s: ir.Compare) Allocator.Error![]const u8 {
        if (s.args.len == 0) return "";
        return c.arena.print("\"-circuit2 {s}\"", .{s.args[0]});
    }

    /// One setting as a Netgen command on the class word `who`; `other`: the second
    /// class word of an `equate`.
    fn command(
        c: *Ctx,
        s: ir.Compare,
        who: []const u8,
        other: []const u8,
        indent: []const u8,
    ) Error!void {
        assert(who.len > 0);
        const w = c.w;
        try w.writeAll(indent);
        switch (s.kind) {
            .permute => {
                try w.print("permute {s}", .{who});
                for (s.args) |a| try w.print(" {s}", .{a});
            },
            .tolerance => {
                try w.print("property {s} tolerance {{", .{who});
                const rel = s.args[0..@min(s.args.len, 2)];
                for (rel, 0..) |a, i| try w.print("{s}{s}", .{ if (i == 0) "" else " ", a });
                try w.writeByte('}');
            },
            .parallel, .series => {
                try w.print("property {s} {t} ", .{ who, s.kind });
                if (s.args.len == 1) try w.writeAll(s.args[0]) else {
                    try w.writeByte('{');
                    for (s.args, 0..) |a, i| try w.print("{s}{s}", .{ if (i == 0) "" else " ", a });
                    try w.writeByte('}');
                }
            },
            .delete_property => {
                try w.print("property {s} delete", .{who});
                for (s.args) |a| try w.print(" {s}", .{a});
            },
            .equate_classes => try w.print("equate classes {s} {s}", .{ who, other }),
            .equate_pins => try w.print("equate pins {s} {s}", .{ who, other }),
            .ignore_class => try w.print("ignore class {s}", .{who}),
            .blackbox => try w.print("model {s} blackbox", .{who}),
            .flatten => try w.print("flatten class {s}", .{who}),
            .max_depth, .@"align", .max_resistance, .min_capacitance, .prepare, .equate_nets => {
                unreachable; // noForm
            },
            .require_pins, .enable_property => unreachable, // noForm
        }
        try w.writeByte('\n');
    }
};

/// Why Netgen's setup cannot say `s`, or null when it can.
fn noForm(s: ir.Compare) ?[]const u8 {
    return switch (s.kind) {
        .tolerance => if (s.args.len == 3 and !isZero(s.args[2]))
            "Netgen's property tolerance is relative only (an absolute part is not written)"
        else
            null,
        .max_depth, .@"align", .max_resistance, .min_capacitance, .prepare => "a KLayout " ++
            "comparison setting with no Netgen setup command",
        .equate_nets, .require_pins, .enable_property => "no Netgen setup command for it",
        else => null,
    };
}

fn isZero(text: []const u8) bool {
    const v = std.fmt.parseFloat(f64, text) catch return false;
    return v == 0;
}

/// Whether setting `s` holds for netlist `n`. An equate names one class of each netlist,
/// so it is written once, with netlist 1's.
fn applies(s: ir.Compare, n: u8) bool {
    if (s.kind == .equate_classes or s.kind == .equate_pins) return n == 1;
    return s.circuit == 0 or s.circuit == n;
}

/// Whether `a` and `b` go in one block: one class or pattern, one condition.
fn sameBlock(a: ir.Compare, b: ir.Compare) bool {
    if (a.pattern != b.pattern or !std.mem.eql(u8, a.class, b.class)) return false;
    if (a.condition.len != b.condition.len) return false;
    for (a.condition, b.condition) |x, y| {
        if (x.name != y.name or x.values.len != y.values.len) return false;
        for (x.values, y.values) |u, v| if (u != v) return false;
    }
    return true;
}

/// A setting's identity without its line, as text, for comparing two rule sets.
fn settingText(arena: Allocator, g: *const ir.Graph, s: ir.Compare) Allocator.Error![]const u8 {
    var b: std.ArrayList(u8) = .empty;
    const p = @intFromBool(s.pattern);
    try b.print(arena, "{t} {s} p{d} c{d} [", .{ s.kind, s.class, p, s.circuit });
    for (s.args) |a| try b.print(arena, "{s};", .{a});
    try b.appendSlice(arena, "]");
    for (s.condition) |cd| {
        try b.print(arena, " {s}=", .{g.str(cd.name)});
        for (cd.values) |v| try b.print(arena, "{s},", .{g.str(v)});
    }
    return b.items;
}

fn sortedSettings(arena: Allocator, rules: *const ir.Rules) Allocator.Error![]const []const u8 {
    const out = try arena.alloc([]const u8, rules.compare.items.len);
    for (rules.compare.items, out) |s, *o| o.* = try settingText(arena, &rules.graph, s);
    std.mem.sort([]const u8, out, {}, lessText);
    return out;
}

fn lessText(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.order(u8, a, b) == .lt;
}

test "sky130 Netgen setup: read, written, read again gives the same settings" {
    const netgen = @import("netgen.zig");
    const home = std.testing.environ.getPosix("HOME") orelse return error.SkipZigTest;
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const rel = ".volare/sky130A/libs.tech/netgen/sky130A_setup.tcl";
    const path = try std.fs.path.join(arena, &.{ home, rel });
    const io = std.testing.io;
    const source = std.Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(1 << 20)) catch
        return error.SkipZigTest;
    var report: ir.Report = .init(arena);
    const rules = try netgen.read(arena, io, source, path, &report);
    var out = std.Io.Writer.Allocating.init(arena);
    var wreport: ir.Report = .init(arena);
    try write(arena, &rules, &out.writer, &wreport);
    try std.testing.expect(!wreport.hasErrors());
    var back_report: ir.Report = .init(arena);
    const back = try netgen.read(arena, io, out.written(), "written.tcl", &back_report);
    const a = try sortedSettings(arena, &rules);
    const b = try sortedSettings(arena, &back);
    try std.testing.expectEqual(a.len, b.len);
    for (a, b) |x, y| try std.testing.expectEqualStrings(x, y);
    var patterns: u32 = 0;
    for (back.compare.items) |s| patterns += @intFromBool(s.pattern);
    try std.testing.expectEqual(@as(u32, 8), patterns);
}

test "a condition on another switch is reported, the rest written" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var rules: ir.Rules = .init(@import("../core/decimal.zig").Decimal.fromInt(1));
    const g = &rules.graph;
    const cond = [_]ir.Cond{.{
        .name = try g.intern(arena, "corner"),
        .values = &.{try g.intern(arena, "ss")},
    }};
    try rules.compare.append(arena, .{ .kind = .permute, .class = "res", .args = &.{ "1", "2" } });
    try rules.compare.append(arena, .{ .kind = .ignore_class, .class = "x", .condition = &cond });
    var out = std.Io.Writer.Allocating.init(arena);
    var report: ir.Report = .init(arena);
    try write(arena, &rules, &out.writer, &report);
    try std.testing.expect(report.hasErrors());
    const want = "permute \"-circuit2 res\" 1 2";
    try std.testing.expect(std.mem.indexOf(u8, out.written(), want) != null);
}
