//! The `rules` dialect: canonical rules ↔ LayoutRack's own JSON, lossless
//! both ways. `parse(write(r))` gives `r` again, and `write` is
//! deterministic, so writing twice gives the same bytes.
//!
//! Form: `{"format": "layoutrack-rules", "version": 1, "dbu_nm", "layers",
//! "checks", "connects", "devices", "stack", "switches", "compare"}`. An expression is a
//! tree: a named layer by its name, an op as `[op, inputs..., positional
//! options..., {options}]` (`schema.info`). Lengths and areas are exact
//! decimal strings in µm and µm² (`"0.14"`, `"0.2+1dbu"`). Each check also
//! carries `view` (kind, layers, value, options with lengths in nm where
//! exact), which is derived from `expr` and ignored on reading.
//!
//! Cites: docs/dev/PLAN.md 4.5 (the summary view); README "Dialects" (`rules`).
//!
//! Contents:
//! - `pub fn write(w: *std.Io.Writer, rules: *const ir.Rules) std.Io.Writer.Error!void`
//! - `pub fn writeTable(w: *std.Io.Writer, rules: *const ir.Rules) std.Io.Writer.Error!void`
//! - `pub fn parse(arena: Allocator, text: []const u8,
//!   report: *ir.Report) Allocator.Error!?ir.Rules`
//! - `pub fn writeReport(w: *std.Io.Writer, report: *const ir.Report) std.Io.Writer.Error!void`

const std = @import("std");
const ir = @import("core/ir.zig");
const schema = @import("core/schema.zig");
const decimal = @import("core/decimal.zig");
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const J = std.json.Value;
const assert = std.debug.assert;

const format_name = "layoutrack-rules";

pub fn write(w: *Writer, rules: *const ir.Rules) Writer.Error!void {
    assert(rules.graph.ops.items.len == rules.graph.spans.items.len);
    const g = &rules.graph;
    try w.print(
        "{{\"format\":\"{s}\",\"version\":1,\"dbu_nm\":{f},\n\"layers\":[",
        .{ format_name, rules.dbu_nm },
    );
    for (rules.layers.items, 0..) |l, i| {
        try w.writeAll(if (i == 0) "\n{\"name\":" else ",\n{\"name\":");
        try str(w, g.str(l.name));
        try w.writeAll(",\"expr\":");
        try expr(w, g, l.expr, 0);
        try w.writeAll(",\"purpose\":");
        try str(w, l.purpose);
        try w.writeAll(",\"aliases\":");
        try names(w, g, l.aliases);
        try w.writeByte('}');
    }
    try w.writeAll("],\n\"checks\":[");
    for (rules.checks.items, 0..) |c, i| {
        try w.writeAll(if (i == 0) "\n" else ",\n");
        try check(w, g, c);
    }
    try w.writeAll("],\n\"connects\":[");
    for (rules.connects.items, 0..) |c, i| {
        try w.writeAll(if (i == 0) "\n{\"a\":" else ",\n{\"a\":");
        try str(w, g.str(c.a));
        try w.writeAll(",\"b\":");
        try str(w, g.str(c.b));
        try w.writeAll(",\"via\":");
        if (c.via) |v| try str(w, g.str(v)) else try w.writeAll("null");
        try w.print(",\"kind\":\"{t}\",\"line\":{d}}}", .{ c.kind, c.line });
    }
    try w.writeAll("],\n\"devices\":[");
    for (rules.devices.items, 0..) |d, i| try device(w, g, d, i);
    try w.writeAll("],\n\"stack\":null,\n\"switches\":[");
    for (rules.switches.items, 0..) |s, i| {
        try w.writeAll(if (i == 0) "\n{\"name\":" else ",\n{\"name\":");
        try str(w, g.str(s.name));
        try w.writeAll(",\"values\":");
        try names(w, g, s.values);
        try w.writeAll(",\"default\":");
        try str(w, g.str(s.default));
        try w.writeByte('}');
    }
    try w.writeAll("],\n\"compare\":[");
    for (rules.compare.items, 0..) |c, i| {
        try w.writeAll(if (i == 0) "\n" else ",\n");
        try compareRow(w, g, c);
    }
    try w.writeAll("],\n\"net_classes\":[");
    for (rules.net_classes.items, 0..) |n, i| {
        try w.writeAll(if (i == 0) "\n{\"pattern\":" else ",\n{\"pattern\":");
        try str(w, n.pattern);
        try w.print(",\"kind\":\"{t}\",\"voltage\":", .{n.kind});
        try volts(w, n.voltage);
        try w.writeByte('}');
    }
    try w.writeAll("],\n\"device_ratings\":[");
    for (rules.device_ratings.items, 0..) |d, i| {
        try w.writeAll(if (i == 0) "\n{\"spice_name\":" else ",\n{\"spice_name\":");
        try str(w, d.spice_name);
        try w.writeAll(",\"v_gate_max\":");
        try volts(w, d.v_gate_max);
        try w.writeAll(",\"v_ds_max\":");
        try volts(w, d.v_ds_max);
        try w.writeByte('}');
    }
    try w.writeAll("],\n\"grid_nm\":");
    try volts(w, rules.grid_nm);
    try w.writeAll("}\n");
}

/// The node whose `value` is the rule's number. A `with_angle` filter (the angle is a
/// direction, not a limit), a `with_area` of zero ("not empty") and the edge pair
/// conversions are looked through to the measurement below; any other root is its own.
fn rowRoot(g: *const ir.Graph, root: ir.NodeId) ir.NodeId {
    var e = root;
    // Bounded by the graph depth: each step moves to an input, ending at a node not looked through.
    while (true) {
        const through = switch (g.opOf(e)) {
            .with_angle, .to_region, .first, .second => true,
            .with_area => if (g.opt(e, .value)) |v| switch (v) {
                .area => |a| a.isZero(),
                else => false,
            } else false,
            else => false,
        };
        if (!through) return e;
        e = g.inputsOf(e)[0];
    }
}

/// `{"<rule id>": value, ...}`: the first value of each id, in nm (or nm²)
/// where exact, as the Python `Rules.table()` gives it. A filter's own angle or an
/// empty-area test is not the value (`rowRoot`); a rule that is a derived layer has none.
pub fn writeTable(w: *Writer, rules: *const ir.Rules) Writer.Error!void {
    const g = &rules.graph;
    try w.writeByte('{');
    var n: usize = 0;
    for (rules.checks.items, 0..) |c, i| {
        const first = for (rules.checks.items[0..i]) |p| {
            if (std.mem.eql(u8, p.id, c.id)) break false;
        } else true;
        if (!first) continue;
        try w.writeAll(if (n == 0) "\n" else ",\n");
        try str(w, c.id);
        try w.writeByte(':');
        const v = g.opt(rowRoot(g, c.expr), .value);
        if (v) |x| try viewValue(w, g, x) else try w.writeAll("null");
        n += 1;
    }
    assert(n <= rules.checks.items.len);
    try w.writeAll("}\n");
}

/// The rules `text` holds, or null when it is not a document of this
/// form. A part that cannot be read is an `unknown_construct` row and is
/// left out.
pub fn parse(arena: Allocator, text: []const u8, report: *ir.Report) Allocator.Error!?ir.Rules {
    const root = std.json.parseFromSliceLeaky(
        J,
        arena,
        text,
        .{ .parse_numbers = false },
    ) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            try report.add(.@"error", .unknown_construct, 0, "not valid JSON: {t}", .{e});
            return null;
        },
    };
    const top = if (root == .object) root.object else {
        try report.add(.@"error", .unknown_construct, 0, "the top level must be an object", .{});
        return null;
    };
    const fmt_ok = if (top.get("format")) |f| f == .string and std.mem.eql(
        u8,
        f.string,
        format_name,
    ) else false;
    const ver_ok = if (top.get("version")) |v| v == .number_string and std.mem.eql(
        u8,
        v.number_string,
        "1",
    ) else false;
    if (!fmt_ok or !ver_ok) {
        try report.add(
            .@"error",
            .unknown_construct,
            0,
            "not a {s} document of version 1",
            .{format_name},
        );
        return null;
    }
    const dbu = if (top.get("dbu_nm")) |d| (if (d == .number_string) decimal.Decimal.parse(
        d.number_string,
    ) else null) else null;
    var p: Parser = .{
        .arena = arena,
        .report = report,
        .rules = .init(dbu orelse decimal.Decimal.fromInt(1)),
    };
    if (dbu == null) try p.bad("dbu_nm must be a number", .{});
    for (try p.list(top, "layers")) |v| try p.layer(v);
    for (try p.list(top, "checks")) |v| try p.check(v);
    for (try p.list(top, "connects")) |v| try p.connect(v);
    for (try p.list(top, "devices")) |v| try p.device(v);
    for (try p.list(top, "switches")) |v| try p.switchRow(v);
    for (try p.list(top, "compare")) |v| try p.compareRow(v);
    for (try p.list(top, "net_classes")) |v| try p.netClass(v);
    for (try p.list(top, "device_ratings")) |v| try p.deviceRating(v);
    switch (try p.volts(top, "grid_nm", "rules")) {
        .some => |d| p.rules.grid_nm = d,
        else => {},
    }
    assert(p.rules.graph.ops.items.len == p.rules.graph.spans.items.len);
    return p.rules;
}

/// `[{"severity", "code", "rule", "line", "message"}, ...]`, one row per line.
pub fn writeReport(w: *Writer, report: *const ir.Report) Writer.Error!void {
    try w.writeByte('[');
    for (report.entries.items, 0..) |e, i| {
        try w.print("{s}{{\"severity\":\"{t}\",\"code\":\"{t}\",\"rule\":", .{
            if (i == 0) "\n" else ",\n", e.severity, e.code,
        });
        try str(w, e.rule);
        try w.print(",\"line\":{d},\"message\":", .{e.line});
        try str(w, e.message);
        try w.writeByte('}');
    }
    try w.writeAll("]\n");
}

// ---- private ----

fn str(w: *Writer, s: []const u8) Writer.Error!void {
    try w.print("{f}", .{std.json.fmt(s, .{})});
}

/// A volt value: a decimal string, or null.
fn volts(w: *Writer, v: ?decimal.Decimal) Writer.Error!void {
    if (v) |d| try w.print("\"{f}\"", .{d}) else try w.writeAll("null");
}

fn names(w: *Writer, g: *const ir.Graph, ns: []const ir.Name) Writer.Error!void {
    try w.writeByte('[');
    for (ns, 0..) |n, i| {
        if (i > 0) try w.writeByte(',');
        try str(w, g.str(n));
    }
    try w.writeByte(']');
}

/// One node as a tree. Asserts the tree is under `Graph.depth_max` deep.
// tidy: allow-fn(recursion) depth bound: Graph.depth_max, asserted on entry
fn expr(w: *Writer, g: *const ir.Graph, id: ir.NodeId, depth: u32) Writer.Error!void {
    assert(depth < ir.Graph.depth_max);
    const op = g.opOf(id);
    if (op == .ref) return str(w, g.str(g.opt(id, .what).?.name));
    try w.print("[\"{t}\"", .{op});
    for (g.inputsOf(id)) |i| {
        try w.writeByte(',');
        try expr(w, g, i, depth + 1);
    }
    const pos = schema.info(op).positional;
    for (pos) |k| {
        try w.writeByte(',');
        try value(w, g, g.opt(id, k).?);
    }
    var n: usize = 0;
    for (g.optsOf(id)) |o| {
        if (std.mem.indexOfScalar(schema.Key, pos, o.key) != null) continue;
        try w.writeAll(if (n == 0) ",{" else ",");
        try w.print("\"{t}\":", .{o.key});
        try value(w, g, o.value);
        n += 1;
    }
    if (n > 0) try w.writeByte('}');
    try w.writeByte(']');
}

fn value(w: *Writer, g: *const ir.Graph, v: ir.Value) Writer.Error!void {
    switch (v) {
        .len => |l| try w.print("\"{f}\"", .{l}),
        .area => |a| try w.print("\"{f}\"", .{a}),
        .int => |i| try w.print("{d}", .{i}),
        .flag => |f| try w.writeAll(if (f) "true" else "false"),
        .name => |n| try str(w, g.str(n)),
    }
}

/// As `value`, but lengths in nm and areas in nm² when that is exact.
fn viewValue(w: *Writer, g: *const ir.Graph, v: ir.Value) Writer.Error!void {
    switch (v) {
        .len => |l| if (l.plain() and l.um.shift(3).toInt() != null) {
            try w.print("{d}", .{l.um.shift(3).toInt().?});
        } else try w.print("\"{f}\"", .{l}),
        .area => |a| if (a.shift(6).toInt()) |i| try w.print("{d}", .{i}) else try w.print(
            "\"{f}\"",
            .{a},
        ),
        else => try value(w, g, v),
    }
}

fn check(w: *Writer, g: *const ir.Graph, c: ir.Check) Writer.Error!void {
    assert(@backingInt(c.expr) < g.ops.items.len);
    try w.writeAll("{\"id\":");
    try str(w, c.id);
    try w.print(",\"stage\":\"{t}\",\"message\":", .{c.stage});
    try str(w, c.message);
    try w.writeAll(",\"source\":[");
    try str(w, c.file);
    try w.print(",{d}]", .{c.line});
    try w.writeAll(",\"expr\":");
    try expr(w, g, c.expr, 0);
    try w.writeAll(",\"condition\":");
    try conditions(w, g, c.condition);
    try w.print(",\"view\":{{\"kind\":\"{t}\",\"layers\":[", .{g.opOf(c.expr)});
    for (g.inputsOf(c.expr), 0..) |i, n| {
        if (n > 0) try w.writeByte(',');
        try str(w, if (g.opOf(i) == .ref) g.str(g.opt(i, .what).?.name) else "");
    }
    try w.writeAll("],\"value\":");
    if (g.opt(rowRoot(g, c.expr), .value)) |v| try viewValue(w, g, v) else try w.writeAll("null");
    try w.writeAll(",\"options\":{");
    var n: usize = 0;
    for (g.optsOf(c.expr)) |o| {
        if (o.key == .value) continue;
        if (n > 0) try w.writeByte(',');
        try w.print("\"{t}\":", .{o.key});
        try viewValue(w, g, o.value);
        n += 1;
    }
    try w.writeAll("}}}");
}

fn conditions(w: *Writer, g: *const ir.Graph, conds: []const ir.Cond) Writer.Error!void {
    try w.writeByte('[');
    for (conds, 0..) |cond, i| {
        try w.writeAll(if (i == 0) "[" else ",[");
        try str(w, g.str(cond.name));
        try w.writeByte(',');
        try names(w, g, cond.values);
        try w.writeByte(']');
    }
    try w.writeByte(']');
}

/// `{"kind", "class", "args", "pattern", "circuit", "line", "condition"}`.
fn compareRow(w: *Writer, g: *const ir.Graph, c: ir.Compare) Writer.Error!void {
    assert(c.circuit <= 2);
    try w.print("{{\"kind\":\"{t}\",\"class\":", .{c.kind});
    try str(w, c.class);
    try w.writeAll(",\"args\":[");
    for (c.args, 0..) |a, i| {
        if (i > 0) try w.writeByte(',');
        try str(w, a);
    }
    try w.print("],\"pattern\":{},\"circuit\":{d},\"line\":{d},\"condition\":", .{
        c.pattern, c.circuit, c.line,
    });
    try conditions(w, g, c.condition);
    try w.writeByte('}');
}

fn device(w: *Writer, g: *const ir.Graph, d: ir.Device, i: usize) Writer.Error!void {
    std.debug.assert(@backingInt(d.seed) < g.names.count());
    try w.writeAll(if (i == 0) "\n{\"name\":" else ",\n{\"name\":");
    try str(w, d.name);
    try w.writeAll(",\"seed\":");
    try str(w, g.str(d.seed));
    inline for (.{ .{ "terminals", d.terminals }, .{ "params", d.params } }) |part| {
        try w.print(",\"{s}\":{{", .{part[0]});
        for (part[1], 0..) |p, n| {
            if (n > 0) try w.writeByte(',');
            try str(w, p.key);
            try w.writeByte(':');
            try str(w, p.value);
        }
        try w.writeByte('}');
    }
    try w.writeAll(",\"class\":");
    if (d.class) |c| try w.print("\"{t}\"", .{c}) else try w.writeAll("null");
    try w.writeAll(",\"options\":{");
    for (d.options, 0..) |p, n| {
        if (n > 0) try w.writeByte(',');
        try str(w, p.key);
        try w.writeByte(':');
        try str(w, p.value);
    }
    try w.writeAll("}}");
}

const Volts = union(enum) { none, bad, some: decimal.Decimal };

const Parser = struct {
    arena: Allocator,
    report: *ir.Report,
    rules: ir.Rules,

    fn bad(p: *Parser, comptime fmt: []const u8, args: anytype) Allocator.Error!void {
        try p.report.add(.@"error", .unknown_construct, 0, fmt, args);
    }

    fn list(p: *Parser, obj: std.json.ObjectMap, key: []const u8) Allocator.Error![]const J {
        const v = obj.get(key) orelse return &.{};
        if (v == .array) return v.array.items;
        try p.bad("'{s}' must be a list", .{key});
        return &.{};
    }

    fn text(p: *Parser, obj: std.json.ObjectMap, key: []const u8) Allocator.Error!?[]const u8 {
        if (obj.get(key)) |v| if (v == .string) return v.string;
        try p.bad("'{s}' must be a string", .{key});
        return null;
    }

    fn nameList(p: *Parser, v: ?J) Allocator.Error!?[]const ir.Name {
        const items = if (v) |x| (if (x == .array) x.array.items else null) else &.{};
        var out: std.ArrayList(ir.Name) = .empty;
        for (items orelse return null) |s| {
            if (s != .string) return null;
            try out.append(p.arena, try p.rules.graph.intern(p.arena, s.string));
        }
        return out.items;
    }

    fn layer(p: *Parser, v: J) Allocator.Error!void {
        if (v != .object) return p.bad("a layer must be an object", .{});
        const name = try p.text(v.object, "name") orelse return;
        const e = v.object.get("expr") orelse return p.bad("layer '{s}' has no expr", .{name});
        const node = try p.tree(e, 0) orelse return;
        const purpose = if (v.object.get(
            "purpose",
        )) |x| (if (x == .string) x.string else "") else "";
        const aliases = try p.nameList(v.object.get("aliases")) orelse return p.bad(
            "layer '{s}': aliases must be strings",
            .{name},
        );
        const n = try p.rules.graph.intern(p.arena, name);
        try p.rules.layers.append(
            p.arena,
            .{ .name = n, .expr = node, .purpose = purpose, .aliases = aliases },
        );
        assert(p.rules.layers.items.len > 0);
    }

    fn check(p: *Parser, v: J) Allocator.Error!void {
        if (v != .object) return p.bad("a check must be an object", .{});
        const id = try p.text(v.object, "id") orelse return;
        const stage_text = try p.text(v.object, "stage") orelse return;
        const stage = std.meta.stringToEnum(schema.Stage, stage_text) orelse return p.bad(
            "check '{s}': unknown stage '{s}'",
            .{ id, stage_text },
        );
        const message = if (v.object.get(
            "message",
        )) |x| (if (x == .string) x.string else "") else "";
        const e = v.object.get("expr") orelse return p.bad("check '{s}' has no expr", .{id});
        const node = try p.tree(e, 0) orelse return;
        const conds = try p.conditions(v.object.get("condition"), id) orelse return;
        var file: []const u8 = "";
        var line: u32 = 0;
        if (v.object.get("source")) |src| {
            const why = "check '{s}': source must be [file, unsigned 32-bit line]";
            if (src != .array or src.array.items.len != 2) return p.bad(why, .{id});
            const f, const n = src.array.items[0..2].*;
            if (f != .string or n != .number_string) return p.bad(why, .{id});
            file = f.string;
            line = std.fmt.parseInt(u32, n.number_string, 10) catch return p.bad(why, .{id});
        }
        try p.rules.checks.append(
            p.arena,
            .{
                .id = id,
                .stage = stage,
                .message = message,
                .expr = node,
                .condition = conds,
                .file = file,
                .line = line,
            },
        );
        assert(p.rules.checks.items.len > 0);
    }

    /// `[[switch, [values]], ...]`; null after a row naming `what`.
    fn conditions(p: *Parser, cv: ?J, what: []const u8) Allocator.Error!?[]const ir.Cond {
        var conds: std.ArrayList(ir.Cond) = .empty;
        for (if (cv != null and cv.? == .array) cv.?.array.items else &.{}) |c| {
            const is_pair = c == .array and c.array.items.len == 2 and c.array.items[0] == .string;
            const pair = if (is_pair) c.array.items else {
                try p.bad("'{s}': a condition is [switch, [values]]", .{what});
                return null;
            };
            const values = try p.nameList(pair[1]) orelse {
                try p.bad("'{s}': condition values must be strings", .{what});
                return null;
            };
            try conds.append(
                p.arena,
                .{ .name = try p.rules.graph.intern(p.arena, pair[0].string), .values = values },
            );
        }
        assert(conds.items.len <= if (cv) |x| (if (x == .array) x.array.items.len else 0) else 0);
        return conds.items;
    }

    fn compareRow(p: *Parser, v: J) Allocator.Error!void {
        if (v != .object) return p.bad("a compare setting must be an object", .{});
        const o = v.object;
        const kind_text = try p.text(o, "kind") orelse return;
        const kind = std.meta.stringToEnum(schema.CompareKind, kind_text) orelse return p.bad(
            "unknown compare kind '{s}'",
            .{kind_text},
        );
        const class = try p.text(o, "class") orelse return;
        var args: std.ArrayList([]const u8) = .empty;
        const av = o.get("args");
        for (if (av != null and av.? == .array) av.?.array.items else &.{}) |a| {
            if (a != .string) return p.bad("compare '{s}': args must be strings", .{class});
            try args.append(p.arena, a.string);
        }
        const pattern = if (o.get("pattern")) |x| x == .bool and x.bool else false;
        const circuit = try p.small(o, "circuit", 2) orelse return;
        const line = try p.small(o, "line", std.math.maxInt(u32)) orelse return;
        const conds = try p.conditions(o.get("condition"), class) orelse return;
        try p.rules.compare.append(p.arena, .{
            .kind = kind,
            .class = class,
            .args = args.items,
            .pattern = pattern,
            .circuit = @intCast(circuit),
            .line = @intCast(line),
            .condition = conds,
        });
        assert(p.rules.compare.items.len > 0);
    }

    /// A volt value: a decimal string is `Volts.some`, JSON null or absent `Volts.none`; a row
    /// and `Volts.bad` for anything else.
    fn volts(
        p: *Parser,
        o: std.json.ObjectMap,
        key: []const u8,
        what: []const u8,
    ) Allocator.Error!Volts {
        const v = o.get(key) orelse return .none;
        if (v == .null) return .none;
        if (v == .string) if (decimal.Decimal.parse(v.string)) |d| return .{ .some = d };
        try p.bad("{s}: '{s}' must be a decimal string or null", .{ what, key });
        return .bad;
    }

    fn netClass(p: *Parser, v: J) Allocator.Error!void {
        if (v != .object) return p.bad("a net class must be an object", .{});
        const pattern = try p.text(v.object, "pattern") orelse return;
        const kind_text = try p.text(v.object, "kind") orelse return;
        const kind = std.meta.stringToEnum(schema.NetKind, kind_text) orelse
            return p.bad("net class '{s}': unknown kind '{s}'", .{ pattern, kind_text });
        const voltage = switch (try p.volts(v.object, "voltage", pattern)) {
            .bad => return,
            .none => null,
            .some => |d| d,
        };
        try p.rules.net_classes.append(
            p.arena,
            .{ .pattern = pattern, .kind = kind, .voltage = voltage },
        );
    }

    fn deviceRating(p: *Parser, v: J) Allocator.Error!void {
        if (v != .object) return p.bad("a device rating must be an object", .{});
        const name = try p.text(v.object, "spice_name") orelse return;
        var limits: [2]?decimal.Decimal = undefined;
        for (&limits, [_][]const u8{ "v_gate_max", "v_ds_max" }) |*slot, key| {
            slot.* = switch (try p.volts(v.object, key, name)) {
                .bad => return,
                .none => null,
                .some => |d| d,
            };
        }
        try p.rules.device_ratings.append(
            p.arena,
            .{ .spice_name = name, .v_gate_max = limits[0], .v_ds_max = limits[1] },
        );
    }

    /// A whole number from 0 to `max` (0 when absent); null after a row.
    fn small(p: *Parser, o: std.json.ObjectMap, key: []const u8, max: u32) Allocator.Error!?u32 {
        const x = o.get(key) orelse return 0;
        if (x == .number_string) if (std.fmt.parseInt(u32, x.number_string, 10)) |n| {
            if (n <= max) return n;
        } else |_| {};
        try p.bad("'{s}' must be a whole number up to {d}", .{ key, max });
        return null;
    }

    fn connect(p: *Parser, v: J) Allocator.Error!void {
        if (v != .object) return p.bad("a connect must be an object", .{});
        const a = try p.text(v.object, "a") orelse return;
        const b = try p.text(v.object, "b") orelse return;
        const via: ?ir.Name = if (v.object.get("via")) |x| switch (x) {
            .string => |s| try p.rules.graph.intern(p.arena, s),
            else => null,
        } else null;
        const kind_text = if (v.object.get("kind")) |x|
            (if (x == .string) x.string else "")
        else
            "hard";
        const kind = std.meta.stringToEnum(schema.ConnectKind, kind_text) orelse return p.bad(
            "connect '{s}'-'{s}': unknown kind '{s}'",
            .{ a, b, kind_text },
        );
        std.debug.assert(std.mem.eql(u8, @tagName(kind), kind_text));
        const g = &p.rules.graph;
        try p.rules.connects.append(p.arena, .{
            .a = try g.intern(p.arena, a),
            .b = try g.intern(p.arena, b),
            .via = via,
            .kind = kind,
            .line = try p.small(v.object, "line", std.math.maxInt(u32)) orelse return,
        });
    }

    fn device(p: *Parser, v: J) Allocator.Error!void {
        if (v != .object) return p.bad("a device must be an object", .{});
        const name = try p.text(v.object, "name") orelse return;
        const seed = try p.text(v.object, "seed") orelse return;
        const terminals = try p.pairs(v.object.get("terminals")) orelse return p.bad(
            "device '{s}': terminals must map strings",
            .{name},
        );
        const params = try p.pairs(v.object.get("params")) orelse return p.bad(
            "device '{s}': params must map strings",
            .{name},
        );
        const options = try p.pairs(v.object.get("options")) orelse return p.bad(
            "device '{s}': options must map strings",
            .{name},
        );
        const class: ?schema.DeviceClass = if (v.object.get("class")) |x| switch (x) {
            .null => null,
            .string => |c| std.meta.stringToEnum(schema.DeviceClass, c) orelse return p.bad(
                "device '{s}': unknown class '{s}'",
                .{ name, c },
            ),
            else => return p.bad("device '{s}': class must be a string or null", .{name}),
        } else null;
        const s = try p.rules.graph.intern(p.arena, seed);
        try p.rules.devices.append(p.arena, .{
            .name = name,
            .seed = s,
            .terminals = terminals,
            .params = params,
            .class = class,
            .options = options,
        });
        assert(p.rules.devices.items.len > 0);
    }

    fn pairs(p: *Parser, v: ?J) Allocator.Error!?[]const ir.Pair {
        const obj = if (v) |x| (if (x == .object) x.object else return null) else return &.{};
        var out: std.ArrayList(ir.Pair) = .empty;
        for (obj.keys(), obj.values()) |k, x| {
            if (x != .string) return null;
            try out.append(p.arena, .{ .key = k, .value = x.string });
        }
        return out.items;
    }

    fn switchRow(p: *Parser, v: J) Allocator.Error!void {
        if (v != .object) return p.bad("a switch must be an object", .{});
        const name = try p.text(v.object, "name") orelse return;
        const default = try p.text(v.object, "default") orelse return;
        const values = try p.nameList(v.object.get("values")) orelse return p.bad(
            "switch '{s}': values must be strings",
            .{name},
        );
        const g = &p.rules.graph;
        try p.rules.switches.append(
            p.arena,
            .{
                .name = try g.intern(p.arena, name),
                .values = values,
                .default = try g.intern(p.arena, default),
            },
        );
        assert(p.rules.switches.items.len > 0);
    }

    /// A node from its tree form; null after a row.
    // tidy: allow-fn(recursion) depth bound: Graph.depth_max, checked on entry
    fn tree(p: *Parser, v: J, depth: u32) Allocator.Error!?ir.NodeId {
        const g = &p.rules.graph;
        if (depth >= ir.Graph.depth_max) {
            try p.bad("an expression nests deeper than {d}", .{ir.Graph.depth_max});
            return null;
        }
        if (v == .string) return try g.ref(p.arena, try g.intern(p.arena, v.string));
        const is_op = v == .array and v.array.items.len > 0 and v.array.items[0] == .string;
        const items = if (is_op) v.array.items else {
            try p.bad("an expression is a layer name or [op, ...]", .{});
            return null;
        };
        for (schema.erc_later) |name| if (std.mem.eql(u8, name, items[0].string)) {
            try p.report.add(
                .@"error",
                .unsupported,
                0,
                "ERC check '{s}' is read and written in phase 7b",
                .{name},
            );
            return try g.node(p.arena, .unsupported, &.{}, &.{.{
                .key = .what,
                .value = .{ .name = try g.intern(p.arena, name) },
            }});
        };
        const op = schema.opByName(items[0].string) orelse {
            try p.bad("unknown op '{s}'", .{items[0].string});
            return null;
        };
        const in_info = schema.info(op);
        var rest = items[1..];
        var opts: std.ArrayList(ir.Opt) = .empty;
        if (rest.len > 0 and rest[rest.len - 1] == .object) {
            const obj = rest[rest.len - 1].object;
            rest = rest[0 .. rest.len - 1];
            for (obj.keys(), obj.values()) |k, x| {
                const key = schema.keyByName(k) orelse return p.badNode("unknown option '{s}'", k);
                try opts.append(
                    p.arena,
                    .{ .key = key, .value = try p.optValue(op, key, x) orelse return null },
                );
            }
        }
        if (rest.len < in_info.positional.len) return p.badNode(
            "'{s}' lacks its positional values",
            @tagName(op),
        );
        const npos = rest.len - in_info.positional.len;
        for (in_info.positional, rest[npos..]) |key, x| {
            try opts.append(
                p.arena,
                .{ .key = key, .value = try p.optValue(op, key, x) orelse return null },
            );
        }
        const max_ok = in_info.inputs_max == schema.inputs_max_any or npos <= in_info.inputs_max;
        if (npos < in_info.inputs_min or !max_ok) return p.badNode(
            "'{s}' has the wrong number of inputs",
            @tagName(op),
        );
        if (schema.problem(op, opts.items)) |why| {
            try p.invalid(op, why);
            return null;
        }
        var inputs: std.ArrayList(ir.NodeId) = .empty;
        for (rest[0..npos]) |x| try inputs.append(
            p.arena,
            try p.tree(x, depth + 1) orelse return null,
        );
        assert(inputs.items.len == npos);
        return try g.node(p.arena, op, inputs.items, opts.items);
    }

    /// An `invalid` row for a node that breaks `op`'s option contract.
    fn invalid(p: *Parser, op: schema.Op, why: schema.Problem) Allocator.Error!void {
        const arena = p.report.arena;
        switch (why) {
            .missing => |k| try p.report.add(.@"error", .invalid, 0, "'{t}' lacks its required " ++
                "option '{t}'", .{ op, k }),
            .forbidden => |k| {
                var keys: std.ArrayList(u8) = .empty;
                for (schema.allowed(op)) |a| try keys.print(arena, "{s}{t}", .{
                    if (keys.items.len == 0) "" else ", ", a,
                });
                try p.report.add(.@"error", .invalid, 0, "'{t}' does not take the option '{t}'; " ++
                    "it takes: {s}", .{ op, k, keys.items });
            },
        }
    }

    fn badNode(p: *Parser, comptime fmt: []const u8, arg: []const u8) Allocator.Error!?ir.NodeId {
        try p.bad(fmt, .{arg});
        return null;
    }

    fn optValue(p: *Parser, op: schema.Op, key: schema.Key, x: J) Allocator.Error!?ir.Value {
        const t = schema.keyType(op, key);
        const v: ?ir.Value = switch (t) {
            .length => if (x == .string) (if (decimal.Length.parse(x.string)) |l| .{
                .len = l,
            } else null) else null,
            .area => if (x == .string) (if (decimal.Decimal.parse(x.string)) |a| .{
                .area = a,
            } else null) else null,
            .int => if (x == .number_string) (if (std.fmt.parseInt(i64, x.number_string, 10)) |i| .{
                .int = i,
            } else |_| null) else null,
            .flag => if (x == .bool) .{ .flag = x.bool } else null,
            .name => if (x == .string) .{
                .name = try p.rules.graph.intern(p.arena, x.string),
            } else null,
        };
        if (v == null) try p.bad("option '{t}' of '{t}' must be a {t}", .{ key, op, t });
        if (v) |got| assert(switch (t) {
            .length => got == .len,
            .area => got == .area,
            .int => got == .int,
            .flag => got == .flag,
            .name => got == .name,
        });
        return v;
    }
};

test "a small rule set round-trips to the same bytes" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var r: ir.Rules = .init(decimal.Decimal.fromInt(5));
    const g = &r.graph;
    const met1 = try g.intern(arena, "met1");
    const gds = try g.node(
        arena,
        .gds,
        &.{},
        &.{
            .{ .key = .layer, .value = .{ .int = 68 } },
            .{ .key = .datatype, .value = .{ .int = 20 } },
        },
    );
    try r.layers.append(
        arena,
        .{ .name = met1, .expr = gds, .aliases = &.{try g.intern(arena, "metal1")} },
    );
    const l = decimal.Length{ .um = decimal.Decimal.parse("0.14").? };
    const sp = try g.node(arena, .space, &.{try g.ref(arena, met1)}, &.{
        .{ .key = .value, .value = .{ .len = l } },
        .{ .key = .touching_ok, .value = .{ .flag = true } },
        .{ .key = .metric, .value = .{ .name = try g.intern(arena, "euclidean") } },
    });
    const sw = try g.intern(arena, "drc_variant");
    const full = try g.intern(arena, "full");
    try r.checks.append(
        arena,
        .{
            .id = "met1.2",
            .stage = .drc,
            .message = "m",
            .expr = sp,
            .condition = &.{.{ .name = sw, .values = &.{full} }},
        },
    );
    try r.connects.append(arena, .{ .a = met1, .b = met1, .via = null });
    try r.switches.append(arena, .{ .name = sw, .values = &.{full}, .default = full });
    try r.devices.append(
        arena,
        .{
            .name = "nfet",
            .seed = met1,
            .terminals = &.{.{ .key = "t1", .value = "met1" }},
            .params = &.{.{ .key = "W", .value = "gate_width" }},
            .class = .mos4,
            .options = &.{.{ .key = "strict", .value = "true" }},
        },
    );
    try r.connects.append(arena, .{ .a = met1, .b = sw, .via = null, .kind = .global, .line = 7 });

    var a: Writer.Allocating = .init(arena);
    try write(&a.writer, &r);
    var report: ir.Report = .init(arena);
    const back = (try parse(arena, a.written(), &report)).?;
    try std.testing.expectEqual(@as(usize, 0), report.entries.items.len);
    var b: Writer.Allocating = .init(arena);
    try write(&b.writer, &back);
    try std.testing.expectEqualStrings(a.written(), b.written());
    try std.testing.expect(
        std.mem.indexOf(u8, a.written(), "[\"space\",\"met1\",{\"value\":\"0.14\"") != null,
    );
    try std.testing.expect(std.mem.indexOf(u8, a.written(), "\"value\":140,") != null);
    try std.testing.expect(std.mem.indexOf(u8, a.written(), "[\"gds\",68,20]") != null);
    try std.testing.expect(std.mem.indexOf(u8, a.written(), "\"kind\":\"global\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, a.written(), "\"class\":\"mos4\"") != null);
}

test "a node missing a required option, or with one its op does not take, is an invalid row" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const head = "{\"format\":\"layoutrack-rules\",\"version\":1,\"dbu_nm\":1,\"layers\":[";
    const gds = "[\"gds\",1,0]";
    const docs = [_]struct { []const u8, []const u8 }{
        .{ "[\"gds\",68,20,{\"count\":\"1..\"}]", "does not take the option 'count'" },
        .{ "[\"size\"," ++ gds ++ ",{\"min_count\":2}]", "does not take the option 'min_count'" },
        .{ "[\"open\"," ++ gds ++ "]", "lacks its required option 'value'" },
        .{ "[\"interacting\"," ++ gds ++ "," ++ gds ++ ",{\"count\":\"2..\"}]", "" },
    };
    for (docs) |d| {
        var report: ir.Report = .init(arena);
        const text = try arena.print("{s}{{\"name\":\"a\",\"expr\":{s}}}]}}", .{ head, d[0] });
        const r = (try parse(arena, text, &report)).?;
        if (d[1].len == 0) {
            try std.testing.expectEqual(@as(usize, 0), report.entries.items.len);
            try std.testing.expectEqual(@as(usize, 1), r.layers.items.len);
            continue;
        }
        try std.testing.expectEqual(@as(usize, 0), r.layers.items.len);
        try std.testing.expectEqual(schema.Code.invalid, report.entries.items[0].code);
        try std.testing.expect(std.mem.indexOf(u8, report.entries.items[0].message, d[1]) != null);
    }
}

test "malformed documents are rows, not crashes" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var report: ir.Report = .init(arena);
    try std.testing.expectEqual(@as(?ir.Rules, null), try parse(arena, "{\"layers\":", &report));
    const doc = "{\"format\":\"layoutrack-rules\",\"version\":1,\"dbu_nm\":1,\"layers\":[" ++
        "{\"name\":\"a\",\"expr\":[\"frob\"]},{\"name\":\"b\",\"expr\":[\"not\",\"a\"]}]}";
    const r = (try parse(arena, doc, &report)).?;
    try std.testing.expectEqual(@as(usize, 0), r.layers.items.len);
    try std.testing.expectEqual(@as(usize, 3), report.entries.items.len);
}

test "ERC checks and net facts round-trip" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const doc = "{\"format\":\"layoutrack-rules\",\"version\":1,\"dbu_nm\":1,\"layers\":[" ++
        "{\"name\":\"nwell\",\"expr\":[\"gds\",64,20]}," ++
        "{\"name\":\"tap\",\"expr\":[\"gds\",65,44]}]," ++
        "\"checks\":[{\"id\":\"erc.well\",\"stage\":\"erc\"," ++
        "\"expr\":[\"floating_well\",\"nwell\",\"tap\"]}," ++
        "{\"id\":\"erc.tie\",\"stage\":\"erc\"," ++
        "\"expr\":[\"bulk\",{\"net_kind\":\"power\",\"device\":\"pfet\"}]}," ++
        "{\"id\":\"erc.latch\",\"stage\":\"erc\",\"expr\":[\"domain_crossing\"]}]," ++
        "\"net_classes\":[{\"pattern\":\"VPWR\",\"kind\":\"power\",\"voltage\":\"1.8\"}," ++
        "{\"pattern\":\"A*\",\"kind\":\"signal\",\"voltage\":null}]," ++
        "\"device_ratings\":[{\"spice_name\":\"nfet\",\"v_gate_max\":\"1.8\",\"v_ds_max\":null}]}";
    var report: ir.Report = .init(arena);
    const r = (try parse(arena, doc, &report)).?;
    try std.testing.expectEqual(@as(usize, 0), report.entries.items.len);
    try std.testing.expectEqual(@as(usize, 3), r.checks.items.len);
    try std.testing.expectEqual(@as(usize, 2), r.net_classes.items.len);
    try std.testing.expectEqual(schema.NetKind.power, r.net_classes.items[0].kind);
    var a: Writer.Allocating = .init(arena);
    try write(&a.writer, &r);
    var again: ir.Report = .init(arena);
    const back = (try parse(arena, a.written(), &again)).?;
    var b: Writer.Allocating = .init(arena);
    try write(&b.writer, &back);
    try std.testing.expectEqualStrings(a.written(), b.written());
    try std.testing.expect(std.mem.indexOf(u8, a.written(), "\"voltage\":\"1.8\"") != null);
}
