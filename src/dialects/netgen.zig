//! Netgen LVS setup (Tcl) → canonical compare settings (PLAN 4.3). The setup runs in a safe
//! Tcl child against recording stubs (`exec.traceTcl`), once per answer to Netgen's
//! `model blackbox` state query; the two runs merge as the switch `blackbox`: a setting in
//! both is unconditional, any other holds only under the answer it came from.
//!
//! `cells list` is answered with every name the setup itself lists (`lappend devices x`,
//! `set devices {x y}`) plus a symbolic cell. A `regexp` on the symbolic cell is a pattern
//! rule: what its branch sets applies to every cell the pattern matches (`Compare.pattern`).
//! A `-circuit1`/`-circuit2` pair of the same setting is one setting for both netlists.
//!
//! Cites: docs/dev/PLAN.md 4.3 (compare settings), 5.1 (queries about the design: symbolic
//! cell, decisions run both ways); docs/verification.md 3 (the sky130 setup's calls).
//!
//! Contents:
//! - `pub fn read(arena: Allocator, io: std.Io, source: []const u8, path: []const u8,
//!   report: *ir.Report) Allocator.Error!ir.Rules`
//! - `pub fn listedCells(arena: Allocator, source: []const u8) Allocator.Error![]const []const u8`

const std = @import("std");
const exec = @import("exec");
const ir = @import("../core/ir.zig");
const schema = @import("../core/schema.zig");
const decimal = @import("../core/decimal.zig");
const Allocator = std.mem.Allocator;
const assert = std.debug.assert;
const Kind = schema.CompareKind;

/// The cell standing for every cell the setup does not name.
const symbolic = "<CELL>";

/// The compare settings of the setup at `path` (`source` is its text), with the switch
/// `blackbox` (`true`, `false`; default `false`). Every recorded call is lowered or has a
/// row in `report`, sorted by line.
pub fn read(
    arena: Allocator,
    io: std.Io,
    source: []const u8,
    path: []const u8,
    report: *ir.Report,
) Allocator.Error!ir.Rules {
    var rules: ir.Rules = .init(decimal.Decimal.fromInt(1));
    var r: Reader = .{ .arena = arena, .report = report, .source = source };
    const cells = try listedCells(arena, source);
    for ([_]bool{ true, false }, 0..) |answer, k| {
        var t = try exec.traceTcl(arena, io, source, path, .{
            .blackbox = answer,
            .cells = cells,
            .symbolic_cell = symbolic,
        });
        try r.lower(&t, @intCast(k));
    }
    try r.merge(&rules);
    try r.row(.info, .assumed, 0, "cells list answered with the {d} names the setup lists " ++
        "and the symbolic cell {s}; {d} pattern rules", .{ cells.len, symbolic, r.patterns });
    report.sortByLine();
    assert(rules.switches.items.len == 1);
    return rules;
}

/// Every name the setup lists as a cell candidate: the words of `lappend <list> w...` and
/// of `set <list> {w ...}` that are plain identifiers.
pub fn listedCells(arena: Allocator, source: []const u8) Allocator.Error![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var lines = std.mem.splitScalar(u8, source, '\n');
    while (lines.next()) |text| {
        var words = std.mem.tokenizeAny(u8, text, " \t\r{}");
        const cmd = words.next() orelse continue;
        const set = std.mem.eql(u8, cmd, "set") and std.mem.indexOfScalar(u8, text, '{') != null;
        if (!set and !std.mem.eql(u8, cmd, "lappend")) continue;
        _ = words.next(); // the list's name
        while (words.next()) |w| {
            if (!identifier(w)) break;
            const seen = for (out.items) |x| {
                if (std.mem.eql(u8, x, w)) break true;
            } else false;
            if (!seen) try out.append(arena, w);
        }
    }
    assert(out.items.len <= source.len);
    return out.items;
}

// ---- private ----

fn identifier(w: []const u8) bool {
    if (w.len == 0 or !(std.ascii.isAlphabetic(w[0]) or w[0] == '_')) return false;
    for (w) |c| if (!(std.ascii.isAlphanumeric(c) or c == '_')) return false;
    return true;
}

/// One setting from run `run` (0: `model blackbox` answered yes; 1: no).
const Seen = struct { c: ir.Compare, runs: u2 };

const Reader = struct {
    arena: Allocator,
    report: *ir.Report,
    source: []const u8,
    seen: std.ArrayList(Seen) = .empty,
    said: std.StringHashMapUnmanaged(void) = .empty,
    patterns: u32 = 0,

    fn row(
        r: *Reader,
        severity: schema.Severity,
        code: schema.Code,
        line: u32,
        comptime fmt: []const u8,
        args: anytype,
    ) Allocator.Error!void {
        const msg = try r.arena.print(fmt, args);
        const key = try r.arena.print("{t} {t} {d} {s}", .{ severity, code, line, msg });
        if ((try r.said.getOrPut(r.arena, key)).found_existing) return;
        try r.report.entries.append(
            r.arena,
            .{ .severity = severity, .code = code, .rule = "", .line = line, .message = msg },
        );
    }

    fn lower(r: *Reader, t: *const exec.Trace, run: u1) Allocator.Error!void {
        for (t.errors.items) |e| try r.row(.@"error", .unsupported, e.line, "the run: {t}: {s}", .{
            e.kind, t.str(e.msg),
        });
        var governed = try r.arena.alloc(?usize, t.rows.len);
        var patterns: u32 = 0;
        @memset(governed, null);
        for (t.decisions.items, 0..) |d, k| {
            const end = bodyEnd(r.source, d.line);
            var n: u32 = 0;
            for (d.at..t.rows.len) |i| {
                const line = t.rows.items(.line)[i];
                if (line < d.line or line > end) break;
                if (governed[i] == null) governed[i] = k;
                n += 1;
            }
            patterns += @intFromBool(run == 0);
            if (n == 0) try r.row(.warning, .deferred, d.line, "pattern rule {s}: its branch " ++
                "sets nothing for the symbolic cell (it tests which other cells exist)", .{
                argText(t, t.args(d.args), 0),
            });
        }
        r.patterns += patterns;
        var mine: std.ArrayList(ir.Compare) = .empty;
        for (0..t.rows.len) |i| {
            const d = if (governed[i]) |k| t.decisions.items[k] else null;
            const pattern = if (d) |x| argText(t, t.args(x.args), 0) else null;
            try r.command(t, i, pattern, &mine);
        }
        assert(governed.len == t.rows.len);
        for (try pairCircuits(r.arena, mine.items)) |c| {
            if (!c.pattern and coveredByAll(mine.items, c)) continue;
            try r.add(c, run);
        }
    }

    /// One setting of run `run`, or one more run of a setting seen before.
    fn add(r: *Reader, c: ir.Compare, run: u1) Allocator.Error!void {
        for (r.seen.items) |*s| if (sameSetting(s.c, c) and s.c.line == c.line) {
            s.runs |= @as(u2, 1) << run;
            return;
        };
        try r.seen.append(r.arena, .{ .c = c, .runs = @as(u2, 1) << run });
    }

    fn merge(r: *Reader, rules: *ir.Rules) Allocator.Error!void {
        const g = &rules.graph;
        const sw = try g.intern(r.arena, "blackbox");
        const yes = try g.intern(r.arena, "true");
        const no = try g.intern(r.arena, "false");
        try rules.switches.append(r.arena, .{
            .name = sw,
            .values = try r.arena.dupe(ir.Name, &.{ yes, no }),
            .default = no,
        });
        for (r.seen.items) |s| {
            var c = s.c;
            if (s.runs != 3) c.condition = try r.arena.dupe(ir.Cond, &.{.{
                .name = sw,
                .values = try r.arena.dupe(ir.Name, &.{if (s.runs == 1) yes else no}),
            }});
            try rules.compare.append(r.arena, c);
        }
        assert(rules.compare.items.len == r.seen.items.len);
    }

    /// Row `i` of `t`: a setting, a query or an output line. `pattern`: the regular
    /// expression of the `regexp` branch it ran in.
    fn command(
        r: *Reader,
        t: *const exec.Trace,
        i: usize,
        pattern: ?[]const u8,
        out: *std.ArrayList(ir.Compare),
    ) Allocator.Error!void {
        const op = t.str(t.ops.items[t.rows.items(.op)[i]]);
        const line = t.rows.items(.line)[i];
        const args = t.args(t.rows.items(.args)[i]);
        var w: std.ArrayList([]const u8) = .empty;
        for (args) |a| try w.append(r.arena, if (a == .str) t.str(a.str) else "");
        assert(w.items.len == args.len);
        const cmd: Cmd = .{ .r = r, .line = line, .pattern = pattern, .out = out, .w = w.items };
        if (std.mem.eql(u8, op, "permute")) return cmd.permute();
        if (std.mem.eql(u8, op, "property")) return cmd.property();
        if (std.mem.eql(u8, op, "equate")) return cmd.equate();
        if (std.mem.eql(u8, op, "ignore")) return cmd.ignore();
        if (std.mem.eql(u8, op, "model")) return cmd.model();
        const quiet = [_][]const u8{ "puts", "format", "lvs", "readnet", "verify", "echo" };
        for (quiet) |q| if (std.mem.eql(u8, q, op)) {
            return r.row(.info, .skipped, line, "'{s}': output or run control; no setting", .{op});
        };
        try r.row(.@"error", .unknown_construct, line, "'{s}': not a Netgen setup command " ++
            "this reader knows", .{op});
    }
};

/// One command's words and where its settings go.
const Cmd = struct {
    r: *Reader,
    line: u32,
    pattern: ?[]const u8,
    out: *std.ArrayList(ir.Compare),
    w: []const []const u8,

    /// A setting of `kind` on the class word `who` (`-circuit1 x`, or `x`).
    fn set(c: Cmd, kind: Kind, who: []const u8, args: []const []const u8) Allocator.Error!void {
        assert(c.line > 0);
        var circuit: u8 = 0;
        var class = who;
        for ([_][]const u8{ "-circuit1 ", "-circuit2 " }, 1..) |flag, n| {
            if (std.mem.startsWith(u8, who, flag)) {
                circuit = @intCast(n);
                class = std.mem.trim(u8, who[flag.len..], " ");
            }
        }
        var pat = false;
        if (std.mem.eql(u8, class, symbolic)) {
            pat = true;
            class = c.pattern orelse blk: {
                try c.r.row(.warning, .approximated, c.line, "a setting for every cell: Netgen " ++
                    "makes it only for the cells its loop's tests admit", .{});
                break :blk ".*";
            };
        }
        try c.out.append(c.r.arena, .{
            .kind = kind,
            .class = class,
            .args = try c.r.arena.dupe([]const u8, args),
            .pattern = pat,
            .circuit = circuit,
            .line = c.line,
        });
    }

    fn bad(c: Cmd, comptime what: []const u8) Allocator.Error!void {
        try c.r.row(.@"error", .unknown_construct, c.line, what ++ ": a form this reader " ++
            "does not know: {s}", .{try std.mem.join(c.r.arena, " ", c.w)});
    }

    /// `permute default` (Netgen's own pin swaps for its device types) or
    /// `permute <class> pin pin`.
    fn permute(c: Cmd) Allocator.Error!void {
        if (c.w.len == 1 and std.mem.eql(u8, c.w[0], "default")) return c.set(.permute, "", c.w);
        if (c.w.len < 3) return c.bad("permute");
        try c.set(.permute, c.w[0], c.w[1..]);
    }

    /// `property default`, `property parallel|series none`, or `property <class> series|
    /// parallel|tolerance|delete ...`: one setting per rule word.
    fn property(c: Cmd) Allocator.Error!void {
        assert(c.line > 0);
        if (c.w.len == 0) return c.bad("property");
        if (std.mem.eql(u8, c.w[0], "default")) return c.set(.tolerance, "", c.w);
        if (merge_kinds.get(c.w[0])) |kind| return c.set(kind, "", c.w[1..]);
        if (c.w.len < 3) return c.bad("property");
        const class = c.w[0];
        const sub = c.w[1];
        if (std.mem.eql(u8, sub, "delete")) return c.set(.delete_property, class, c.w[2..]);
        const kind: Kind = merge_kinds.get(sub) orelse
            if (std.mem.eql(u8, sub, "tolerance")) .tolerance else return c.bad("property");
        for (c.w[2..]) |rule| {
            var parts: std.ArrayList([]const u8) = .empty;
            var it = std.mem.tokenizeAny(u8, rule, " \t{}");
            while (it.next()) |p| try parts.append(c.r.arena, p);
            if (kind == .tolerance and parts.items.len != 2) return c.bad("property tolerance");
            try c.set(kind, class, parts.items);
        }
    }

    /// `equate classes|pins <class1> <class2>`.
    fn equate(c: Cmd) Allocator.Error!void {
        if (c.w.len != 3) return c.bad("equate");
        const kind: Kind = if (std.mem.eql(u8, c.w[0], "classes"))
            .equate_classes
        else if (std.mem.eql(u8, c.w[0], "pins")) .equate_pins else return c.bad("equate");
        try c.set(kind, c.w[1], &.{c.className(c.w[2])});
        c.out.items[c.out.items.len - 1].circuit = 0; // one class of each netlist
    }

    /// A class word without its `-circuitN` flag; the symbolic cell is every cell (`.*`).
    fn className(c: Cmd, who: []const u8) []const u8 {
        _ = c;
        var class = who;
        for ([_][]const u8{ "-circuit1 ", "-circuit2 " }) |flag| {
            if (std.mem.startsWith(u8, who, flag)) class = std.mem.trim(u8, who[flag.len..], " ");
        }
        return if (std.mem.eql(u8, class, symbolic)) ".*" else class;
    }

    /// `ignore class <class>`.
    fn ignore(c: Cmd) Allocator.Error!void {
        if (c.w.len != 2 or !std.mem.eql(u8, c.w[0], "class")) return c.bad("ignore");
        try c.set(.ignore_class, c.w[1], &.{});
    }

    /// `model blackbox` and `model <class>` are queries (the first is the switch);
    /// `model <class> blackbox` makes a black box.
    fn model(c: Cmd) Allocator.Error!void {
        if (c.w.len == 2 and std.mem.eql(u8, c.w[1], "blackbox")) {
            return c.set(.blackbox, c.w[0], &.{});
        }
        if (c.w.len != 1) return c.bad("model");
        const what = if (std.mem.eql(u8, c.w[0], "blackbox"))
            "the black-box mode query: run both ways, the switch 'blackbox'"
        else
            "a query of a cell's model; answered 'blackbox' in black-box mode";
        const who = if (std.mem.eql(u8, c.w[0], "blackbox")) "blackbox" else "<cell>";
        try c.r.row(.info, .assumed, c.line, "'model {s}': {s}", .{ who, what });
    }
};

const merge_kinds = std.StaticStringMap(Kind).initComptime(.{
    .{ "parallel", .parallel }, .{ "series", .series },
});

fn argText(t: *const exec.Trace, args: []const exec.Arg, k: usize) []const u8 {
    if (k >= args.len or args[k] != .str) return "";
    return t.str(args[k].str);
}

/// Whether the command that made `c` also made it for every cell (the symbolic cell outside
/// a `regexp`): the per-cell copies a loop over the listed cells made are that one rule.
fn coveredByAll(cs: []const ir.Compare, c: ir.Compare) bool {
    for (cs) |x| {
        if (!x.pattern or x.kind != c.kind or x.line != c.line) continue;
        if (std.mem.eql(u8, x.class, ".*")) return true;
    }
    return false;
}

fn sameSetting(a: ir.Compare, b: ir.Compare) bool {
    if (a.kind != b.kind or a.pattern != b.pattern or a.circuit != b.circuit) return false;
    if (!std.mem.eql(u8, a.class, b.class) or a.args.len != b.args.len) return false;
    for (a.args, b.args) |x, y| if (!std.mem.eql(u8, x, y)) return false;
    return true;
}

/// The settings with each `-circuit1` one that has a `-circuit2` twin (same kind, class,
/// args) made one setting for both (circuit 0) at the first one's line.
fn pairCircuits(arena: Allocator, cs: []const ir.Compare) Allocator.Error![]const ir.Compare {
    var out: std.ArrayList(ir.Compare) = .empty;
    const used = try arena.alloc(bool, cs.len);
    @memset(used, false);
    for (cs, 0..) |c, i| {
        if (used[i]) continue;
        var both = c;
        if (c.circuit == 1) for (cs[i + 1 ..], i + 1..) |d, j| {
            var twin = d;
            twin.circuit = 1;
            if (used[j] or d.circuit != 2 or !sameSetting(c, twin)) continue;
            used[j] = true;
            both.circuit = 0;
            break;
        };
        try out.append(arena, both);
    }
    assert(out.items.len <= cs.len);
    return out.items;
}

/// The last line of the branch body that opens at the end of line `line` (a `{` closing
/// the `if` condition), found by counting braces; `line` itself when it opens none.
// ponytail: brace counting ignores quoted and escaped braces; a parser of Tcl words if a
// setup needs them.
fn bodyEnd(source: []const u8, line: u32) u32 {
    assert(line > 0);
    var it = std.mem.splitScalar(u8, source, '\n');
    var n: u32 = 0;
    var depth: i32 = 0;
    while (it.next()) |text| {
        n += 1;
        if (n < line) continue;
        if (n == line) {
            const t = std.mem.trimEnd(u8, text, " \t\r");
            if (!std.mem.endsWith(u8, t, "{")) return line;
            depth = 1;
            continue;
        }
        for (text) |ch| {
            if (ch == '{') depth += 1;
            if (ch == '}') depth -= 1;
        }
        if (depth <= 0) return n;
    }
    return n;
}

test "listedCells: lappend and set lists, identifiers only" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const src = "set devices {}\nlappend devices a__b c\nset devices {d e}\nset x [cells list]\n";
    const cells = try listedCells(arena, src);
    try std.testing.expectEqual(@as(usize, 4), cells.len);
    try std.testing.expectEqualStrings("a__b", cells[0]);
    try std.testing.expectEqualStrings("e", cells[3]);
    try std.testing.expectEqual(@as(u32, 4), bodyEnd("if {[x]} {\n  a\n}\nb\n", 1) + 1);
}

test "sky130 Netgen setup: settings, 16 pattern rules, the blackbox switch" {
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
    const rules = try read(arena, io, source, path, &report);
    var patterns: u32 = 0;
    var both: u32 = 0;
    for (rules.compare.items) |c| {
        patterns += @intFromBool(c.pattern);
        both += @intFromBool(c.circuit == 0);
        try std.testing.expect(c.line > 0);
    }
    // 14 regexp branches (7 patterns, each for both netlists) and black-box pin matching.
    try std.testing.expectEqual(@as(u32, 8), patterns);
    try std.testing.expect(both > rules.compare.items.len / 2);
    try std.testing.expectEqualStrings("blackbox", rules.graph.str(rules.switches.items[0].name));
    var r = std.Io.Writer.Allocating.init(arena);
    try @import("../rules_json.zig").write(&r.writer, &rules);
    var back_report: ir.Report = .init(arena);
    const back = (try @import("../rules_json.zig").parse(arena, r.written(), &back_report)).?;
    var r2 = std.Io.Writer.Allocating.init(arena);
    try @import("../rules_json.zig").write(&r2.writer, &back);
    try std.testing.expectEqualStrings(r.written(), r2.written());
}
