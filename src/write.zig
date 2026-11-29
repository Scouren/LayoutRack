//! Canonical rules → a deck in a target dialect, by dialect, and the report
//! rows every writer shares: the `unsupported` row, which names the
//! dialects that can say what this one cannot, and the rows that say which
//! way an approximation errs.
//!
//! Cites: docs/dev/PLAN.md 3 (nothing dropped in silence; `conservative`
//! is a warning, `permissive` an error), 5.2 (`src/write.zig`).
//!
//! Contents:
//! - `pub const Target = enum`, `pub fn targetByName(name: []const u8) ?Target`
//! - `pub const SwitchValue = struct`, `pub const Options = struct`
//! - `pub const Error`
//! - `pub fn write(arena: Allocator, target: Target, rules: *const ir.Rules,
//!   opts: Options, w: *std.Io.Writer, report: *ir.Report) Error!void`
//! - `pub fn unsupported(report: *ir.Report, rule: []const u8, construct: []const u8,
//!   dialect: []const u8, reason: []const u8) Allocator.Error!void`
//! - `pub fn row(report: *ir.Report, severity: schema.Severity, code: schema.Code,
//!   rule: []const u8, comptime fmt: []const u8, args: anytype) Allocator.Error!void`

const std = @import("std");
const ir = @import("core/ir.zig");
const schema = @import("core/schema.zig");
const caps = @import("caps.zig");
const rules_json = @import("rules_json.zig");
const klayout = @import("dialects/klayout.zig");
const magic_write = @import("dialects/magic_write.zig");
const svrf = @import("dialects/svrf.zig");
const lef_write = @import("dialects/lef_write.zig");
const layermap = @import("dialects/layermap.zig");
const netgen_write = @import("dialects/netgen_write.zig");
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const assert = std.debug.assert;

/// The dialects this build writes.
pub const Target = enum { rules, klayout, magic, svrf, lef, layermap, netgen };

pub fn targetByName(name: []const u8) ?Target {
    return std.meta.stringToEnum(Target, name);
}

/// A switch's default in the written deck: `--switch name=value`.
pub const SwitchValue = struct { name: []const u8, value: []const u8 };

pub const Options = struct {
    /// Only checks of these stages; null: all.
    stages: ?[]const schema.Stage = null,
    /// Overrides the source's switch defaults.
    switches: []const SwitchValue = &.{},
    /// Magic: the base tech file's text; the written file is it with its
    /// drc section replaced (`--base`). Magic is not written without one.
    base: ?[]const u8 = null,
    /// Magic: where the rc lines the rules need go (`drc euclidean on`,
    /// `--rc-out`); null drops them (the report still says them).
    rc: ?*Writer = null,
    /// `layermap`: a KLayout `.lyp` or a plain `name layer datatype` map (`--format`).
    format: layermap.Format = .lyp,
};

pub const Error = Allocator.Error || Writer.Error;

/// `rules` in `target`'s text on `w`. First every node is checked against the option contract
/// (`schema.required`, `schema.allowed`) and every option in use against what `target` writes
/// (`caps`): a malformed node is an `invalid` row and its rules are left out; an option the
/// target cannot write is an `unsupported` row for each rule that uses it.
/// What a writer cannot say is an `unsupported` row (and, in a deck, a comment); the rest is
/// still written.
pub fn write(
    arena: Allocator,
    target: Target,
    rules: *const ir.Rules,
    opts: Options,
    w: *Writer,
    report: *ir.Report,
) Error!void {
    assert(rules.graph.ops.items.len == rules.graph.spans.items.len);
    const checked = try vet(arena, target, opts.stages, rules, report);
    switch (target) {
        .rules => try rules_json.write(w, checked),
        .klayout => if (netlistStages(opts.stages))
            try @import("dialects/klayout_lvs.zig").write(arena, checked, w, report)
        else
            try klayout.write(arena, checked, opts, w, report),
        .magic => try magic_write.write(arena, checked, opts, w, report),
        .svrf => try svrf.write(arena, checked, opts, w, report),
        .lef => try lef_write.write(arena, checked, opts, w, report),
        .layermap => try layermap.write(checked, opts.format, w, report),
        .netgen => try netgen_write.write(arena, checked, w, report),
    }
}

/// `<construct> cannot be written for <dialect>: <reason>. Dialects
/// that can: <list>`, an error.
pub fn unsupported(
    report: *ir.Report,
    rule: []const u8,
    construct: []const u8,
    dialect: []const u8,
    reason: []const u8,
) Allocator.Error!void {
    const who = try caps.writers(report.arena, construct, dialect);
    try row(report, .@"error", .unsupported, rule, "{s} cannot be written for {s}: {s}. " ++
        "Dialects that can: {s}", .{ construct, dialect, reason, who });
}

/// A report row about `rule`, with no source line.
pub fn row(
    report: *ir.Report,
    severity: schema.Severity,
    code: schema.Code,
    rule: []const u8,
    comptime fmt: []const u8,
    args: anytype,
) Allocator.Error!void {
    const msg = try report.arena.print(fmt, args);
    try report.entries.append(
        report.arena,
        .{ .severity = severity, .code = code, .rule = rule, .line = 0, .message = msg },
    );
}

// ---- private ----

/// Whether `stages` is non-empty and holds only `lvs` and `erc`: the KLayout netlist writer's.
fn netlistStages(stages: ?[]const schema.Stage) bool {
    const ss = stages orelse return false;
    for (ss) |s| if (s != .lvs and s != .erc) return false;
    return ss.len > 0;
}

/// What a node or a layer it reads is wrong with, for one target.
const Fault = struct {
    op: schema.Op,
    why: union(enum) {
        /// The node breaks its op's option contract.
        contract: schema.Problem,
        /// The node carries an option the target cannot write.
        unwritable: schema.Key,
    },
};

/// `rules` as they can be written to `target`: `rules` itself when no node breaks the option
/// contract or uses an option `target` cannot write. Each rule (a check, or a layer) that reads
/// such a node is one `invalid` or `unsupported` row. Those that read a malformed node are left
/// out of the copy; those that only use an option the target lacks are written as far as the
/// writer can, the row saying what it cannot.
fn vet(
    arena: Allocator,
    target: Target,
    stages: ?[]const schema.Stage,
    rules: *const ir.Rules,
    report: *ir.Report,
) Allocator.Error!*const ir.Rules {
    const writes: ?[]const schema.Key = switch (target) {
        .rules, .layermap, .netgen => null,
        .klayout, .magic, .svrf, .lef => caps.of(@tagName(target)).?.write.options,
    };
    const all = try spread(arena, rules, writes);
    assert(all.local.len == rules.graph.ops.items.len);
    if (!all.any) return rules;
    const malformed = try spread(arena, rules, null);
    const g = &rules.graph;
    for (rules.layers.items) |l| {
        if (all.local[@backingInt(l.expr)]) |f| try faultRow(report, target, g.str(l.name), f);
    }
    const kept = try arena.create(ir.Rules);
    kept.* = rules.*;
    kept.checks = .empty;
    kept.layers = .empty;
    for (rules.layers.items) |l| {
        if (malformed.full[@backingInt(l.expr)] == null) try kept.layers.append(arena, l);
    }
    for (rules.checks.items) |c| {
        const selected = if (stages) |ss|
            std.mem.indexOfScalar(schema.Stage, ss, c.stage) != null
        else
            true;
        if (selected) if (all.full[@backingInt(c.expr)]) |f| {
            try faultRow(report, target, c.id, f);
            if (malformed.full[@backingInt(c.expr)] != null) continue;
        };
        try kept.checks.append(arena, c);
    }
    return kept;
}

const Spread = struct {
    /// Per node, its own fault or its inputs'.
    local: []?Fault,
    /// As `local`, and through the layers a `ref` names.
    full: []?Fault,
    any: bool,
};

/// The faults of every node (`ownFault`), passed up through inputs and `ref`s.
fn spread(
    arena: Allocator,
    rules: *const ir.Rules,
    writes: ?[]const schema.Key,
) Allocator.Error!Spread {
    const g = &rules.graph;
    const n = g.ops.items.len;
    // A node's fault is its own or its inputs' (inputs always have the lower ids).
    const local = try arena.alloc(?Fault, n);
    var any = false;
    for (local, 0..) |*slot, i| {
        const id: ir.NodeId = @fromBackingInt(@as(u32, @intCast(i)));
        slot.* = ownFault(g, id, writes);
        if (slot.* == null) for (g.inputsOf(id)) |in| {
            slot.* = local[@backingInt(in)] orelse continue;
            break;
        };
        any = any or slot.* != null;
    }
    const full = try arena.dupe(?Fault, local);
    if (!any) return .{ .local = local, .full = full, .any = false };
    // Through the layers a `ref` names, until nothing changes: at most one round per layer.
    const layer_expr = try arena.alloc(?ir.NodeId, g.names.count());
    @memset(layer_expr, null);
    for (rules.layers.items) |l| layer_expr[@backingInt(l.name)] = l.expr;
    var changed = true;
    var rounds: usize = 0;
    while (changed) : (rounds += 1) {
        assert(rounds <= rules.layers.items.len + 1);
        changed = false;
        for (full, 0..) |*slot, i| {
            if (slot.* != null) continue;
            const id: ir.NodeId = @fromBackingInt(@as(u32, @intCast(i)));
            if (g.opOf(id) == .ref) {
                const what = g.opt(id, .what) orelse continue;
                const e = layer_expr[@backingInt(what.name)] orelse continue;
                slot.* = full[@backingInt(e)] orelse continue;
                changed = true;
                continue;
            }
            for (g.inputsOf(id)) |in| {
                slot.* = full[@backingInt(in)] orelse continue;
                changed = true;
                break;
            }
        }
    }
    return .{ .local = local, .full = full, .any = true };
}

/// The node's own fault: a broken contract, else an option `writes` lacks. Required options
/// and `file`/`line` (where, not what) are not compared: they are the form's own.
fn ownFault(g: *const ir.Graph, id: ir.NodeId, writes: ?[]const schema.Key) ?Fault {
    const op = g.opOf(id);
    const opts = g.optsOf(id);
    if (schema.problem(op, opts)) |p| return .{ .op = op, .why = .{ .contract = p } };
    const ws = writes orelse return null;
    const need = schema.required(op);
    for (opts) |o| {
        if (o.key == .file or o.key == .line) continue;
        if (std.mem.indexOfScalar(schema.Key, need, o.key) != null) continue;
        if (std.mem.indexOfScalar(schema.Key, ws, o.key) == null) {
            return .{ .op = op, .why = .{ .unwritable = o.key } };
        }
    }
    return null;
}

fn faultRow(report: *ir.Report, target: Target, rule: []const u8, f: Fault) Allocator.Error!void {
    switch (f.why) {
        .contract => |p| switch (p) {
            .missing => |k| try row(report, .@"error", .invalid, rule, "'{t}' lacks its " ++
                "required option '{t}'", .{ f.op, k }),
            .forbidden => |k| try row(report, .@"error", .invalid, rule, "'{t}' does not " ++
                "take the option '{t}'", .{ f.op, k }),
        },
        .unwritable => |k| {
            const name = @tagName(target);
            const why = try caps.whyNot(report.arena, name, @tagName(k));
            try unsupported(report, rule, @tagName(k), name, why orelse "it has no form there");
        },
    }
}

test "unsupported names the dialects that can" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var report: ir.Report = .init(arena_state.allocator());
    try unsupported(&report, "x.1", "squares_grid", "klayout", "no contact cutting");
    const e = report.entries.items[0];
    try std.testing.expectEqual(schema.Code.unsupported, e.code);
    try std.testing.expect(std.mem.indexOf(u8, e.message, "Dialects that can: none") != null);
}

fn countRules(arena: Allocator, with_count: bool) !ir.Rules {
    var r: ir.Rules = .init(.fromInt(1));
    const g = &r.graph;
    const a = try g.intern(arena, "a");
    const b = try g.intern(arena, "b");
    const pair = [_]ir.Opt{
        .{ .key = .layer, .value = .{ .int = 1 } },
        .{ .key = .datatype, .value = .{ .int = 0 } },
    };
    try r.layers.append(arena, .{ .name = a, .expr = try g.node(arena, .gds, &.{}, &pair) });
    try r.layers.append(arena, .{ .name = b, .expr = try g.node(arena, .gds, &.{}, &pair) });
    const two = try g.intern(arena, "2..");
    const range: []const ir.Opt = &.{.{ .key = .count, .value = .{ .name = two } }};
    const ins = [_]ir.NodeId{ try g.ref(arena, a), try g.ref(arena, b) };
    const sel = try g.node(arena, .interacting, &ins, if (with_count) range else &.{});
    const one: ir.Opt = .{ .key = .value, .value = .{ .len = .{ .um = .fromInt(1) } } };
    const width = try g.node(arena, .width, &.{sel}, &.{one});
    try r.checks.append(arena, .{ .id = "w.1", .stage = .drc, .message = "", .expr = width });
    assert(r.checks.items.len == 1);
    return r;
}

test "an option a dialect cannot write is one unsupported row per rule" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const rules = try countRules(arena, true);
    for ([_]Target{ .klayout, .magic, .svrf, .lef }) |t| {
        var report: ir.Report = .init(arena);
        var out: Writer.Allocating = .init(arena);
        try write(arena, t, &rules, .{ .base = "tech\n  format 35\nend\n" }, &out.writer, &report);
        var rows: usize = 0;
        for (report.entries.items) |e| {
            const count_row = std.mem.indexOf(u8, e.message, "count cannot be written") != null;
            if (e.code != .unsupported or !count_row) continue;
            try std.testing.expectEqualStrings("w.1", e.rule);
            rows += 1;
        }
        errdefer std.debug.print("{t}: {d} rows\n", .{ t, rows });
        try std.testing.expectEqual(@as(usize, 1), rows);
    }
    var report: ir.Report = .init(arena);
    var out: Writer.Allocating = .init(arena);
    try write(arena, .rules, &rules, .{}, &out.writer, &report);
    try std.testing.expectEqual(@as(usize, 0), report.entries.items.len);
}

test "a node that breaks the option contract is an invalid row, and its rules are skipped" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var rules = try countRules(arena, false);
    const g = &rules.graph;
    const bad = try g.node(arena, .gds, &.{}, &.{.{ .key = .layer, .value = .{ .int = 1 } }});
    try rules.layers.append(arena, .{ .name = try g.intern(arena, "c"), .expr = bad });
    try rules.checks.append(arena, .{ .id = "c.1", .stage = .drc, .message = "", .expr = try g.node(
        arena,
        .width,
        &.{try g.ref(arena, try g.intern(arena, "c"))},
        &.{.{ .key = .value, .value = .{ .len = .{ .um = .fromInt(1) } } }},
    ) });
    var report: ir.Report = .init(arena);
    var out: Writer.Allocating = .init(arena);
    try write(arena, .rules, &rules, .{}, &out.writer, &report);
    var invalid: usize = 0;
    for (report.entries.items) |e| invalid += @intFromBool(e.code == .invalid);
    try std.testing.expectEqual(@as(usize, 2), invalid); // the layer, and the check reading it
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "c.1") == null);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "w.1") != null);
}

test "KLayout's netlist writer takes lvs and erc stages, never drc" {
    try std.testing.expect(netlistStages(&.{.lvs}));
    try std.testing.expect(netlistStages(&.{.erc}));
    try std.testing.expect(netlistStages(&.{ .lvs, .erc }));
    try std.testing.expect(!netlistStages(&.{ .drc, .erc }));
    try std.testing.expect(!netlistStages(&.{}));
    try std.testing.expect(!netlistStages(null));
}
