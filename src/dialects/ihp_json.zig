//! IHP sg13g2's rule-value file → canonical rules: `{"drc_rules": {"M1_a":
//! 0.16, ...}}` (`libs.tech/klayout/tech/drc/rule_decks/sg13g2_tech_default.json`,
//! which IHP's KLayout deck reads its values from) gives one check per
//! entry, id the entry's name, whose root is `named_value` holding the
//! number exactly as written (`"0.16"`).
//!
//! A name says which rule a value belongs to (`M1_a` is rule M1.a) but not
//! what it measures or in what unit, so no entry becomes a width or a
//! space: that would be a guess. `table()` gives every value; `value()`
//! finds none. An entry that is not a number is a row with its line.
//!
//! Cites: docs/dev/PLAN.md 6 ("value sources: anything they cannot describe
//! is absent, not guessed"); the file itself (IHP-Open-PDK, ihp-sg13g2).
//!
//! Contents:
//! - `pub const caps: caps_mod.Caps`
//! - `pub fn read(arena: Allocator, source: []const u8,
//!   report: *ir.Report) Allocator.Error!ir.Rules`

const std = @import("std");
const ir = @import("../core/ir.zig");
const decimal = @import("../core/decimal.zig");
const caps_mod = @import("../caps.zig");
const Allocator = std.mem.Allocator;
const assert = std.debug.assert;
const Decimal = decimal.Decimal;

/// What `read` produces: `named_value` checks only.
pub const caps: caps_mod.Caps = .{ .read = .{
    .checks = &.{.named_value},
    .ops = &.{.extent},
    .options = &.{.value},
    .stages = &.{.drc},
} };

/// The rule values of `source`. Every entry not read has a row in `report`.
pub fn read(arena: Allocator, source: []const u8, report: *ir.Report) Allocator.Error!ir.Rules {
    return readPath(arena, source, "", report);
}

pub fn readPath(
    arena: Allocator,
    source: []const u8,
    path: []const u8,
    report: *ir.Report,
) Allocator.Error!ir.Rules {
    var rules: ir.Rules = .init(Decimal.fromInt(1));
    const root = std.json.parseFromSliceLeaky(std.json.Value, arena, source, .{
        .parse_numbers = false,
    }) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            try report.add(.@"error", .unknown_construct, 0, "not valid JSON: {t}", .{e});
            return rules;
        },
    };
    const top = if (root == .object) root.object else {
        try report.add(.@"error", .unknown_construct, 1, "the top level must be an object", .{});
        return rules;
    };
    var locations: Locations = .{ .scan = .initCompleteInput(arena, source) };
    locations.scan.enableDiagnostics(&locations.diagnostics);
    try locations.delimiter(.object_begin);
    for (top.keys(), top.values()) |k, v| {
        const line = try locations.keyLine();
        if (!std.mem.eql(u8, k, "drc_rules") or v != .object) {
            try report.add(.@"error", .unknown_construct, line, "'{s}' is not a table of rule " ++
                "values (\"drc_rules\": {{...}})", .{k});
            try locations.skip();
            continue;
        }
        try locations.delimiter(.object_begin);
        for (v.object.keys(), v.object.values()) |name, x| {
            const key_line = try locations.keyLine();
            try entry(arena, &rules, name, x, .{ .file = path, .line = key_line }, report);
            try locations.skip();
        }
        try locations.delimiter(.object_end);
    }
    assert(rules.layers.items.len == 0);
    return rules;
}

// ---- private ----

fn entry(
    arena: Allocator,
    rules: *ir.Rules,
    name: []const u8,
    x: std.json.Value,
    at: struct { file: []const u8, line: u32 },
    report: *ir.Report,
) Allocator.Error!void {
    const line = at.line;
    const g = &rules.graph;
    const d: ?Decimal = switch (x) {
        .number_string => |s| Decimal.parse(s),
        else => null,
    };
    if (d == null) {
        if (x == .string) {
            const why = "{s}: \"{s}\" is not a number: no value";
            return report.add(.info, .skipped, line, why, .{ name, x.string });
        }
        return report.add(.@"error", .unknown_construct, line, "{s}: not a number", .{name});
    }
    const text = try arena.print("{f}", .{d.?});
    const ext = try g.node(arena, .extent, &.{}, &.{});
    const expr = try g.node(arena, .named_value, &.{ext}, &.{
        .{ .key = .value, .value = .{ .name = try g.intern(arena, text) } },
    });
    const msg = try arena.print("(line {d})", .{line});
    try rules.checks.append(arena, .{
        .id = name,
        .stage = .drc,
        .message = msg,
        .expr = expr,
        .file = at.file,
        .line = line,
    });
    assert(rules.checks.items.len > 0);
}

/// Walk the already validated JSON in object order, including escaped keys.
const Locations = struct {
    scan: std.json.Scanner,
    diagnostics: std.json.Diagnostics = .{},

    fn skip(l: *Locations) Allocator.Error!void {
        l.scan.skipValue() catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            else => unreachable,
        };
    }

    fn delimiter(l: *Locations, expected: std.meta.Tag(std.json.Token)) Allocator.Error!void {
        const t = l.scan.next() catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            else => unreachable,
        };
        assert(std.meta.activeTag(t) == expected);
    }

    fn keyLine(l: *Locations) Allocator.Error!u32 {
        try l.skip();
        return @intCast(l.diagnostics.getLine());
    }
};

test "every value is exact; a value that is not a number is a row" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const text =
        \\{
        \\  "drc_rules": {
        \\    "grid": 0.005,
        \\    "M1_a": 0.16,
        \\    "Ant_f": 500,
        \\    "LBE_h": "No value",
        \\    "x": 1.0E-3
        \\  }
        \\}
    ;
    var report: ir.Report = .init(arena);
    const r = try read(arena, text, &report);
    const g = &r.graph;
    try std.testing.expectEqual(@as(usize, 4), r.checks.items.len);
    try std.testing.expectEqualStrings("M1_a", r.checks.items[1].id);
    const v = g.opt(r.checks.items[1].expr, .value).?.name;
    try std.testing.expectEqualStrings("0.16", g.str(v));
    try std.testing.expectEqualStrings("500", g.str(g.opt(r.checks.items[2].expr, .value).?.name));
    const small = g.opt(r.checks.items[3].expr, .value).?.name;
    try std.testing.expectEqualStrings("0.001", g.str(small));
    try std.testing.expectEqualStrings("(line 4)", r.checks.items[1].message);
    try std.testing.expectEqual(@as(usize, 1), report.entries.items.len);
    try std.testing.expectEqual(@as(u32, 6), report.entries.items[0].line);
}

test "sg13g2_tech_default.json: every entry but one is a value" {
    const home = std.testing.environ.getPosix("HOME") orelse return error.SkipZigTest;
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const path = try std.fs.path.join(arena, &.{ home, "pdks/IHP-Open-PDK/ihp-sg13g2/libs.tech/" ++
        "klayout/tech/drc/rule_decks/sg13g2_tech_default.json" });
    const cwd = std.Io.Dir.cwd();
    const text = cwd.readFileAlloc(std.testing.io, path, arena, .limited(1 << 24)) catch
        return error.SkipZigTest;
    var report: ir.Report = .init(arena);
    const r = try read(arena, text, &report);
    try std.testing.expect(r.checks.items.len > 300);
    for (report.entries.items) |e| try std.testing.expect(e.code == .skipped);
    for (r.checks.items) |c| try std.testing.expect(c.message.len > "(line ".len);
}
