//! The canonical rule set in memory: interned names, the hash-consed graph of
//! layer and check operations, the rules that point into it, and the report
//! every stage appends to.
//!
//! Cites: docs/dev/PLAN.md 4.5 (a node is `(op, inputs, options)`, hash-consed;
//! names interned). Constant folding of `empty` and flattening of nested
//! `and`/`or` happen as nodes are made, so a tree read back from JSON is the
//! same node; operand order is kept as written (sorting is `normal.zig`'s,
//! a later phase).
//!
//! Everything is allocated from one arena, the caller's, freed with it.
//!
//! Contents:
//! - `pub const Name = enum(u32)`, `pub const NodeId = enum(u32)`
//! - `pub const Value = union(enum)`, `pub const Opt = struct`
//! - `pub const Graph = struct`: `intern`, `str`, `node`, `ref`, `opOf`,
//!   `inputsOf`, `optsOf`, `opt`, `depth_max`
//! - `pub const Layer`, `Cond`, `Check`, `Connect`, `Pair`, `Device`, `Switch`, `Compare`,
//!   `NetClass`, `DeviceRating`
//! - `pub const Rules = struct`: `init`
//! - `pub const Entry = struct`, `pub const Report = struct`: `init`, `add`,
//!   `hasErrors`, `sortByLine`, `print`

const std = @import("std");
const schema = @import("schema.zig");
const decimal = @import("decimal.zig");
const Allocator = std.mem.Allocator;
const assert = std.debug.assert;
const Op = schema.Op;
const Key = schema.Key;
const Decimal = decimal.Decimal;
const Length = decimal.Length;

/// An interned string: a layer name, a switch value, a word.
pub const Name = enum(u32) { _ };
pub const NodeId = enum(u32) { _ };

pub const Value = union(enum) {
    len: Length,
    area: Decimal,
    int: i64,
    flag: bool,
    name: Name,
};

pub const Opt = struct { key: Key, value: Value };

/// Every node and name of one rule set. Nodes are made only by `node`, so
/// one `(op, inputs, options)` is one node.
pub const Graph = struct {
    names: std.StringArrayHashMapUnmanaged(void) = .empty,
    ops: std.ArrayList(Op) = .empty,
    /// Per node, its inputs `inputs[in_start[i]..][0..in_len[i]]`, likewise options.
    spans: std.ArrayList(Spans) = .empty,
    inputs: std.ArrayList(NodeId) = .empty,
    opts: std.ArrayList(Opt) = .empty,
    index: std.StringHashMapUnmanaged(NodeId) = .empty,

    /// The deepest tree a reader may build or a writer walk.
    pub const depth_max = 1024;

    pub fn intern(g: *Graph, arena: Allocator, s: []const u8) Allocator.Error!Name {
        const got = try g.names.getOrPut(arena, s);
        if (!got.found_existing) got.key_ptr.* = try arena.dupe(u8, s);
        assert(g.names.count() <= std.math.maxInt(u32));
        return @fromBackingInt(@as(u32, @intCast(got.index)));
    }

    /// The text of `n`; it lives as long as the arena.
    pub fn str(g: *const Graph, n: Name) []const u8 {
        return g.names.keys()[@backingInt(n)];
    }

    /// The node `(op, inputs, opts)`, made once. Folds `empty` inputs of
    /// `and`, `or`, `not`, `size`; flattens nested `and`/`or` and drops repeated
    /// inputs, keeping the first. `opts` need not be sorted. Asserts that the
    /// input count fits the op (`schema.info`).
    pub fn node(
        g: *Graph,
        arena: Allocator,
        op: Op,
        inputs: []const NodeId,
        opts: []const Opt,
    ) Allocator.Error!NodeId {
        const in_info = schema.info(op);
        assert(inputs.len >= in_info.inputs_min);
        if (in_info.inputs_max != schema.inputs_max_any) assert(inputs.len <= in_info.inputs_max);
        if (try g.fold(arena, op, inputs)) |folded| return folded;
        const ins = try g.flatten(arena, op, inputs);
        if ((op == .@"and" or op == .@"or") and ins.len == 1) return ins[0];
        const sorted = try arena.dupe(Opt, opts);
        std.mem.sort(Opt, sorted, {}, optLess);
        const key = try nodeKey(arena, op, ins, sorted);
        const got = try g.index.getOrPut(arena, key);
        if (got.found_existing) return got.value_ptr.*;
        const id: NodeId = @fromBackingInt(@as(u32, @intCast(g.ops.items.len)));
        try g.ops.append(arena, op);
        try g.spans.append(arena, .{
            .in_start = @intCast(g.inputs.items.len),
            .in_len = @intCast(ins.len),
            .opt_start = @intCast(g.opts.items.len),
            .opt_len = @intCast(sorted.len),
        });
        try g.inputs.appendSlice(arena, ins);
        try g.opts.appendSlice(arena, sorted);
        got.value_ptr.* = id;
        assert(g.ops.items.len == g.spans.items.len);
        return id;
    }

    /// A reference to the named layer `name`.
    pub fn ref(g: *Graph, arena: Allocator, name: Name) Allocator.Error!NodeId {
        return g.node(arena, .ref, &.{}, &.{.{ .key = .what, .value = .{ .name = name } }});
    }

    pub fn opOf(g: *const Graph, id: NodeId) Op {
        return g.ops.items[@backingInt(id)];
    }

    pub fn inputsOf(g: *const Graph, id: NodeId) []const NodeId {
        const s = g.spans.items[@backingInt(id)];
        return g.inputs.items[s.in_start..][0..s.in_len];
    }

    pub fn optsOf(g: *const Graph, id: NodeId) []const Opt {
        const s = g.spans.items[@backingInt(id)];
        return g.opts.items[s.opt_start..][0..s.opt_len];
    }

    pub fn opt(g: *const Graph, id: NodeId, key: Key) ?Value {
        for (g.optsOf(id)) |o| if (o.key == key) return o.value;
        return null;
    }

    // ---- private ----

    const Spans = struct { in_start: u32, in_len: u32, opt_start: u32, opt_len: u32 };

    fn isEmpty(g: *const Graph, id: NodeId) bool {
        return g.opOf(id) == .empty;
    }

    /// The result when `empty` decides it, else null.
    fn fold(g: *Graph, arena: Allocator, op: Op, inputs: []const NodeId) Allocator.Error!?NodeId {
        switch (op) {
            .@"and" => for (inputs) |i| if (g.isEmpty(i)) return try g.emptyNode(arena),
            .@"or" => {
                for (inputs) |i| if (!g.isEmpty(i)) return null;
                return try g.emptyNode(arena);
            },
            .not => {
                if (g.isEmpty(inputs[0])) return inputs[0];
                if (g.isEmpty(inputs[1])) return inputs[0];
            },
            .size => if (g.isEmpty(inputs[0])) return inputs[0],
            else => {},
        }
        return null;
    }

    fn emptyNode(g: *Graph, arena: Allocator) Allocator.Error!NodeId {
        return g.node(arena, .empty, &.{}, &.{});
    }

    fn flatten(
        g: *Graph,
        arena: Allocator,
        op: Op,
        inputs: []const NodeId,
    ) Allocator.Error![]const NodeId {
        if (op != .@"and" and op != .@"or") return inputs;
        var out: std.ArrayList(NodeId) = .empty;
        for (inputs) |i| {
            if (op == .@"or" and g.isEmpty(i)) continue;
            const parts: []const NodeId = if (g.opOf(i) == op) g.inputsOf(i) else &.{i};
            for (parts) |p| {
                if (std.mem.indexOfScalar(NodeId, out.items, p) == null) try out.append(arena, p);
            }
        }
        assert(out.items.len >= 1);
        return out.items;
    }
};

fn optLess(_: void, a: Opt, b: Opt) bool {
    return @backingInt(a.key) < @backingInt(b.key);
}

/// The bytes that identify a node: op, inputs, then each option's key, tag and payload.
fn nodeKey(
    arena: Allocator,
    op: Op,
    inputs: []const NodeId,
    opts: []const Opt,
) Allocator.Error![]const u8 {
    assert(std.sort.isSorted(Opt, opts, {}, optLess));
    var b: std.ArrayList(u8) = .empty;
    try b.append(arena, @backingInt(op));
    for (inputs) |i| try b.appendSlice(arena, std.mem.asBytes(&@backingInt(i)));
    try b.append(arena, 0xff);
    for (opts) |o| {
        try b.append(arena, @backingInt(o.key));
        try b.append(arena, @backingInt(std.meta.activeTag(o.value)));
        switch (o.value) {
            .len => |l| {
                try b.appendSlice(arena, std.mem.asBytes(&l.um.coef));
                try b.appendSlice(arena, std.mem.asBytes(&l.um.exp));
                try b.appendSlice(arena, std.mem.asBytes(&l.dbu.coef));
                try b.appendSlice(arena, std.mem.asBytes(&l.dbu.exp));
            },
            .area => |a| {
                try b.appendSlice(arena, std.mem.asBytes(&a.coef));
                try b.appendSlice(arena, std.mem.asBytes(&a.exp));
            },
            .int => |v| try b.appendSlice(arena, std.mem.asBytes(&v)),
            .flag => |v| try b.append(arena, @intFromBool(v)),
            .name => |n| try b.appendSlice(arena, std.mem.asBytes(&@backingInt(n))),
        }
    }
    assert(b.items.len >= 2 + 4 * inputs.len);
    return b.items;
}

/// A named layer. `aliases`: the source's other names for it.
pub const Layer = struct {
    name: Name,
    expr: NodeId,
    purpose: []const u8 = "",
    aliases: []const Name = &.{},
};

/// A check applies when switch `name` has one of `values`.
pub const Cond = struct { name: Name, values: []const Name };

/// A rule: an id, the check graph's root, and when it applies.
pub const Check = struct {
    id: []const u8,
    stage: schema.Stage,
    message: []const u8,
    expr: NodeId,
    condition: []const Cond = &.{},
    /// Source path as supplied to the reader, empty for anonymous text.
    file: []const u8 = "",
    /// One-based defining statement line, zero for an unknown location.
    line: u32 = 0,
};

/// One connectivity statement (`schema.ConnectKind`). `hard`, `soft`: `a` and `b` are layers
/// (`soft`: `a` the upper), `via` a cut layer joining them or null; `global`: layer `a`, net
/// name `b`; `label`: layer `a`, text layer `b`; `implicit`: net-name pattern `a`, cell
/// pattern `b`; `supply`: net-name pattern `a`, `power` or `ground` as `b`. `via` is null for
/// every kind but `hard`.
pub const Connect = struct {
    a: Name,
    b: Name,
    via: ?Name,
    kind: schema.ConnectKind = .hard,
    line: u32 = 0,
};

pub const Pair = struct { key: []const u8, value: []const u8 };

/// A device recognition rule. `name` is the SPICE model or subcircuit it extracts to;
/// `seed` the layer whose shapes are the devices; `terminals` map each of `class`'s
/// terminals to the layer it connects through; `params` map each parameter to its
/// `schema.Measure` text. `class` null: a source that names no class (its `params` then
/// keep the source's own keys). `options` are recognition settings the deck states
/// (`strict`: S and D told apart; `sd`: the S/D recognition layer when it is not the S and
/// D terminal layer). All three lists keep the source order.
pub const Device = struct {
    name: []const u8,
    seed: Name,
    terminals: []const Pair,
    params: []const Pair,
    class: ?schema.DeviceClass = null,
    options: []const Pair = &.{},
};

pub const Switch = struct { name: Name, values: []const Name, default: Name };

/// One LVS compare setting (PLAN 4.3): `kind` applied to the device class or cell `class`
/// (a regular expression over cell names when `pattern`), with the kind's `args`
/// (`schema.CompareKind`). `circuit` is 1 or 2 for one netlist of the pair, 0 for both;
/// `line` is the source line it came from.
pub const Compare = struct {
    kind: schema.CompareKind,
    class: []const u8,
    args: []const []const u8 = &.{},
    pattern: bool = false,
    circuit: u8 = 0,
    line: u32 = 0,
    condition: []const Cond = &.{},
};

/// ERC net fact: nets whose label matches `pattern` (`*` globs) are `kind`, at `voltage` volts
/// when it is known.
pub const NetClass = struct { pattern: []const u8, kind: schema.NetKind, voltage: ?Decimal = null };

/// ERC device fact: the SPICE model `spice_name` takes at most `v_gate_max` on the gate and
/// `v_ds_max` across the channel, in volts; null when the PDK does not say.
pub const DeviceRating = struct {
    spice_name: []const u8,
    v_gate_max: ?Decimal = null,
    v_ds_max: ?Decimal = null,
};

/// One canonical rule set. Layer names are unique; every `ref` in the graph
/// names one of `layers`.
pub const Rules = struct {
    dbu_nm: Decimal,
    graph: Graph = .{},
    layers: std.ArrayList(Layer) = .empty,
    checks: std.ArrayList(Check) = .empty,
    connects: std.ArrayList(Connect) = .empty,
    devices: std.ArrayList(Device) = .empty,
    switches: std.ArrayList(Switch) = .empty,
    compare: std.ArrayList(Compare) = .empty,
    net_classes: std.ArrayList(NetClass) = .empty,
    device_ratings: std.ArrayList(DeviceRating) = .empty,
    /// The layout grid the checks assume, in nm; null when the source does not say.
    grid_nm: ?Decimal = null,

    pub fn init(dbu_nm: Decimal) Rules {
        return .{ .dbu_nm = dbu_nm };
    }
};

/// One report row. `line` is 0 when it is about no line.
pub const Entry = struct {
    severity: schema.Severity,
    code: schema.Code,
    rule: []const u8,
    line: u32,
    message: []const u8,
};

/// Everything a read or write has to say. Nothing is dropped without a row.
pub const Report = struct {
    arena: Allocator,
    entries: std.ArrayList(Entry) = .empty,

    pub fn init(arena: Allocator) Report {
        return .{ .arena = arena };
    }

    pub fn add(
        r: *Report,
        severity: schema.Severity,
        code: schema.Code,
        line: u32,
        comptime fmt: []const u8,
        args: anytype,
    ) Allocator.Error!void {
        const msg = try r.arena.print(fmt, args);
        try r.entries.append(
            r.arena,
            .{ .severity = severity, .code = code, .rule = "", .line = line, .message = msg },
        );
    }

    pub fn hasErrors(r: *const Report) bool {
        for (r.entries.items) |e| if (e.severity == .@"error") return true;
        return false;
    }

    /// Rows by line, stable: the order a reader of the source meets them.
    pub fn sortByLine(r: *Report) void {
        std.mem.sort(Entry, r.entries.items, {}, entryLess);
    }

    /// `severity[code]: line N: rule: message`, one row per line.
    pub fn print(r: *const Report, w: *std.Io.Writer) std.Io.Writer.Error!void {
        for (r.entries.items) |e| {
            try w.print("{t}[{t}]: ", .{ e.severity, e.code });
            if (e.line > 0) try w.print("line {d}: ", .{e.line});
            if (e.rule.len > 0) try w.print("{s}: ", .{e.rule});
            try w.print("{s}\n", .{e.message});
        }
    }
};

fn entryLess(_: void, a: Entry, b: Entry) bool {
    return a.line < b.line;
}

test "nodes are hash-consed and fold empty" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var g: Graph = .{};
    const a = try g.node(
        arena,
        .gds,
        &.{},
        &.{
            .{ .key = .datatype, .value = .{ .int = 20 } },
            .{ .key = .layer, .value = .{ .int = 68 } },
        },
    );
    const a2 = try g.node(
        arena,
        .gds,
        &.{},
        &.{
            .{ .key = .layer, .value = .{ .int = 68 } },
            .{ .key = .datatype, .value = .{ .int = 20 } },
        },
    );
    try std.testing.expectEqual(a, a2);
    const b = try g.ref(arena, try g.intern(arena, "met2"));
    const e = try g.node(arena, .empty, &.{}, &.{});
    const ab = try g.node(arena, .@"or", &.{ a, b }, &.{});
    try std.testing.expectEqual(ab, try g.node(arena, .@"or", &.{ a, e, ab, b }, &.{}));
    try std.testing.expectEqual(a, try g.node(arena, .@"or", &.{ a, e }, &.{}));
    try std.testing.expectEqual(e, try g.node(arena, .@"and", &.{ a, e }, &.{}));
    try std.testing.expectEqual(a, try g.node(arena, .not, &.{ a, e }, &.{}));
    try std.testing.expectEqual(@as(usize, 2), g.inputsOf(ab).len);
    try std.testing.expectEqualStrings("met2", g.str(g.opt(b, .what).?.name));
}
