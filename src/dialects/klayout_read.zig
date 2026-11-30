//! KLayout DRC deck (Ruby DSL, or a `.lydrc` macro holding one) → canonical rules. The deck
//! runs in sandboxed mruby against recording stubs (`exec.traceRuby`); each recorded call is
//! lowered through one table (`methods`) to canonical layers, checks and outputs, or is a
//! report row with its line. KLayout's defaults are written out on every check, as measured
//! (docs/verification.md 1): euclidean, `<`, shielded, corner touch and acute tips measured,
//! flush enclosure flagged, an inner shape sticking out not flagged.
//!
//! Switches are the deck's `$name` globals, found lexically. One run uses the deck's
//! defaults (unset is `unset`) and `Options.rd`; `all_switches` runs every combination of
//! the switches the deck compares with a literal (each unset or its first literal), up to
//! `runs_max`, and merges the runs: a check in every run is unconditional, any other gets
//! the switch values it appeared under. Check-time callbacks (a block run per polygon)
//! become a canonical filter, a `predicate` or an `opaque` node (`callback`).
//!
//! Cites: docs/dev/PLAN.md 5.1 (traced execution, switches), 5.1a (callbacks), 6 "KLayout";
//! KLayout DRC reference (klayout.de/doc/about/drc_ref_layer.html, drc_ref_drc.html,
//! drc_ref_global.html) for each method's arguments and defaults.
//!
//! Contents:
//! - `pub const Options = struct`, `pub const unset`, `pub const runs_max`
//! - `pub fn read(arena: Allocator, io: std.Io, source: []const u8, path: []const u8,
//!   opts: Options, report: *ir.Report) Allocator.Error!ir.Rules`
//! - `pub fn macroText(arena: Allocator, source: []const u8) Allocator.Error!?[]const u8`

const std = @import("std");
const exec = @import("exec");
const ir = @import("../core/ir.zig");
const schema = @import("../core/schema.zig");
const decimal = @import("../core/decimal.zig");
const Allocator = std.mem.Allocator;
const assert = std.debug.assert;
const Decimal = decimal.Decimal;
const Length = decimal.Length;
const NodeId = ir.NodeId;
const Op = schema.Op;
const Key = schema.Key;
const Opt = ir.Opt;

pub const Options = struct {
    /// `-rd key=value`: the deck's `$key` globals for the run.
    rd: []const exec.Switch = &.{},
    /// Run every combination of the deck's switches and merge the runs.
    all_switches: bool = false,
    /// Directories besides the deck's own that `require` and `load` may read.
    include_roots: []const []const u8 = &.{},
};

/// The switch value that stands for a global the deck leaves unset (Ruby `nil`).
pub const unset = "(unset)";

/// The most runs `all_switches` makes.
pub const runs_max = 64;

/// The canonical rules of the deck at `path` (`source` is its text). Every call the run
/// records is lowered or has a row in `report`, sorted by line; a row about an included file
/// starts with its path.
pub fn read(
    arena: Allocator,
    io: std.Io,
    source: []const u8,
    path: []const u8,
    opts: Options,
    report: *ir.Report,
) Allocator.Error!ir.Rules {
    var rules: ir.Rules = .init(Decimal.fromInt(1));
    const deck = if (try macroText(arena, source)) |t| t else source;
    if (deck.len == 0) try report.add(.@"error", .unknown_construct, 0, "a .lydrc macro " ++
        "with no <text>", .{});
    var e: Expander = .{ .arena = arena, .io = io, .roots = opts.include_roots, .report = report };
    try e.expand(deck, path, "", 0);
    assert(e.origins.items.len == std.mem.count(u8, e.text.items, "\n"));
    var r: Reader = .{
        .arena = arena,
        .io = io,
        .text = e.text.items,
        .origins = e.origins.items,
        .path = path,
        .opts = try e.ihpOptions(path, opts),
        .report = report,
        .rules = &rules,
        .switches = try scanSwitches(arena, e.text.items),
    };
    try r.runAll();
    report.sortByLine();
    assert(rules.graph.ops.items.len == rules.graph.spans.items.len);
    return rules;
}

/// The deck text of a KLayout macro (`<klayout-macro>` XML: its `<text>` element, entities
/// decoded), with as many newlines before it as precede it in `source`, so its lines are the
/// file's. Null when `source` is not a macro; "" when the macro has no `<text>`.
pub fn macroText(arena: Allocator, source: []const u8) Allocator.Error!?[]const u8 {
    const head = std.mem.trimStart(u8, source, " \t\r\n");
    const xml = std.mem.startsWith(u8, head, "<?xml");
    if (!xml and !std.mem.startsWith(u8, head, "<klayout-macro")) return null;
    const open = std.mem.indexOf(u8, source, "<text>") orelse return "";
    const start = open + "<text>".len;
    const end = std.mem.indexOfPos(u8, source, start, "</text>") orelse source.len;
    var out: std.ArrayList(u8) = .empty;
    try out.appendNTimes(arena, '\n', std.mem.count(u8, source[0..start], "\n"));
    var i = start;
    while (i < end) : (i += 1) {
        const c = source[i];
        if (c == '&') if (entity(source[i..end])) |e| {
            try out.append(arena, e.char);
            i += e.len - 1;
            continue;
        };
        try out.append(arena, c);
    }
    assert(std.mem.count(u8, out.items, "\n") == std.mem.count(u8, source[0..end], "\n"));
    return out.items;
}

// ---- private ----

/// The XML entity at the start of `s`: the character and the entity's length.
fn entity(s: []const u8) ?struct { char: u8, len: usize } {
    const names = [_]struct { []const u8, u8 }{
        .{ "&lt;", '<' },   .{ "&gt;", '>' },    .{ "&amp;", '&' },
        .{ "&quot;", '"' }, .{ "&apos;", '\'' },
    };
    for (names) |n| if (std.mem.startsWith(u8, s, n[0])) return .{ .char = n[1], .len = n[0].len };
    if (!std.mem.startsWith(u8, s, "&#")) return null;
    const semi = std.mem.indexOfScalar(u8, s, ';') orelse return null;
    const hex = s.len > 2 and (s[2] == 'x' or s[2] == 'X');
    const digits = s[(if (hex) @as(usize, 3) else 2)..semi];
    const v = std.fmt.parseInt(u8, digits, if (hex) 16 else 10) catch return null;
    return .{ .char = v, .len = semi + 1 };
}

/// A `$name` global of the deck, and the string literals it is compared with (`==`, `!=`).
const Switch = struct { name: []const u8, literals: []const []const u8 };

/// Globals the stub prelude sets: not switches.
const prelude_globals = [_][]const u8{ "stdout", "stderr" };

/// Every `$name` the deck reads, in order of first appearance, outside comments.
fn scanSwitches(arena: Allocator, deck: []const u8) Allocator.Error![]Switch {
    var out: std.ArrayList(Switch) = .empty;
    // (switch index, literal), flat: grouped per switch at the end.
    var lits: std.ArrayList(struct { usize, []const u8 }) = .empty;
    var i: usize = 0;
    while (i < deck.len) : (i += 1) {
        const c = deck[i];
        if (c == '#' and (i + 1 >= deck.len or deck[i + 1] != '{')) {
            i = std.mem.indexOfScalarPos(u8, deck, i, '\n') orelse deck.len;
            continue;
        }
        if (c != '$' or i + 1 >= deck.len) continue;
        var j = i + 1;
        while (j < deck.len and (std.ascii.isAlphanumeric(deck[j]) or deck[j] == '_')) j += 1;
        const name = deck[i + 1 .. j];
        i = j - 1;
        if (name.len == 0 or std.ascii.isDigit(name[0])) continue;
        if (std.mem.startsWith(u8, name, "__lr") or contains(&prelude_globals, name)) continue;
        const k = for (out.items, 0..) |s, n| {
            if (std.mem.eql(u8, s.name, name)) break n;
        } else blk: {
            try out.append(arena, .{ .name = name, .literals = &.{} });
            break :blk out.items.len - 1;
        };
        if (comparedWith(deck[j..])) |lit| {
            const seen = for (lits.items) |x| {
                if (x[0] == k and std.mem.eql(u8, x[1], lit)) break true;
            } else false;
            if (!seen) try lits.append(arena, .{ k, lit });
        }
    }
    for (out.items, 0..) |*s, k| {
        var mine: std.ArrayList([]const u8) = .empty;
        for (lits.items) |x| if (x[0] == k) try mine.append(arena, x[1]);
        s.literals = mine.items;
    }
    assert(out.items.len <= deck.len);
    return out.items;
}

/// The literal of `== "lit"` or `!= 'lit'` at the start of `rest`, spaces allowed.
fn comparedWith(rest: []const u8) ?[]const u8 {
    const t = std.mem.trimStart(u8, rest, " \t");
    if (!std.mem.startsWith(u8, t, "==") and !std.mem.startsWith(u8, t, "!=")) return null;
    const v = std.mem.trimStart(u8, t[2..], " \t");
    if (v.len < 2 or (v[0] != '"' and v[0] != '\'')) return null;
    const close = std.mem.indexOfScalarPos(u8, v, 1, v[0]) orelse return null;
    return v[1..close];
}

/// Where a line of the expanded deck comes from; `path` "" is the deck itself.
const Origin = struct { path: []const u8, line: u32 };

/// How deep `# %include` files may nest. KLayout sets no bound, so a file that includes
/// itself would never end; no PDK deck nests past 3.
const include_depth_max = 16;

/// The largest file an include reads, in bytes (as `root.input_bytes_max`).
const include_bytes_max = 64 << 20;

/// KLayout's include expansion, done before the run as KLayout does it (measured on 0.30.8,
/// docs/verification.md 13): a line whose first words are `#` and `%include` (spaces before,
/// between and after them allowed, `#%include` too) is replaced by the lines of the file it
/// names, expanded the same way; a relative path is relative to the including file's
/// directory. A file is read only when its real path lies under the deck's directory or an
/// include root. What cannot be expanded is a row at the include line.
const Expander = struct {
    arena: Allocator,
    io: std.Io,
    roots: []const []const u8,
    report: *ir.Report,
    text: std.ArrayList(u8) = .empty,
    origins: std.ArrayList(Origin) = .empty,
    /// Real paths of the deck's directory and the include roots, made by the first include.
    real_roots: std.ArrayList([]const u8) = .empty,

    /// Appends `src` (the file at `path`, shown in rows as `shown`) with its includes
    /// expanded. Asserts `depth <= include_depth_max`.
    // tidy: allow-fn(recursion) depth bound: include_depth_max, checked before each include
    fn expand(
        e: *Expander,
        src: []const u8,
        path: []const u8,
        shown: []const u8,
        depth: u32,
    ) Allocator.Error!void {
        assert(depth <= include_depth_max);
        if (depth == 0) try e.addRoots(path);
        var it = std.mem.splitScalar(u8, src, '\n');
        var n: u32 = 0;
        while (it.next()) |raw| {
            n += 1;
            if (it.index == null and raw.len == 0) break; // after the last newline
            const line = std.mem.trimEnd(u8, raw, "\r");
            if (includeOf(line)) |name| {
                try e.include(name, path, shown, n, depth);
                continue;
            }
            try e.text.appendSlice(e.arena, line);
            try e.text.append(e.arena, '\n');
            try e.origins.append(e.arena, .{ .path = shown, .line = n });
        }
    }

    fn addRoots(e: *Expander, deck_path: []const u8) Allocator.Error!void {
        const parent = std.fs.path.dirname(deck_path) orelse ".";
        const dirs = [_][]const []const u8{ &.{parent}, e.roots };
        for (dirs) |list| for (list) |d| {
            const real = std.Io.Dir.cwd().realPathFileAlloc(e.io, d, e.arena) catch |err|
                switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    else => continue,
                };
            try e.real_roots.append(e.arena, real);
        };
    }

    fn allowed(e: *const Expander, real: []const u8) bool {
        for (e.real_roots.items) |r| {
            if (std.mem.startsWith(u8, real, r) and
                (real.len == r.len or r.len == 1 or real[r.len] == '/')) return true;
        }
        return false;
    }

    /// IHP's run_drc.py tries the optional pycell override then the bundled defaults.
    fn ihpOptions(e: *Expander, path: []const u8, opts: Options) Allocator.Error!Options {
        if (!std.mem.eql(u8, std.fs.path.basename(path), "ihp-sg13g2.drc")) return opts;
        for (opts.rd) |s| if (std.mem.eql(u8, s.key, "drc_json")) return opts;
        const dir = std.fs.path.dirname(path) orelse ".";
        const candidates = [_][]const u8{
            "../../python/sg13g2_pycell_lib/sg13g2_tech_mod.json",
            "rule_decks/sg13g2_tech_default.json",
        };
        for (candidates) |relative| {
            const file = try std.fs.path.join(e.arena, &.{ dir, relative });
            const real = std.Io.Dir.cwd().realPathFileAlloc(e.io, file, e.arena) catch |err|
                switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    else => continue,
                };
            if (!e.allowed(real)) continue;
            var out = opts;
            const rd = try e.arena.alloc(exec.Switch, opts.rd.len + 1);
            @memcpy(rd[0..opts.rd.len], opts.rd);
            rd[opts.rd.len] = .{ .key = "drc_json", .value = real };
            out.rd = rd;
            assert(out.rd.len > opts.rd.len);
            return out;
        }
        return opts;
    }

    // tidy: allow-fn(recursion) depth bound: include_depth_max, checked here
    fn include(
        e: *Expander,
        name: []const u8,
        from: []const u8,
        shown: []const u8,
        line: u32,
        depth: u32,
    ) Allocator.Error!void {
        assert(depth <= include_depth_max);
        const pre = if (shown.len > 0) try e.arena.print("{s}: ", .{shown}) else "";
        if (depth == include_depth_max) return e.report.add(.@"error", .unsupported, line, "{s}" ++
            "'# %include {s}': includes nest deeper than {d}; not expanded", .{
            pre, name, include_depth_max,
        });
        if (name.len == 0 or std.mem.indexOf(u8, name, "$(") != null) return e.report.add(
            .@"error",
            .unsupported,
            line,
            "{s}'# %include {s}': KLayout evaluates `$(...)` in an include path; not expanded",
            .{ pre, name },
        );
        if (std.mem.indexOfScalar(u8, name, 0) != null) return e.report.add(
            .@"error",
            .unsupported,
            line,
            "{s}NUL in # %include filename",
            .{pre},
        );
        const dir = std.fs.path.dirname(from) orelse ".";
        const target = if (std.fs.path.isAbsolute(name)) name else try std.fs.path.join(
            e.arena,
            &.{ dir, name },
        );
        const real = std.Io.Dir.cwd().realPathFileAlloc(e.io, target, e.arena) catch |err|
            switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return e.report.add(.@"error", .unsupported, line, "{s}'# %include " ++
                    "{s}': {s} not found; its lines are missing from the run", .{
                    pre, name, target,
                }),
            };
        if (!e.allowed(real)) return e.report.add(
            .@"error",
            .unsupported,
            line,
            "{s}'# %include {s}': " ++
                "outside the deck's directory and the include roots; not read",
            .{ pre, name },
        );
        const bytes = std.Io.Dir.cwd().readFileAlloc(
            e.io,
            real,
            e.arena,
            .limited(include_bytes_max),
        ) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return e.report.add(.@"error", .unsupported, line, "{s}'# %include {s}': " ++
                "cannot read {s}: {t}", .{ pre, name, target, err }),
        };
        try e.expand(bytes, target, target, depth + 1);
    }
};

/// The path of a `# %include path` line, or null.
fn includeOf(line: []const u8) ?[]const u8 {
    const t = std.mem.trimStart(u8, line, " \t");
    if (!std.mem.startsWith(u8, t, "#")) return null;
    const d = std.mem.trimStart(u8, t[1..], " \t");
    if (!std.mem.startsWith(u8, d, "%include")) return null;
    const tail = d["%include".len..];
    if (tail.len > 0 and !std.ascii.isWhitespace(tail[0])) return null;
    return std.mem.trim(u8, tail, " \t");
}

/// The deck at one switch assignment, as one trace lowered into the shared rules.
const Run = struct {
    rd: []const exec.Switch,
    /// Per switch of `Reader.switches`, the index of its value in `values(switch)`.
    choice: []const u8,
};

/// One check as a run produced it, before the runs are merged.
const Seen = struct { check: ir.Check, runs: u64 };

const Reader = struct {
    arena: Allocator,
    io: std.Io,
    /// The deck with its `# %include` lines expanded: the text that runs.
    text: []const u8,
    /// Per line of `text`, the file and line it comes from.
    origins: []const Origin,
    path: []const u8,
    opts: Options,
    report: *ir.Report,
    rules: *ir.Rules,
    switches: []const Switch,
    /// Report rows already made, by `severity code line message`, so runs do not repeat them.
    said: std.StringHashMapUnmanaged(void) = .empty,
    /// Every distinct check, with the runs it appeared in.
    seen: std.ArrayList(Seen) = .empty,
    seen_index: std.StringHashMapUnmanaged(u32) = .empty,
    /// Named layers, by the node they stand for.
    named: std.AutoHashMapUnmanaged(NodeId, NodeId) = .empty,
    global_layers: std.AutoHashMapUnmanaged(ir.Name, ir.Name) = .empty,
    inputs: std.StringHashMapUnmanaged(NodeId) = .empty,
    connects_seen: std.StringHashMapUnmanaged(void) = .empty,

    /// A row once, however many runs meet it.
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
        const got = try r.said.getOrPut(r.arena, key);
        if (got.found_existing) return;
        try r.report.entries.append(
            r.arena,
            .{ .severity = severity, .code = code, .rule = "", .line = line, .message = msg },
        );
    }

    /// The switches enumerated by `all_switches`: those compared with a literal.
    fn enumerated(r: *const Reader, s: Switch) bool {
        return r.opts.all_switches and s.literals.len > 0;
    }

    fn runAll(r: *Reader) Allocator.Error!void {
        var n_enum: u6 = 0;
        for (r.switches) |s| {
            if (r.enumerated(s)) n_enum +|= 1;
        }
        var runs: usize = @as(usize, 1) << n_enum;
        if (runs > runs_max) {
            try r.row(.@"error", .unsupported, 0, "--all-switches: {d} switches give {d} runs, " ++
                "more than {d}: the deck ran once, with its defaults", .{ n_enum, runs, runs_max });
            r.opts.all_switches = false;
            runs = 1;
        }
        for (0..runs) |k| try r.runOnce(try r.runAt(k), @intCast(k));
        try r.merge(@intCast(runs));
        try r.addSwitches();
    }

    /// Run `k` of the enumeration: bit `b` of `k` sets the `b`th enumerated switch to its
    /// first literal.
    fn runAt(r: *Reader, k: usize) Allocator.Error!Run {
        var rd: std.ArrayList(exec.Switch) = .empty;
        const choice = try r.arena.alloc(u8, r.switches.len);
        var bit: u6 = 0;
        for (r.switches, choice) |s, *c| {
            c.* = 0;
            if (r.enumerated(s)) {
                if ((k >> bit) & 1 == 1) {
                    try rd.append(r.arena, .{ .key = s.name, .value = s.literals[0] });
                    c.* = 1;
                }
                bit += 1;
            } else if (r.given(s.name)) |v| {
                try rd.append(r.arena, .{ .key = s.name, .value = v });
            }
        }
        for (r.opts.rd) |g| {
            const known = for (r.switches) |s| {
                if (std.mem.eql(u8, s.name, g.key)) break true;
            } else false;
            if (!known) try rd.append(r.arena, g);
        }
        assert(choice.len == r.switches.len);
        return .{ .rd = rd.items, .choice = choice };
    }

    fn given(r: *const Reader, name: []const u8) ?[]const u8 {
        for (r.opts.rd) |g| if (std.mem.eql(u8, g.key, name)) return g.value;
        return null;
    }

    fn runOnce(r: *Reader, run: Run, k: u6) Allocator.Error!void {
        const t = try r.trace(run.rd, "");
        var l: Lower = .{ .r = r, .t = &t, .run = k, .rd = run.rd };
        try l.lowerAll();
        if (!r.opts.all_switches) {
            for (run.rd) |s| try r.row(
                .info,
                .assumed,
                0,
                "ran with ${s} = \"{s}\"",
                .{ s.key, s.value },
            );
        }
    }

    fn trace(r: *Reader, rd: []const exec.Switch, decide: []const u8) Allocator.Error!exec.Trace {
        return exec.traceRuby(r.arena, r.io, r.text, r.path, .{
            .rd = rd,
            .include_roots = r.opts.include_roots,
            .decide = decide,
        });
    }

    /// One check of run `k`: new, or one more run of a check seen before.
    fn addCheck(r: *Reader, c: ir.Check, k: u6) Allocator.Error!void {
        const key = try r.arena.print(
            "{s}\x00{s}\x00{d}",
            .{ c.id, c.message, @backingInt(c.expr) },
        );
        const got = try r.seen_index.getOrPut(r.arena, key);
        if (!got.found_existing) {
            got.value_ptr.* = @intCast(r.seen.items.len);
            try r.seen.append(r.arena, .{ .check = c, .runs = 0 });
        }
        r.seen.items[got.value_ptr.*].runs |= @as(u64, 1) << k;
    }

    /// Checks in every run are unconditional; the others are guarded by the values of the
    /// switches they appeared under (`approximated` when that guard is wider than the runs).
    fn merge(r: *Reader, runs: u7) Allocator.Error!void {
        const all: u64 = @as(u64, std.math.maxInt(u64)) >> @intCast(64 - @as(u8, runs));
        for (r.seen.items) |s| {
            var c = s.check;
            if (s.runs != all) c.condition = try r.condition(s.runs, runs, c.id);
            try r.rules.checks.append(r.arena, c);
        }
        assert(r.rules.checks.items.len >= r.seen.items.len);
    }

    fn condition(r: *Reader, mask: u64, runs: u7, id: []const u8) Allocator.Error![]const ir.Cond {
        var conds: std.ArrayList(ir.Cond) = .empty;
        var product: u64 = 1;
        var bit: u6 = 0;
        const g = &r.rules.graph;
        for (r.switches) |s| {
            if (!r.enumerated(s)) continue;
            var on = [2]bool{ false, false };
            for (0..runs) |k| if (((mask >> @intCast(k)) & 1) == 1) {
                on[(k >> bit) & 1] = true;
            };
            bit += 1;
            const n = @as(u64, @intFromBool(on[0])) + @intFromBool(on[1]);
            product *= n;
            if (n == 2) continue;
            const v = if (on[1]) s.literals[0] else unset;
            try conds.append(r.arena, .{
                .name = try g.intern(r.arena, s.name),
                .values = try r.arena.dupe(ir.Name, &.{try g.intern(r.arena, v)}),
            });
        }
        if (product != @popCount(mask)) try r.row(
            .warning,
            .approximated,
            0,
            "'{s}': it appears " ++
                "in {d} of the runs its switch condition admits; the condition is wider",
            .{ id, @popCount(mask) },
        );
        assert(@popCount(mask) <= product);
        return conds.items;
    }

    /// One canonical switch per `$name`: `unset` (the deck's default), its literals, and
    /// the value `rd` gave it.
    fn addSwitches(r: *Reader) Allocator.Error!void {
        assert(r.rules.switches.items.len == 0);
        const g = &r.rules.graph;
        for (r.switches) |s| {
            var values: std.ArrayList(ir.Name) = .empty;
            try values.append(r.arena, try g.intern(r.arena, unset));
            for (s.literals) |lit| try values.append(r.arena, try g.intern(r.arena, lit));
            if (r.given(s.name)) |v| {
                const n = try g.intern(r.arena, v);
                if (std.mem.indexOfScalar(ir.Name, values.items, n) == null) try values.append(
                    r.arena,
                    n,
                );
            }
            try r.rules.switches.append(r.arena, .{
                .name = try g.intern(r.arena, s.name),
                .values = values.items,
                .default = values.items[0],
            });
        }
    }
};

/// What a value of the deck is in canonical terms.
const Kind = enum { region, edges, pairs, labels };

const Extractor = struct { class: schema.DeviceClass, name: []const u8, factor: ?Decimal };
const Node = struct { id: NodeId, kind: Kind, row: u32 };

/// A check option, the value of an option call (`euclidian`, `angle_limit(45)`).
const CheckOpt = union(enum) {
    metric: []const u8,
    shielded: bool,
    angle_limit: i64,
    whole_edges,
    rect: []const u8,
    projection: [2]?Length,
    corners_ignored,
    corner: []const u8,
    /// An option with no canonical key: its row is in the report.
    unknown: []const u8,
};

/// Universal DRC (`drc(...)`): a measurement and a comparison of it.
const Measure = struct { name: []const u8, row: u32 };
const Compared = struct { m: Measure, cmp: []const u8, value: exec.Arg };

/// The value of one recorded call.
const Val = union(enum) {
    /// Nothing left to lower: a setting or a log line (its row says so).
    none,
    /// A Ruby library or RBA object: calls on it mean nothing for the rules.
    inert,
    /// Not lowered: its cause has a row already.
    bad,
    node: Node,
    extractor: Extractor,
    netlist: u8,
    opt: CheckOpt,
    measure: Measure,
    compared: Compared,
    /// The layout a `source`/`layout(...)` stands for, with its `select` globs.
    layout: []const u8,
    /// A call inside a check-time block: lowered with the block (`callback`).
    in_block,
    /// `RBA::Region.new`, a callback's output region.
    new_region,
    /// `layer.data`: the polygons a callback iterates.
    data: Node,
    /// A call with a check-time block (`data.each { |p| ... }`).
    block: Node,
    /// A bare word that is an option of the call it is passed to (`absolute`, `both`).
    keyword: []const u8,
};

/// One trace lowered into the reader's rules.
const Lower = struct {
    r: *Reader,
    t: *const exec.Trace,
    run: u6,
    /// The run's switches, for the runs a callback's decisions need.
    rd: []const exec.Switch,
    vals: []Val = &.{},
    /// Per row, the row after its block's `block_end` (0 when it has no block).
    block_end: []u32 = &.{},
    /// Per `bad` row, the row of the call whose report row says why.
    cause: []u32 = &.{},

    fn arena(l: *const Lower) Allocator {
        return l.r.arena;
    }

    fn g(l: *const Lower) *ir.Graph {
        return &l.r.rules.graph;
    }

    fn opName(l: *const Lower, i: usize) []const u8 {
        return l.t.str(l.t.ops.items[l.t.rows.items(.op)[i]]);
    }

    fn line(l: *const Lower, i: usize) u32 {
        return l.t.rows.items(.line)[i];
    }

    /// A row about row `i`: its line, and its file's path first when it is not the deck.
    fn rowAt(
        l: *Lower,
        severity: schema.Severity,
        code: schema.Code,
        i: usize,
        comptime fmt: []const u8,
        args: anytype,
    ) Allocator.Error!void {
        const at = l.where(l.t.rows.items(.file)[i], l.line(i));
        const msg = try l.arena().print(fmt, args);
        if (at.path.len == 0) return l.r.row(severity, code, at.line, "{s}", .{msg});
        return l.r.row(severity, code, at.line, "{s}: {s}", .{ at.path, msg });
    }

    /// The file and line of trace line `line` of trace file `file`: an expanded
    /// `# %include` line is its included file's (`path` "" for the deck itself).
    fn where(l: *const Lower, file: u16, trace_line: u32) Origin {
        if (file != 0) return .{ .path = l.t.str(l.t.files.items[file]), .line = trace_line };
        const o = l.r.origins;
        if (trace_line == 0 or trace_line > o.len) return .{ .path = "", .line = trace_line };
        return o[trace_line - 1];
    }

    fn lowerAll(l: *Lower) Allocator.Error!void {
        const n = l.t.rows.len;
        l.vals = try l.arena().alloc(Val, n);
        l.block_end = try l.arena().alloc(u32, n);
        @memset(l.block_end, 0);
        l.cause = try l.arena().alloc(u32, n);
        @memset(l.cause, 0);
        try l.findBlocks();
        var depth: u32 = 0;
        var outputs: u32 = 0;
        for (0..n) |i| {
            const name = l.opName(i);
            if (std.mem.eql(u8, name, "block_begin")) depth += 1;
            if (std.mem.eql(u8, name, "output")) outputs += 1;
            l.vals[i] = if (depth > 0) .in_block else try l.lowerRow(i);
            if (l.vals[i] == .node and std.mem.endsWith(u8, l.r.path, ".lvs")) {
                const node = &l.vals[i].node;
                const fallback = try l.arena().print("layer.{d}", .{i});
                node.id = try l.named(node.id, i, fallback);
            }
            if (l.vals[i] == .bad) l.cause[i] = l.inputCause(i) orelse @intCast(i);
            if (std.mem.eql(u8, name, "block_end")) depth -= 1;
        }
        assert(depth == 0 or l.t.errors.items.len > 0);
        try l.reportErrors();
        for (0..n) |i| if (l.vals[i] == .block) {
            try l.rowAt(.@"error", .unsupported, i, "'{s}' with a block: a check-time callback " ++
                "whose result no layer takes; not lowered", .{l.opName(i)});
        };
        try l.r.row(
            .info,
            .assumed,
            0,
            "run {d}: {d} calls traced, {d} .output",
            .{ l.run, n, outputs },
        );
    }

    /// Fills `block_end` for every row with a block (`block_begin @row` .. `block_end @row`).
    /// The cause row of the first `bad` value row `i` takes, as receiver or argument.
    fn inputCause(l: *const Lower, i: usize) ?u32 {
        const recv = l.t.rows.items(.recv)[i];
        if (recv != .none and l.vals[@backingInt(recv)] == .bad) return l.cause[@backingInt(recv)];
        for (l.t.args(l.t.rows.items(.args)[i])) |a| {
            if (a == .proxy and a.proxy < i and l.vals[a.proxy] == .bad) return l.cause[a.proxy];
        }
        return null;
    }

    fn findBlocks(l: *Lower) Allocator.Error!void {
        const recv = l.t.rows.items(.recv);
        for (0..l.t.rows.len) |i| {
            if (!std.mem.eql(u8, l.opName(i), "block_end")) continue;
            if (recv[i] == .none) continue;
            l.block_end[@backingInt(recv[i])] = @intCast(i + 1);
        }
    }

    fn reportErrors(l: *Lower) Allocator.Error!void {
        for (l.t.errors.items) |e| {
            const code: schema.Code = if (e.kind == .@"error") .unknown_construct else .unsupported;
            const what = switch (e.kind) {
                .@"error" => "the run stopped: a Ruby error the stubs do not cover",
                .denied => "the sandbox refused it; the run stopped",
                .budget => "the instruction budget ran out; the run stopped",
                .memory => "the memory cap was reached; the run stopped",
                .not_found => "an included file was not found",
            };
            const at = l.where(e.file, e.line);
            try l.r.row(.@"error", code, at.line, "{s}{s}{s}: {s}", .{
                at.path, if (at.path.len > 0) ": " else "", what, l.t.str(e.msg),
            });
        }
    }

    fn lowerRow(l: *Lower, i: usize) Allocator.Error!Val {
        assert(i < l.t.rows.len);
        const name = l.opName(i);
        const recv_id = l.t.rows.items(.recv)[i];
        const recv: ?Val = if (recv_id == .none) null else l.vals[@backingInt(recv_id)];
        if (recv) |v| switch (v) {
            .bad, .in_block => {
                if (!std.mem.eql(u8, name, "output")) return .bad;
                const args = l.t.args(l.t.rows.items(.args)[i]);
                const cause = l.cause[@backingInt(recv_id)];
                const later = if (methods.get(l.opName(cause))) |m| m == .deferred else false;
                const severity: schema.Severity = if (later) .warning else .@"error";
                const code: schema.Code = if (later) .deferred else .unsupported;
                try l.rowAt(severity, code, i, "rule '{s}' is not read: its layer needs the " ++
                    "call at line {d}, reported there", .{
                    argStr(l.t, args, 0) orelse "?",
                    l.where(l.t.rows.items(.file)[cause], l.line(cause)).line,
                });
                return .bad;
            },
            .inert => return .inert,
            else => {},
        };
        if (std.mem.startsWith(u8, name, "RBA::")) return l.rba(i, name);
        if (recv == null) if (measures.get(name)) |_| {
            if (l.block_end[i] == 0) return .{ .measure = .{ .name = name, .row = @intCast(i) } };
        };
        if (l.block_end[i] != 0) {
            if (recv) |v| switch (v) {
                .data => |n| return .{ .block = n },
                .node => |n| if (n.kind == .region and std.mem.eql(u8, name, "select")) {
                    return l.selectBlock(i, n);
                },
                .netlist => return l.deferred(i),
                else => {},
            };
            return l.unsupported(i, "'{s}' with a block, on {s}: only a per-polygon block over " ++
                "a layer's data is read", .{ name, if (recv) |v| @tagName(v) else "nothing" });
        }
        const m = methods.get(name) orelse {
            if (std.mem.endsWith(u8, l.r.path, ".lvs")) return l.deferred(i);
            try l.rowAt(.@"error", .unknown_construct, i, "'{s}': not a KLayout DRC method this " ++
                "reader knows; the run went on with a stand-in", .{name});
            return .bad;
        };
        return l.dispatch(i, name, m, recv);
    }

    fn rba(l: *Lower, i: usize, name: []const u8) Allocator.Error!Val {
        if (std.mem.eql(u8, name, "RBA::Region.new")) return .new_region;
        try l.rowAt(
            .info,
            .skipped,
            i,
            "'{s}': an RBA object; nothing here for the rules",
            .{name},
        );
        return .inert;
    }

    /// The node `recv` is, or null after a row.
    fn recvNode(l: *Lower, i: usize, recv: ?Val, name: []const u8) Allocator.Error!?Node {
        if (recv) |v| if (v == .node) return v.node;
        try l.rowAt(.@"error", .unsupported, i, "'{s}' called on {s}, not on a layer", .{
            name, if (recv) |v| @tagName(v) else "nothing",
        });
        return null;
    }

    fn dispatch(l: *Lower, i: usize, name: []const u8, m: Method, recv: ?Val) Allocator.Error!Val {
        assert(i < l.t.rows.len);
        const args = l.t.args(l.t.rows.items(.args)[i]);
        switch (m) {
            .setting => {
                try l.rowAt(.info, .skipped, i, "'{s}': a run setting; no rule", .{name});
                return .none;
            },
            .def => {
                try l.rowAt(.info, .skipped, i, "the deck defines '{s}'; its body runs " ++
                    "(and is lowered) where it is called", .{argStr(l.t, args, 0) orelse "?"});
                return .none;
            },
            .deferred => {
                try l.rowAt(.warning, .deferred, i, "'{s}': no canonical setting", .{name});
                return .bad;
            },
            .option => |o| return l.option(i, name, o, args),
            .antenna => return l.antenna(i, args),
            .layout => return l.layout(i, name, recv, args),
            .input => return l.gdsInput(i, recv, args),
            .connect => |k| return l.connect(i, k, args),
            .extractor => |class| return l.extractor(i, class, args),
            .extract => return l.extract(i, args),
            .netlist => |side| return .{ .netlist = side },
            .geometry => |op| return l.made(i, op, &.{}, &.{}, .region),
            .compare => |k| return l.compare(i, k, recv, args),
            .new_layer => return l.newLayer(i, args),
            .data => return .{ .data = (try l.recvNode(i, recv, name)) orelse return .bad },
            .compare_op => |cmp| return l.compared(i, name, cmp, recv, args),
            .query => return .inert,
            .keyword => return .{ .keyword = name },
            .no_form => |why| return l.unsupported(i, "'{s}': {s}, which has no canonical " ++
                "form", .{ name, why }),
            else => {},
        }
        const node = (try l.recvNode(i, recv, name)) orelse return .bad;
        return l.layerMethod(i, name, m, node, args);
    }

    /// Same-dialect LVS geometry with fixed methods and typed operands.
    fn localGeometry(
        l: *Lower,
        i: usize,
        n: Node,
        name: []const u8,
        args: []const exec.Arg,
    ) Allocator.Error!Val {
        var opts: std.ArrayList(Opt) = .empty;
        try opts.appendSlice(l.arena(), &.{
            try l.word(.what, name), try l.word(.language, "klayout"),
        });
        var ins: std.ArrayList(NodeId) = .empty;
        try ins.append(l.arena(), n.id);
        if (std.mem.eql(u8, name, "texts")) {
            if (args.len != 1 or args[0] != .str) return l.deferred(i);
            try opts.append(l.arena(), try l.word(.cells, l.t.str(args[0].str)));
        } else if (std.mem.eql(u8, name, "extended")) {
            if (args.len != 5 or args[0] != .hash) return l.deferred(i);
            for (0..2) |j| {
                const k = wordArg(l.t, args[1 + 2 * j]) orelse return l.deferred(i);
                const v = lengthOf(args[2 + 2 * j]) orelse return l.deferred(i);
                const key: Key = if (std.mem.eql(u8, k, "in")) .dx else .dy;
                if (key == .dy and !std.mem.eql(u8, k, "out")) return l.deferred(i);
                try opts.append(l.arena(), .{ .key = key, .value = .{ .len = v } });
            }
        } else if (std.mem.endsWith(u8, name, "overlapping")) {
            const other = try l.argNode(i, args, 0, name) orelse return .bad;
            try ins.append(l.arena(), other.id);
        } else if (args.len != 0) return l.deferred(i);
        assert(ins.items.len >= 1);
        assert(ins.items.len <= 2);
        return l.made(i, .@"opaque", ins.items, opts.items, .region);
    }

    /// `edges.extended_in(d)`, `extended_out(d)`: the area `d` deep along each edge, into or
    /// away from the polygon the edge came from, as long as the edge.
    fn extendEdges(
        l: *Lower,
        i: usize,
        name: []const u8,
        side: Side,
        n: Node,
        args: []const exec.Arg,
    ) Allocator.Error!Val {
        assert(i < l.t.rows.len);
        if (n.kind != .edges or args.len != 1) return l.unsupported(i, "'{s}' takes one " ++
            "distance, on edges", .{name});
        const d = (try l.argLength(i, args[0], name)) orelse return .bad;
        const key: Key = if (side == .in) .inward else .outward;
        return l.made(i, .extended, &.{n.id}, &.{.{ .key = key, .value = .{ .len = d } }}, .region);
    }

    fn layerMethod(
        l: *Lower,
        i: usize,
        name: []const u8,
        m: Method,
        n: Node,
        args: []const exec.Arg,
    ) Allocator.Error!Val {
        assert(i < l.t.rows.len);
        return switch (m) {
            .local_geometry => l.localGeometry(i, n, name, args),
            .extend_edges => |side| l.extendEdges(i, name, side, n, args),
            .boolean => |op| l.boolean(i, name, op, n, args),
            .size => l.size(i, n, args),
            .selector => |s| l.selector(i, name, s, n, args),
            .filter => |f| l.filter(i, name, f, n, args),
            .shape => |s| l.shape(i, s, n),
            .check => |c| l.check(i, name, c, n, args),
            .drc => l.universal(i, n, args),
            .output => l.output(i, n, args),
            .edges => l.made(i, .edges, &.{n.id}, &.{}, .edges),
            .first => l.pairPart(i, name, .first, n),
            .second => l.pairPart(i, name, .second, n),
            .polygons => l.polygons(i, n, args),
            .part => |op| l.part(i, name, op, n, args),
            .merged => l.merged(i, n, args),
            .snap => l.snap(i, n, args),
            .ongrid => l.ongrid(i, n, args),
            .bbox => |b| l.bboxFilter(i, name, b, n, args),
            else => unreachable,
        };
    }

    // ---- values ----

    fn made(
        l: *Lower,
        i: usize,
        op: Op,
        inputs: []const NodeId,
        opts: []const Opt,
        kind: Kind,
    ) Allocator.Error!Val {
        const id = try l.g().node(l.arena(), op, inputs, opts);
        return .{ .node = .{ .id = id, .kind = kind, .row = @intCast(i) } };
    }

    fn word(l: *Lower, key: Key, w: []const u8) Allocator.Error!Opt {
        return .{ .key = key, .value = .{ .name = try l.g().intern(l.arena(), w) } };
    }

    /// The node argument `k` stands for, or null after a row (none when it was `bad`).
    fn argNode(
        l: *Lower,
        i: usize,
        args: []const exec.Arg,
        k: usize,
        name: []const u8,
    ) Allocator.Error!?Node {
        const items = try topItems(l.arena(), args);
        if (k < items.len and args[items[k]] == .proxy) switch (l.vals[args[items[k]].proxy]) {
            .node => |n| return n,
            .bad, .in_block => return null,
            else => {},
        };
        try l.rowAt(
            .@"error",
            .unsupported,
            i,
            "'{s}': argument {d} is not a layer",
            .{ name, k + 1 },
        );
        return null;
    }

    /// A length argument: a float is µm, an integer database units, `x.dbu` a dbu term.
    fn argLength(l: *Lower, i: usize, a: exec.Arg, name: []const u8) Allocator.Error!?Length {
        if (lengthOf(a)) |len| return len;
        try l.rowAt(.@"error", .unsupported, i, "'{s}': {s} is not a length LayoutRack holds " ++
            "(µm plus an exact number of dbu)", .{ name, argText(l.t, a) });
        return null;
    }

    // ---- layers ----

    fn layout(
        l: *Lower,
        i: usize,
        name: []const u8,
        recv: ?Val,
        args: []const exec.Arg,
    ) Allocator.Error!Val {
        assert(i < l.t.rows.len);
        const cells: []const u8 = if (recv) |v| (if (v == .layout) v.layout else "") else blk: {
            if (args.len > 0 and args[0] == .proxy and l.vals[args[0].proxy] == .layout) {
                break :blk l.vals[args[0].proxy].layout;
            }
            break :blk "";
        };
        if (!std.mem.eql(u8, name, "select")) {
            if (std.mem.eql(u8, name, "source") and args.len > 0) {
                try l.rowAt(.info, .skipped, i, "'source': the layout checked is the run's " ++
                    "input", .{});
            }
            return .{ .layout = cells };
        }
        var out: std.ArrayList(u8) = .empty;
        try out.appendSlice(l.arena(), cells);
        for (args) |a| {
            const s = if (a == .str) l.t.str(a.str) else {
                try l.rowAt(.@"error", .unsupported, i, "'select': a cell glob must be a " ++
                    "string", .{});
                return .bad;
            };
            if (out.items.len > 0) try out.append(l.arena(), ' ');
            try out.appendSlice(l.arena(), s);
        }
        return .{ .layout = out.items };
    }

    /// `input`/`polygons(layer, datatype)`, `("L/D")`, `(layer)`: a named GDS layer.
    fn gdsInput(l: *Lower, i: usize, recv: ?Val, args: []const exec.Arg) Allocator.Error!Val {
        assert(i < l.t.rows.len);
        if (recv) |v| if (v == .node) return l.polygons(i, v.node, args);
        const cells: []const u8 = if (recv) |v| (if (v == .layout) v.layout else "") else "";
        const spec = gdsSpec(l.t, args) orelse {
            try l.rowAt(.@"error", .unsupported, i, "'{s}': only (layer, datatype), (layer) and " ++
                "\"layer/datatype\" are read", .{l.opName(i)});
            return .bad;
        };
        var opts: std.ArrayList(Opt) = .empty;
        try opts.append(l.arena(), .{ .key = .layer, .value = .{ .int = spec[0] } });
        if (spec[1]) |d| try opts.append(l.arena(), .{ .key = .datatype, .value = .{ .int = d } });
        if (cells.len > 0) try opts.append(l.arena(), try l.word(.cells, cells));
        const gds = try l.g().node(
            l.arena(),
            if (spec[1] == null) .gds_any else .gds,
            &.{},
            opts.items,
        );
        const fallback = if (spec[1]) |d|
            try l.arena().print("{d}/{d}", .{ spec[0], d })
        else
            try l.arena().print("{d}", .{spec[0]});
        const call = l.opName(i);
        const labels = std.mem.eql(u8, call, "labels") or std.mem.eql(u8, call, "label");
        const purpose = if (labels) "label" else if (std.mem.eql(u8, call, "polygons"))
            "drawing"
        else
            "";
        const key = try l.arena().print("{d}:{s}", .{ @backingInt(gds), purpose });
        const got = try l.r.inputs.getOrPut(l.arena(), key);
        if (!got.found_existing) got.value_ptr.* = try l.define(gds, i, fallback, purpose);
        return .{ .node = .{
            .id = got.value_ptr.*,
            .kind = if (labels) .labels else .region,
            .row = @intCast(i),
        } };
    }

    /// The `ref` naming `id`: made on first use, after the Ruby variable the row's line
    /// assigns (`m1 = polygons(68, 20)`), else `fallback`; unique among the layers.
    fn named(l: *Lower, id: NodeId, i: usize, fallback: []const u8) Allocator.Error!NodeId {
        if (l.g().opOf(id) == .ref) return id;
        if (l.r.named.get(id)) |ref| return ref;
        const ref = try l.define(id, i, fallback, "");
        try l.r.named.put(l.arena(), id, ref);
        return ref;
    }

    fn define(
        l: *Lower,
        id: NodeId,
        i: usize,
        fallback: []const u8,
        purpose: []const u8,
    ) Allocator.Error!NodeId {
        const base = assignedName(lineText(l.r.text, l.line(i))) orelse fallback;
        var name = base;
        var n: u32 = 2;
        while (l.layerExists(name)) : (n += 1) name = try l.arena().print("{s}.{d}", .{ base, n });
        const nm = try l.g().intern(l.arena(), name);
        try l.r.rules.layers.append(l.arena(), .{ .name = nm, .expr = id, .purpose = purpose });
        return l.g().ref(l.arena(), nm);
    }

    fn layerExists(l: *Lower, name: []const u8) bool {
        for (l.r.rules.layers.items) |x| if (std.mem.eql(u8, l.g().str(x.name), name)) return true;
        return false;
    }

    fn boolean(
        l: *Lower,
        i: usize,
        name: []const u8,
        op: Op,
        n: Node,
        args: []const exec.Arg,
    ) Allocator.Error!Val {
        const other = (try l.argNode(i, args, 0, name)) orelse return .bad;
        return l.made(i, op, &.{ n.id, other.id }, &.{}, n.kind);
    }

    /// `sized(d)`, `sized(dx, dy)`, each with an optional corner mode keyword (KLayout's default
    /// `square_limit` keeps square corners). A number is always a distance, an integer in dbu:
    /// KLayout refuses a third value, so `sized(55.nm, 0)` is dx 55 nm, dy 0.
    fn size(l: *Lower, i: usize, n: Node, args: []const exec.Arg) Allocator.Error!Val {
        assert(i < l.t.rows.len);
        var lens: std.ArrayList(Length) = .empty;
        var corner: []const u8 = "square";
        for (args) |a| switch (a) {
            .proxy => |p| switch (l.vals[p]) {
                .opt => |o| if (o == .corner) {
                    corner = o.corner;
                } else return l.notOption(i, "sized"),
                else => return l.notOption(i, "sized"),
            },
            .str => |s| {
                const mode = methods.get(l.t.str(s)) orelse return l.notOption(i, "sized");
                corner = switch (mode) {
                    .option => |o| if (o == .corner) o.corner else return l.notOption(i, "sized"),
                    else => return l.notOption(i, "sized"),
                };
            },
            else => try lens.append(l.arena(), (try l.argLength(i, a, "sized")) orelse return .bad),
        };
        if (corner.len == 0) return l.unsupported(i, "'sized': that corner mode has no " ++
            "canonical corner", .{});
        if (lens.items.len == 0 or lens.items.len > 2) return l.unsupported(
            i,
            "'sized' needs one or two distances",
            .{},
        );
        const dy = lens.items[lens.items.len - 1];
        return l.made(i, .size, &.{n.id}, &.{
            .{ .key = .dx, .value = .{ .len = lens.items[0] } },
            .{ .key = .dy, .value = .{ .len = dy } },
            try l.word(.corner, corner),
        }, .region);
    }

    fn unsupported(
        l: *Lower,
        i: usize,
        comptime fmt: []const u8,
        args: anytype,
    ) Allocator.Error!Val {
        try l.rowAt(.@"error", .unsupported, i, fmt, args);
        return .bad;
    }

    fn notOption(l: *Lower, i: usize, name: []const u8) Allocator.Error!Val {
        return l.unsupported(i, "'{s}': an argument it does not take", .{name});
    }

    fn selector(
        l: *Lower,
        i: usize,
        name: []const u8,
        s: Selector,
        n: Node,
        args: []const exec.Arg,
    ) Allocator.Error!Val {
        const other = (try l.argNode(i, args, 0, name)) orelse return .bad;
        var opts: std.ArrayList(Opt) = .empty;
        try opts.appendSlice(l.arena(), negated(s.negate));
        if (args.len > 1) if (try l.countRange(i, name, args[1..])) |count| {
            try opts.append(l.arena(), try l.word(.count, count));
        } else return .bad;
        return l.made(i, s.op, &.{ n.id, other.id }, opts.items, n.kind);
    }

    /// A selector's count argument, `(n)`, `(min, max)` or `(min..max)`, as the text `min..max`
    /// or `min..`; null after a row. KLayout reads `(n)` as at least n, `max` as inclusive and a
    /// `...` range as `..` too (measured on KLayout 0.30.8); no bound at all is no `count`.
    fn countRange(
        l: *Lower,
        i: usize,
        name: []const u8,
        rest: []const exec.Arg,
    ) Allocator.Error!?[]const u8 {
        assert(rest.len > 0);
        const ends: []const exec.Arg = if (rest.len == 3 and rest[0] == .range) rest[1..] else rest;
        const fits = ends.len >= 1 and ends.len <= 2 and (rest.len != 3 or rest[0] == .range);
        var lim: [2]?i64 = .{ null, null };
        for (if (fits) ends else &.{}, 0..) |e, k| switch (e) {
            .int => |v| if (v >= 0) {
                lim[k] = v;
            } else {
                try l.rowAt(.@"error", .unsupported, i, "'{s}': a negative count", .{name});
                return null;
            },
            .nil => {},
            else => {
                try l.rowAt(.@"error", .unsupported, i, "'{s}': {s} is not a count", .{
                    name, argText(l.t, e),
                });
                return null;
            },
        };
        if (!fits) {
            try l.rowAt(.@"error", .unsupported, i, "'{s}': only (n), (min, max) and " ++
                "(min..max) counts are read", .{name});
            return null;
        }
        const lo = if (ends.len == 1 and rest.len == 1) lim[0] else lim[0] orelse 0;
        if (lo == null) return "0..";
        if (lim[1]) |hi| return try l.arena().print("{d}..{d}", .{ lo.?, hi });
        return try l.arena().print("{d}..", .{lo.?});
    }

    fn shape(l: *Lower, i: usize, s: Shape, n: Node) Allocator.Error!Val {
        return l.made(i, s.op, &.{n.id}, negated(s.negate), .region);
    }

    fn pairPart(l: *Lower, i: usize, name: []const u8, op: Op, n: Node) Allocator.Error!Val {
        if (n.kind != .pairs) return l.unsupported(i, "'{s}' on a layer of {t}, not edge " ++
            "pairs", .{ name, n.kind });
        return l.made(i, op, &.{n.id}, &.{}, .edges);
    }

    /// `polygons(e)` on edge pairs: each as a polygon grown by `e` (0 when absent);
    /// on polygons, the layer itself.
    fn polygons(l: *Lower, i: usize, n: Node, args: []const exec.Arg) Allocator.Error!Val {
        if (n.kind == .region) return .{ .node = n };
        if (n.kind != .pairs) return l.unsupported(i, "'polygons' on edges", .{});
        var e: Length = .{ .um = .zero };
        if (args.len > 0) e = (try l.argLength(i, args[0], "polygons")) orelse return .bad;
        return l.made(
            i,
            .to_region,
            &.{n.id},
            &.{.{ .key = .value, .value = .{ .len = e } }},
            .region,
        );
    }

    fn part(
        l: *Lower,
        i: usize,
        name: []const u8,
        op: Op,
        n: Node,
        args: []const exec.Arg,
    ) Allocator.Error!Val {
        const other = (try l.argNode(i, args, 0, name)) orelse return .bad;
        return l.made(i, op, &.{ n.id, other.id }, &.{}, .edges);
    }

    fn merged(l: *Lower, i: usize, n: Node, args: []const exec.Arg) Allocator.Error!Val {
        if (args.len == 0) return l.made(i, .merge, &.{n.id}, &.{}, .region);
        if (args.len == 1 and args[0] == .int) return l.made(i, .merge, &.{n.id}, &.{
            .{ .key = .min_count, .value = .{ .int = args[0].int } },
        }, .region);
        return l.unsupported(i, "'merged': only no argument or an overlap count is read", .{});
    }

    fn snap(l: *Lower, i: usize, n: Node, args: []const exec.Arg) Allocator.Error!Val {
        if (args.len != 1) return l.unsupported(i, "'snap': only one grid is read", .{});
        const v = (try l.argLength(i, args[0], "snap")) orelse return .bad;
        return l.made(i, .snap, &.{n.id}, &.{.{ .key = .value, .value = .{ .len = v } }}, n.kind);
    }

    /// `ongrid(g)` / `ongrid(gx, gy)`: vertices off the grid, a check.
    fn ongrid(l: *Lower, i: usize, n: Node, args: []const exec.Arg) Allocator.Error!Val {
        if (args.len == 0 or args.len > 2) return l.unsupported(i, "'ongrid' takes one or " ++
            "two grids", .{});
        const gx = (try l.argLength(i, args[0], "ongrid")) orelse return .bad;
        if (args.len == 1) return l.made(
            i,
            .off_grid,
            &.{n.id},
            &.{.{ .key = .value, .value = .{ .len = gx } }},
            .pairs,
        );
        const gy = (try l.argLength(i, args[1], "ongrid")) orelse return .bad;
        return l.made(i, .off_grid, &.{n.id}, &.{
            .{ .key = .grid_x, .value = .{ .len = gx } },
            .{ .key = .grid_y, .value = .{ .len = gy } },
        }, .pairs);
    }

    /// `with_*`/`without_*`: `(v)` is `eq v`; `(lo, hi)` or `(lo..hi)` is `lo <= x < hi`, a
    /// nil end unbounded; `without_` is the complement.
    fn filter(
        l: *Lower,
        i: usize,
        name: []const u8,
        f: Filter,
        n: Node,
        args: []const exec.Arg,
    ) Allocator.Error!Val {
        assert(i < l.t.rows.len);
        var input = n;
        if (f.op == .with_angle and n.kind == .region) {
            input = (try l.made(i, .edges, &.{n.id}, &.{}, .edges)).node;
        }
        var rest = args;
        var absolute = false;
        while (rest.len > 0 and rest[rest.len - 1] == .proxy) {
            const kw = switch (l.vals[rest[rest.len - 1].proxy]) {
                .keyword => |k| k,
                else => break,
            };
            if (f.op != .with_angle or !std.mem.eql(u8, kw, "absolute")) return l.unsupported(
                i,
                "'{s}' with '{s}': the edges of an edge pair, which has no canonical form",
                .{ name, kw },
            );
            absolute = true;
            rest = rest[0 .. rest.len - 1];
        }
        // `with_holes` alone selects every polygon with a hole (drc_ref_layer.html).
        if (f.op == .with_holes and rest.len == 0) {
            const id = try l.cmpNode(f.op, input.id, if (f.negate) "lt" else "ge", .{ .int = 1 });
            return .{ .node = .{ .id = id, .kind = input.kind, .row = @intCast(i) } };
        }
        const b = (try l.bounds(i, name, f.op, rest)) orelse return .bad;
        if (absolute) return l.absoluteAngle(i, name, f.negate, input, b);
        const kind = input.kind;
        if (b.exact) |v| {
            const id = try l.cmpNode(f.op, input.id, if (f.negate) "ne" else "eq", v);
            return .{ .node = .{ .id = id, .kind = kind, .row = @intCast(i) } };
        }
        if (!f.negate) {
            var cur = input.id;
            if (b.lo) |v| cur = try l.cmpNode(f.op, cur, "ge", v);
            if (b.hi) |v| cur = try l.cmpNode(f.op, cur, "lt", v);
            if (cur == input.id) return l.unsupported(i, "'{s}' with no bound", .{name});
            return .{ .node = .{ .id = cur, .kind = kind, .row = @intCast(i) } };
        }
        if (b.lo != null and b.hi != null) {
            const below = try l.cmpNode(f.op, input.id, "lt", b.lo.?);
            const above = try l.cmpNode(f.op, input.id, "ge", b.hi.?);
            return l.made(i, .@"or", &.{ below, above }, &.{}, kind);
        }
        const id = if (b.lo) |v|
            try l.cmpNode(f.op, input.id, "lt", v)
        else if (b.hi) |v|
            try l.cmpNode(f.op, input.id, "ge", v)
        else
            return l.unsupported(i, "'{s}' with no bound", .{name});
        return .{ .node = .{ .id = id, .kind = kind, .row = @intCast(i) } };
    }

    /// `with_angle(.., absolute)`: an edge sloping down counts with the angle it makes with
    /// the horizontal, so `|angle|` compares, as `angle` or `-angle` does (drc_ref_layer.html:
    /// signed angles are in (-90, 90]). `without_` is the edges not so selected.
    fn absoluteAngle(
        l: *Lower,
        i: usize,
        name: []const u8,
        negate: bool,
        in: Node,
        b: Bounds,
    ) Allocator.Error!Val {
        assert(i < l.t.rows.len);
        const neg = struct {
            fn of(v: ir.Value) ir.Value {
                return .{ .int = -v.int };
            }
        }.of;
        var terms: [2]NodeId = undefined;
        var n: usize = 0;
        if (b.exact) |v| {
            terms[0] = try l.cmpNode(.with_angle, in.id, "eq", v);
            n = 1;
            if (v.int != 0 and v.int != 90) {
                terms[1] = try l.cmpNode(.with_angle, in.id, "eq", neg(v));
                n = 2;
            }
        } else {
            if (b.lo == null and b.hi == null) {
                return l.unsupported(i, "'{s}' with no bound", .{name});
            }
            var up = in.id;
            var down = in.id;
            if (b.lo) |v| up = try l.cmpNode(.with_angle, up, "ge", v);
            if (b.hi) |v| up = try l.cmpNode(.with_angle, up, "lt", v);
            if (b.hi) |v| down = try l.cmpNode(.with_angle, down, "gt", neg(v));
            if (b.lo) |v| down = try l.cmpNode(.with_angle, down, "le", neg(v));
            terms = .{ up, down };
            n = 2;
        }
        var id = if (n == 1) terms[0] else try l.g().node(l.arena(), .@"or", terms[0..n], &.{});
        if (negate) id = try l.g().node(l.arena(), .not, &.{ in.id, id }, &.{});
        return .{ .node = .{ .id = id, .kind = in.kind, .row = @intCast(i) } };
    }

    /// `with_bbox_width|height|min|max|aspect_ratio` (and `without_`): no canonical filter op
    /// measures a bounding box, so a `predicate` over `bbox_*` (schema.zig). KLayout reads
    /// `(v)` as equal, `(lo, hi)` and `(lo..hi)` as `lo <= x < hi`, nil an open end
    /// (drc_ref_layer.html, "with_bbox_max"); the aspect ratio is the larger side over the
    /// smaller; the area ratio is the bounding box's area over the polygon's.
    fn bboxFilter(
        l: *Lower,
        i: usize,
        name: []const u8,
        b: BBox,
        n: Node,
        args: []const exec.Arg,
    ) Allocator.Error!Val {
        assert(i < l.t.rows.len);
        const ranged = args.len == 3 and args[0] == .range;
        const ends: []const exec.Arg = if (ranged) args[1..3] else args;
        if (n.kind != .region or ends.len == 0 or ends.len > 2) return l.unsupported(i, "'{s}': " ++
            "only (v), (lo, hi) and (lo..hi) on polygons are read", .{name});
        const ratio = std.mem.endsWith(u8, b.measure, "_ratio");
        var v: [2]?Decimal = .{ null, null };
        for (ends, 0..) |e, k| if (e != .nil) {
            const um = if (ratio) decimalOf(e) else if (lengthOf(e)) |x|
                (if (x.plain()) x.um else null)
            else
                null;
            v[k] = um orelse return l.unsupported(i, "'{s}': {s} is not a µm length or " ++
                "a ratio", .{ name, argText(l.t, e) });
        };
        var text: std.ArrayList(u8) = .empty;
        const a = l.arena();
        if (b.negate) try text.appendSlice(a, "!(");
        const m = b.measure;
        if (ends.len == 1 and !ranged) {
            try text.print(a, "{s} == {f}", .{ m, v[0].? });
        } else if (v[0] != null and v[1] != null) {
            try text.print(a, "{s} >= {f} && {s} < {f}", .{ m, v[0].?, m, v[1].? });
        } else if (v[0]) |x| {
            try text.print(a, "{s} >= {f}", .{ m, x });
        } else if (v[1]) |x| {
            try text.print(a, "{s} < {f}", .{ m, x });
        } else return l.unsupported(i, "'{s}' with no bound", .{name});
        if (b.negate) try text.append(a, ')');
        return l.made(i, .predicate, &.{n.id}, &.{try l.word(.what, text.items)}, .region);
    }

    fn cmpNode(
        l: *Lower,
        op: Op,
        input: NodeId,
        cmp: []const u8,
        v: ir.Value,
    ) Allocator.Error!NodeId {
        return l.g().node(
            l.arena(),
            op,
            &.{input},
            &.{ .{ .key = .value, .value = v }, try l.word(.cmp, cmp) },
        );
    }

    const Bounds = struct { exact: ?ir.Value = null, lo: ?ir.Value = null, hi: ?ir.Value = null };

    fn bounds(
        l: *Lower,
        i: usize,
        name: []const u8,
        op: Op,
        args: []const exec.Arg,
    ) Allocator.Error!?Bounds {
        assert(i < l.t.rows.len);
        if (args.len == 1 and args[0] != .range) {
            return .{ .exact = (try l.filterValue(i, name, op, args[0])) orelse return null };
        }
        const ranged = args.len == 3 and args[0] == .range;
        const ends: []const exec.Arg = if (ranged) args[1..3] else if (args.len == 2) args else {
            try l.rowAt(.@"error", .unsupported, i, "'{s}': only (v), (lo, hi) and (lo..hi) " ++
                "are read", .{name});
            return null;
        };
        // KLayout reads `lo..hi` as `lo <= x < hi` too (docs/verification.md 1: half-open).
        var b: Bounds = .{};
        if (ends[0] != .nil) b.lo = (try l.filterValue(i, name, op, ends[0])) orelse return null;
        if (ends[1] != .nil) b.hi = (try l.filterValue(i, name, op, ends[1])) orelse return null;
        if (b.lo) |v| if (isZero(v) and op != .with_angle) {
            b.lo = null; // every area, length and hole count is at least 0
        };
        return b;
    }

    fn filterValue(
        l: *Lower,
        i: usize,
        name: []const u8,
        op: Op,
        a: exec.Arg,
    ) Allocator.Error!?ir.Value {
        switch (schema.keyType(op, .value)) {
            .length => return .{ .len = (try l.argLength(i, a, name)) orelse return null },
            .area => if (decimalOf(a)) |d| {
                if (a != .int or d.isZero()) return .{ .area = d };
            },
            .int => if (decimalOf(a)) |d| if (d.toInt()) |v| return .{ .int = v },
            else => {},
        }
        try l.rowAt(.@"error", .unsupported, i, "'{s}': {s} is not a value it takes (areas " ++
            "in µm², " ++
            "angles and counts whole)", .{ name, argText(l.t, a) });
        return null;
    }

    // ---- checks ----

    fn option(
        l: *Lower,
        i: usize,
        name: []const u8,
        o: OptionKind,
        args: []const exec.Arg,
    ) Allocator.Error!Val {
        assert(i < l.t.rows.len);
        return .{ .opt = switch (o) {
            .metric => |m| .{ .metric = m },
            .shielded => |s| .{ .shielded = s },
            .whole_edges => .whole_edges,
            .corners_ignored => .corners_ignored,
            .rect => |w| .{ .rect = w },
            .corner => |c| .{ .corner = c },
            .angle_limit => blk: {
                const d = if (args.len == 1) decimalOf(args[0]) else null;
                const v = if (d) |x| x.toInt() else null;
                if (v == null) return l.unsupported(i, "'angle_limit': only a whole number " ++
                    "of degrees is read", .{});
                break :blk .{ .angle_limit = v.? };
            },
            .projection_limits => blk: {
                const ranged = args.len == 3 and args[0] == .range;
                const ends: []const exec.Arg = if (ranged) args[1..] else args;
                if (ends.len != 2) return l.unsupported(i, "'projection_limits': (min, max) " ++
                    "or (min..max)", .{});
                var p: [2]?Length = .{ null, null };
                for (ends, &p) |a, *x| if (a != .nil) {
                    x.* = (try l.argLength(i, a, name)) orelse return .bad;
                };
                break :blk .{ .projection = p };
            },
            .unknown => blk: {
                try l.rowAt(.@"error", .unsupported, i, "check option '{s}' has no canonical " ++
                    "key; the check is read without it", .{name});
                break :blk .{ .unknown = name };
            },
        } };
    }

    /// A dimensional check: its inputs in canonical order, its value, the options given and
    /// KLayout's defaults for the rest.
    fn check(
        l: *Lower,
        i: usize,
        name: []const u8,
        spec: CheckSpec,
        n: Node,
        args: []const exec.Arg,
    ) Allocator.Error!Val {
        var inputs: [2]NodeId = .{ n.id, n.id };
        var first: usize = 0;
        if (spec.two) {
            const other = (try l.argNode(i, args, 0, name)) orelse return .bad;
            inputs = if (spec.swap) .{ other.id, n.id } else .{ n.id, other.id };
            first = 1;
        }
        var b: CheckBuild = .{};
        const items = try topItems(l.arena(), args);
        for (items[first..]) |k| try l.checkArg(i, name, args[k], &b) orelse return .bad;
        const v = b.value orelse return l.unsupported(i, "'{s}' with no distance", .{name});
        const opts = try l.checkOpts(spec, "lt", v, b);
        return l.made(i, spec.op, inputs[0..@as(usize, if (spec.two) 2 else 1)], opts, .pairs);
    }

    const CheckBuild = struct {
        value: ?Length = null,
        opts: std.ArrayList(CheckOpt) = .empty,
    };

    /// One argument of a check: its distance or an option. Null after a row.
    fn checkArg(
        l: *Lower,
        i: usize,
        name: []const u8,
        a: exec.Arg,
        b: *CheckBuild,
    ) Allocator.Error!?void {
        assert(i < l.t.rows.len);
        if (a == .proxy) switch (l.vals[a.proxy]) {
            .opt => |o| return try b.opts.append(l.arena(), o),
            .bad => return null,
            // `projecting >= v` is `projection_limits(v..nil)`, `< v` the upper limit
            // (drc_ref_layer.html, "projecting (in condition)"); `>`, `<=` and `==` differ at
            // the bound.
            .compared => |c| if (std.mem.eql(u8, c.m.name, "projecting")) {
                const v = (try l.argLength(i, c.value, name)) orelse return null;
                const p: [2]?Length = if (std.mem.eql(u8, c.cmp, "ge"))
                    .{ v, null }
                else if (std.mem.eql(u8, c.cmp, "lt"))
                    .{ null, v }
                else {
                    try l.rowAt(.@"error", .unsupported, i, "'projecting {s}': only >= and < " ++
                        "are read", .{c.cmp});
                    return null;
                };
                return try b.opts.append(l.arena(), .{ .projection = p });
            } else {
                try l.rowAt(.@"error", .unsupported, i, "'{s}': argument is not an option", .{
                    name,
                });
                return null;
            },
            else => {
                try l.rowAt(
                    .@"error",
                    .unsupported,
                    i,
                    "'{s}': argument is not an option",
                    .{name},
                );
                return null;
            },
        };
        if (b.value != null) {
            try l.rowAt(.@"error", .unsupported, i, "'{s}': a second distance", .{name});
            return null;
        }
        b.value = (try l.argLength(i, a, name)) orelse return null;
    }

    fn checkOpts(
        l: *Lower,
        spec: CheckSpec,
        cmp: []const u8,
        v: Length,
        b: CheckBuild,
    ) Allocator.Error![]const Opt {
        var metric: []const u8 = "euclidean";
        var shielded = true;
        var angle_limit: i64 = 90;
        var corner_touch: []const u8 = "measured";
        var out: std.ArrayList(Opt) = .empty;
        var rect: std.ArrayList(u8) = .empty;
        const a = l.arena();
        try out.append(a, .{ .key = .value, .value = .{ .len = v } });
        for (b.opts.items) |o| switch (o) {
            .metric => |m| metric = m,
            .shielded => |s| shielded = s,
            .angle_limit => |x| angle_limit = x,
            .corners_ignored => corner_touch = "ignored",
            .whole_edges => try out.append(a, .{ .key = .whole_edges, .value = .{ .flag = true } }),
            .rect => |w| try rect.print(a, "{s}{s}", .{ if (rect.items.len == 0) "" else " ", w }),
            .projection => |p| {
                if (p[0]) |x| try out.append(
                    a,
                    .{ .key = .min_projection, .value = .{ .len = x } },
                );
                if (p[1]) |x| try out.append(
                    a,
                    .{ .key = .max_projection, .value = .{ .len = x } },
                );
            },
            .corner, .unknown => {},
        };
        try out.append(a, .{ .key = .shielded, .value = .{ .flag = shielded } });
        try out.append(a, try l.word(.corner_touch, corner_touch));
        try out.appendSlice(a, &.{
            try l.word(.metric, metric), try l.word(.cmp, cmp), try l.word(.angled, "normal"),
        });
        // KLayout's default angle limit measures acute tips; another limit is stated as is.
        try out.append(a, if (angle_limit == 90)
            try l.word(.acute, "measured")
        else
            .{ .key = .angle_limit, .value = .{ .int = angle_limit } });
        if (rect.items.len > 0) try out.append(a, try l.word(.rect_filter, rect.items));
        if (spec.scope) |s| try out.append(a, try l.word(.scope, s));
        if (spec.op == .enclose) try out.appendSlice(
            a,
            &.{ try l.word(.zero_enclosure, "flagged"), try l.word(.outside, "ignored") },
        );
        assert(out.items.len >= 6);
        return out.items;
    }

    /// `layer.drc(measure cmp value)`: KLayout's universal DRC, where a canonical form exists.
    fn universal(l: *Lower, i: usize, n: Node, args: []const exec.Arg) Allocator.Error!Val {
        assert(i < l.t.rows.len);
        const only = "'drc': only (measurement compared with a value) is read";
        if (args.len != 1 or args[0] != .proxy) return l.unsupported(i, only, .{});
        const c: Compared = switch (l.vals[args[0].proxy]) {
            .compared => |c| c,
            .bad => return .bad,
            else => return l.unsupported(i, only, .{}),
        };
        const m_args = l.t.args(l.t.rows.items(.args)[c.m.row]);
        if (checks.get(c.m.name)) |spec| {
            var b: CheckBuild = .{};
            var first: usize = 0;
            var inputs: [2]NodeId = .{ n.id, n.id };
            if (spec.two) {
                const other = (try l.argNode(i, m_args, 0, c.m.name)) orelse return .bad;
                inputs = if (spec.swap) .{ other.id, n.id } else .{ n.id, other.id };
                first = 1;
            }
            for ((try topItems(l.arena(), m_args))[first..]) |k| {
                try l.checkArg(i, c.m.name, m_args[k], &b) orelse return .bad;
            }
            b.value = (try l.argLength(i, c.value, c.m.name)) orelse return .bad;
            const opts = try l.checkOpts(spec, c.cmp, b.value.?, b);
            return l.made(i, spec.op, inputs[0..@as(usize, if (spec.two) 2 else 1)], opts, .pairs);
        }
        if (m_args.len > 0) return l.unsupported(i, "'drc({s}(...))': arguments are not " ++
            "read", .{c.m.name});
        const f = measures.get(c.m.name).?;
        var input = n;
        if (f == .edge_filter) input = (try l.made(i, .edges, &.{n.id}, &.{}, .edges)).node;
        const v = (try l.filterValue(i, c.m.name, f, c.value)) orelse return .bad;
        return l.made(
            i,
            f,
            &.{input.id},
            &.{ .{ .key = .value, .value = v }, try l.word(.cmp, c.cmp) },
            input.kind,
        );
    }

    /// `measure < value` and the other comparisons: half of a `drc(...)` expression.
    fn compared(
        l: *Lower,
        i: usize,
        name: []const u8,
        cmp: []const u8,
        recv: ?Val,
        args: []const exec.Arg,
    ) Allocator.Error!Val {
        if (recv) |v| if (v == .measure and args.len == 1) {
            return .{ .compared = .{ .m = v.measure, .cmp = cmp, .value = args[0] } };
        };
        return l.unsupported(i, "'{s}' ({s}) of anything but a measurement and a value: " ++
            "no canonical form", .{ name, cmp });
    }

    fn output(l: *Lower, i: usize, n: Node, args: []const exec.Arg) Allocator.Error!Val {
        const id = argStr(l.t, args, 0) orelse return l.unsupported(i, "'output': only a " ++
            "string rule name is read", .{});
        const message = argStr(l.t, args, 1) orelse "";
        const at = l.where(l.t.rows.items(.file)[i], l.line(i));
        try l.r.addCheck(.{
            .id = id,
            .stage = if (l.g().opOf(n.id) == .antenna) .antenna else .drc,
            .message = message,
            .expr = n.id,
            .file = if (at.path.len == 0) l.r.path else at.path,
            .line = at.line,
        }, l.run);
        return .none;
    }

    /// `antenna_check(gate, metal, ratio)` or with `[diode, credit]`: the metal of nets whose
    /// metal area over gate area exceeds `ratio`, and exceeds `ratio + credit * diode area`
    /// (measured in KLayout 0.30.8 and Calibre, docs/verification.md 19).
    fn antenna(l: *Lower, i: usize, args: []const exec.Arg) Allocator.Error!Val {
        assert(i < l.t.rows.len);
        const items = try topItems(l.arena(), args);
        if (items.len != 3 and items.len != 4) return l.unsupported(i, "'antenna_check' takes " ++
            "gate, metal, a ratio and optionally [diode, credit]", .{});
        const gate = (try l.argNode(i, args, 0, "antenna_check")) orelse return .bad;
        const metal = (try l.argNode(i, args, 1, "antenna_check")) orelse return .bad;
        const ratio = numberArg(args[items[2]]) orelse {
            return l.unsupported(i, "'antenna_check': the ratio is not a whole number", .{});
        };
        var opts: std.ArrayList(Opt) = .empty;
        try opts.append(l.arena(), .{ .key = .value, .value = .{ .int = ratio } });
        if (items.len == 4) {
            const at = items[3];
            if (args[at] != .list or args[at].list != 2 or args[at + 1] != .proxy) {
                return l.unsupported(i, "'antenna_check': one [diode, credit] pair is read", .{});
            }
            const credit = numberArg(args[at + 2]) orelse {
                return l.unsupported(i, "'antenna_check': the credit is not a whole number", .{});
            };
            const diode = switch (l.vals[args[at + 1].proxy]) {
                .node => |n| n,
                else => return l.unsupported(i, "'antenna_check': the diode is not a layer", .{}),
            };
            try opts.append(l.arena(), .{
                .key = .diode,
                .value = .{ .name = try l.layerName(diode) },
            });
            try opts.append(l.arena(), .{ .key = .diode_credit, .value = .{ .int = credit } });
        }
        return l.made(i, .antenna, &.{ gate.id, metal.id }, opts.items, .region);
    }

    // ---- LVS ----

    fn connect(
        l: *Lower,
        i: usize,
        call: schema.ConnectKind,
        args: []const exec.Arg,
    ) Allocator.Error!Val {
        assert(i < l.t.rows.len);
        var kind = call;
        var a: ir.Name = undefined;
        var b: ir.Name = undefined;
        if (call == .implicit) {
            if (args.len != 1 and args.len != 2) return l.deferred(i);
            const net = argStr(l.t, args, args.len - 1) orelse return l.deferred(i);
            const first = argStr(l.t, args, 0) orelse return l.deferred(i);
            const cell = if (args.len == 2) first else "*";
            a = try l.g().intern(l.arena(), net);
            b = try l.g().intern(l.arena(), cell);
        } else {
            const first = (try l.argNode(i, args, 0, l.opName(i))) orelse return .bad;
            a = try l.layerName(first);
            if (call == .global) {
                const net = argStr(l.t, args, 1) orelse return l.deferred(i);
                b = try l.g().intern(l.arena(), net);
                if (std.mem.eql(u8, l.opName(i), "soft_connect_global")) {
                    const shared = try l.r.global_layers.getOrPut(l.arena(), b);
                    if (!shared.found_existing) {
                        const id = try l.g().node(l.arena(), .extent, &.{}, &.{});
                        const base = try l.arena().print("global.{s}", .{net});
                        const ref = try l.define(id, i, base, "soft_global");
                        shared.value_ptr.* = l.g().opt(ref, .what).?.name;
                        try l.addConnect(i, .global, shared.value_ptr.*, b);
                    }
                    kind = .soft;
                    b = shared.value_ptr.*;
                }
            } else {
                const other = (try l.argNode(i, args, 1, l.opName(i))) orelse return .bad;
                b = try l.layerName(other);
                if (kind == .hard and (first.kind == .labels or other.kind == .labels)) {
                    kind = .label;
                    if (first.kind == .labels) std.mem.swap(ir.Name, &a, &b);
                }
            }
        }
        try l.addConnect(i, kind, a, b);
        return .none;
    }

    fn addConnect(
        l: *Lower,
        i: usize,
        kind: schema.ConnectKind,
        a: ir.Name,
        b: ir.Name,
    ) Allocator.Error!void {
        const key = try l.arena().print("{t} {d} {d}", .{ kind, @backingInt(a), @backingInt(b) });
        if ((try l.r.connects_seen.getOrPut(l.arena(), key)).found_existing) return;
        try l.r.rules.connects.append(l.arena(), .{
            .a = a,
            .b = b,
            .via = null,
            .kind = kind,
            .line = l.originLine(i),
        });
    }

    fn originLine(l: *Lower, i: usize) u32 {
        return l.where(l.t.rows.items(.file)[i], l.line(i)).line;
    }

    fn deferred(l: *Lower, i: usize) Allocator.Error!Val {
        try l.rowAt(
            .warning,
            .deferred,
            i,
            "'{s}': these LVS arguments have no canonical form",
            .{l.opName(i)},
        );
        return .bad;
    }

    fn layerName(l: *Lower, n: Node) Allocator.Error!ir.Name {
        const fallback = try l.arena().print("derived.{d}", .{l.line(n.row)});
        const ref = try l.named(n.id, n.row, fallback);
        return l.g().opt(ref, .what).?.name;
    }

    fn extractor(
        l: *Lower,
        i: usize,
        class: schema.DeviceClass,
        args: []const exec.Arg,
    ) Allocator.Error!Val {
        const name = argStr(l.t, args, 0) orelse return l.deferred(i);
        const factor = if (args.len >= 2) decimalOf(args[1]) else null;
        if (args.len > @as(usize, if (factor == null) 1 else 2)) {
            try l.rowAt(
                .warning,
                .deferred,
                i,
                "'{s}': custom device class for '{s}'",
                .{ l.opName(i), name },
            );
        }
        return .{ .extractor = .{ .class = class, .name = name, .factor = factor } };
    }

    fn extract(l: *Lower, i: usize, args: []const exec.Arg) Allocator.Error!Val {
        assert(i < l.t.rows.len);
        if (args.len < 2 or args[0] != .proxy or args[1] != .hash) return l.deferred(i);
        const val = l.vals[args[0].proxy];
        if (val != .extractor) return l.deferred(i);
        const ex = val.extractor;
        var roles: std.StringHashMapUnmanaged(ir.Name) = .empty;
        if (args.len - 2 != 2 * @as(usize, args[1].hash)) return l.deferred(i);
        for (0..args[1].hash) |j| {
            const role = wordArg(l.t, args[2 + 2 * j]) orelse return l.deferred(i);
            const arg = args[3 + 2 * j];
            if (arg != .proxy or l.vals[arg.proxy] != .node) return l.deferred(i);
            try roles.put(l.arena(), role, try l.layerName(l.vals[arg.proxy].node));
        }
        var terminals: std.ArrayList(ir.Pair) = .empty;
        var options: std.ArrayList(ir.Pair) = .empty;
        const seed = roles.get(seedRole(ex.class)) orelse return l.deferred(i);
        for (schema.deviceTerminals(ex.class)) |pin| {
            const role = recognitionRole(ex.class, pin, roles.contains("SD"));
            const recognition = roles.get(role);
            const override = try l.arena().print("t{s}", .{pin});
            const terminal = roles.get(override) orelse recognition orelse return l.deferred(i);
            try terminals.append(l.arena(), .{ .key = pin, .value = l.g().str(terminal) });
            if (recognition) |layer| if (terminal != layer or std.mem.eql(u8, role, "SD")) {
                const key = try std.ascii.allocLowerString(l.arena(), role);
                if (pairValue(options.items, key) == null) {
                    try options.append(l.arena(), .{ .key = key, .value = l.g().str(layer) });
                }
            };
        }
        if ((ex.class == .mos3 or ex.class == .mos4) and !roles.contains("SD")) {
            try options.append(l.arena(), .{ .key = "strict", .value = "true" });
        }
        var device: ir.Device = .{
            .name = ex.name,
            .class = ex.class,
            .seed = seed,
            .terminals = terminals.items,
            .params = try deviceMeasures(l.arena(), ex),
            .options = options.items,
        };
        if (@hasField(ir.Device, "line")) device.line = l.originLine(i);
        try l.r.rules.devices.append(l.arena(), device);
        return .none;
    }

    fn compare(
        l: *Lower,
        i: usize,
        kind: schema.CompareKind,
        recv: ?Val,
        args: []const exec.Arg,
    ) Allocator.Error!Val {
        assert(i < l.t.rows.len);
        var row: ir.Compare = .{ .kind = kind, .class = "", .line = l.originLine(i) };
        row.circuit = if (recv) |v| (if (v == .netlist) v.netlist else 0) else 0;
        const call = l.opName(i);
        var words: std.ArrayList([]const u8) = .empty;
        switch (kind) {
            .equate_classes => {
                if (args.len != 2) return l.deferred(i);
                const ref = argStr(l.t, args, 1);
                if (args[0] == .nil or args[1] == .nil) {
                    row.kind = .ignore_class;
                    row.class = argStr(l.t, args, 0) orelse ref orelse return l.deferred(i);
                    row.circuit = if (args[0] == .nil) 2 else 1;
                } else {
                    row.class = argStr(l.t, args, 0) orelse return l.deferred(i);
                    try words.append(l.arena(), ref orelse return l.deferred(i));
                }
                if (std.mem.eql(u8, call, "same_circuits")) try words.append(l.arena(), "circuit");
            },
            .equate_nets => {
                if (args.len < 2 or args.len > 4) return l.deferred(i);
                row.class = argStr(l.t, args, 0) orelse return l.deferred(i);
                if (args.len == 4) {
                    const other = argStr(l.t, args, 2) orelse return l.deferred(i);
                    if (!std.mem.eql(u8, row.class, other)) return l.deferred(i);
                }
                const a = argStr(l.t, args, 1) orelse return l.deferred(i);
                const b = argStr(l.t, args, args.len - 1) orelse return l.deferred(i);
                try words.appendSlice(l.arena(), &.{ a, b });
            },
            .tolerance => {
                if (args.len < 3) return l.deferred(i);
                row.class = argStr(l.t, args, 0) orelse return l.deferred(i);
                const param = argStr(l.t, args, 1) orelse return l.deferred(i);
                const tol = toleranceArgs(l.t, args[2..]) orelse return l.deferred(i);
                try words.appendSlice(l.arena(), &.{
                    param,
                    try l.arena().print("{f}", .{tol.relative}),
                    try l.arena().print("{f}", .{tol.absolute}),
                });
            },
            .prepare => {
                if (args.len != 0) return l.deferred(i);
                if (row.circuit == 0) row.circuit = 1;
                try words.append(l.arena(), call);
            },
            .@"align", .require_pins => if (args.len != 0) return l.deferred(i),
            .max_depth, .max_resistance, .min_capacitance => {
                if (args.len != 1) return l.deferred(i);
                const v = decimalOf(args[0]) orelse return l.deferred(i);
                try words.append(l.arena(), try l.arena().print("{f}", .{v}));
            },
            else => {
                row.class = argStr(l.t, args, 0) orelse return l.deferred(i);
                for (args[1..]) |a| {
                    const arg_text = wordArg(l.t, a) orelse if (a == .int)
                        try l.arena().print("{d}", .{a.int})
                    else
                        return l.deferred(i);
                    try words.append(l.arena(), arg_text);
                }
            },
        }
        row.args = words.items;
        try l.r.rules.compare.append(l.arena(), row);
        return .none;
    }

    // ---- callbacks ----

    /// `DRC::DRCLayer.new(engine, region)`: a layer a deck method built in Ruby. When
    /// `region` is filled by a per-polygon block over a layer's data (`data.each { |p|
    /// out.insert(p) if ... }`), every path through the block's decisions is run
    /// (`leaves`), and the predicate they give becomes a canonical filter, a `predicate`
    /// node, or `opaque` source (PLAN 5.1a).
    fn newLayer(l: *Lower, i: usize, args: []const exec.Arg) Allocator.Error!Val {
        const items = try topItems(l.arena(), args);
        const out: u32 = for (items) |k| {
            if (args[k] == .proxy and l.vals[args[k].proxy] == .new_region) break args[k].proxy;
        } else return l.unsupported(i, "'DRCLayer.new' of a region no callback built", .{});
        const c = l.blockInserting(out) orelse return l.unsupported(i, "'DRCLayer.new': " ++
            "no per-polygon block inserts into its region", .{});
        const src = switch (l.vals[c]) {
            .block => |n| n,
            else => return l.unsupported(i, "'DRCLayer.new': its block does not iterate " ++
                "a layer's data", .{}),
        };
        l.vals[c] = .none; // taken by this layer
        const paths = (try l.leaves(c, false)) orelse return l.opaqueBlock(i, c, src);
        return l.predicate(i, src, paths);
    }

    /// `layer.select { |p| cond }`: the polygons the block answers true for. Each path
    /// through the block's decisions is run as for a callback; a path selects when the last
    /// decision it took was yes (`a`, `a && b` and `a || b` end on the decision that settles
    /// them), so a block with a `!` or no decision is `opaque` source.
    fn selectBlock(l: *Lower, i: usize, src: Node) Allocator.Error!Val {
        assert(i < l.t.rows.len);
        assert(l.block_end[i] != 0);
        const paths = (try l.leaves(i, true)) orelse return l.opaqueBlock(i, i, src);
        return l.predicate(i, src, paths);
    }

    /// The row whose block holds an `insert` into region row `out`.
    fn blockInserting(l: *const Lower, out: u32) ?usize {
        const recv = l.t.rows.items(.recv);
        for (0..l.t.rows.len) |c| {
            if (l.block_end[c] == 0) continue;
            for (c + 1..l.block_end[c]) |j| {
                if (recv[j] == .none or @backingInt(recv[j]) != out) continue;
                if (std.mem.eql(u8, l.opName(j), "insert")) return c;
            }
        }
        return null;
    }

    /// Every path through the decisions of the block of row `c`, each from its own run
    /// with those answers forced (`exec.Options.decide`; earlier decisions answered yes).
    /// Null when a decision is not `property cmp number` on the block's polygon, or a path
    /// has more than `decisions_max`.
    fn leaves(l: *Lower, c: usize, select: bool) Allocator.Error!?[]const Leaf {
        var ord: u32 = 0;
        var before: usize = 0;
        for (0..c) |j| {
            ord += @intFromBool(l.block_end[j] != 0);
            before += @intFromBool(std.mem.eql(u8, l.opName(j), "decide"));
        }
        var out: std.ArrayList(Leaf) = .empty;
        var todo: std.ArrayList([]const u8) = .empty;
        try todo.append(l.arena(), "");
        var runs: u32 = 0;
        while (todo.pop()) |path| : (runs += 1) {
            if (runs >= 1 << decisions_max) return null;
            const decide = try l.arena().alloc(u8, before + path.len);
            @memset(decide[0..before], '1');
            @memcpy(decide[before..], path);
            const t = try l.r.trace(l.rd, decide);
            const leaf = (try leafOf(l.arena(), &t, ord, select)) orelse return null;
            if (leaf.answers.len > decisions_max) return null;
            for (path.len..leaf.answers.len) |j| {
                const next = try l.arena().alloc(u8, j + 1);
                for (next[0..j], leaf.answers[0..j]) |*ch, a| ch.* = if (a) '1' else '0';
                next[j] = '0';
                try todo.append(l.arena(), next);
            }
            try out.append(l.arena(), leaf);
        }
        assert(out.items.len >= 1);
        return out.items;
    }

    /// The filter the paths that insert give: none inserts, the empty layer; all do, the
    /// layer itself; one does, a chain of canonical filters when each comparison has one;
    /// otherwise a `predicate` node over their disjunction.
    fn predicate(l: *Lower, i: usize, src: Node, paths: []const Leaf) Allocator.Error!Val {
        assert(paths.len >= 1);
        var ins: std.ArrayList(Leaf) = .empty;
        for (paths) |f| if (f.inserted) try ins.append(l.arena(), f);
        if (ins.items.len == 0) return l.made(i, .empty, &.{}, &.{}, .region);
        if (ins.items.len == paths.len) return .{ .node = src };
        if (ins.items.len == 1) if (try l.filterChain(src.id, ins.items[0])) |id| {
            return .{ .node = .{ .id = id, .kind = .region, .row = @intCast(i) } };
        };
        var text: std.ArrayList(u8) = .empty;
        const a = l.arena();
        for (ins.items, 0..) |f, n| {
            try text.appendSlice(a, if (n == 0) "(" else " || (");
            for (f.atoms, f.answers, 0..) |atom, yes, k| {
                try text.print(a, "{s}{s}{s} {s} {f}{s}", .{
                    if (k == 0) "" else " && ", if (yes) "" else "!(",
                    atom.measure,               atom.op,
                    atom.value,                 if (yes) "" else ")",
                });
            }
            try text.append(a, ')');
        }
        try l.rowAt(
            .info,
            .assumed,
            i,
            "a check-time block read as the predicate {s}",
            .{text.items},
        );
        return l.made(i, .predicate, &.{src.id}, &.{try l.word(.what, text.items)}, .region);
    }

    /// The path's comparisons as nested canonical filters (`holes >= 1` is
    /// `with_holes(ge 1)`); null when one has no filter.
    fn filterChain(l: *Lower, src: NodeId, f: Leaf) Allocator.Error!?NodeId {
        var cur = src;
        for (f.atoms, f.answers) |atom, yes| {
            const op = atom_filters.get(atom.measure) orelse return null;
            const w = cmp_words.get(atom.op).?;
            const cmp = if (yes) w else invert(w);
            const v: ir.Value = switch (schema.keyType(op, .value)) {
                .int => .{ .int = atom.value.toInt() orelse return null },
                .area => .{ .area = atom.value },
                else => return null,
            };
            cur = try l.cmpNode(op, cur, cmp, v);
        }
        return cur;
    }

    /// The block's source lines as an `opaque` node over the layer it iterates.
    fn opaqueBlock(l: *Lower, i: usize, c: usize, src: Node) Allocator.Error!Val {
        const lo = l.line(c);
        var hi = lo;
        for (c..l.block_end[c]) |j| hi = @max(hi, l.line(j));
        var text: std.ArrayList(u8) = .empty;
        for (lo..hi + 1) |n| try text.print(l.arena(), "{s}\n", .{lineText(l.r.text, @intCast(n))});
        try l.rowAt(.@"error", .unsupported, c, "a check-time block (lines {d}-{d}) that is not " ++
            "a comparison of polygon properties: kept as opaque source", .{ lo, hi });
        const at = l.where(l.t.rows.items(.file)[c], lo);
        return l.made(i, .@"opaque", &.{src.id}, &.{
            try l.word(.what, text.items),
            try l.word(.language, "klayout"),
            try l.word(.file, if (at.path.len == 0) l.r.path else at.path),
            .{ .key = .line, .value = .{ .int = at.line } },
        }, .region);
    }
};

// ---- the table ----

const Selector = struct { op: Op, negate: bool = false };
const Filter = struct { op: Op, negate: bool = false };
const Shape = struct { op: Op, negate: bool = false };

/// A check: canonical op; `two` takes a second layer (first argument); `swap` puts it
/// first (`a.enclosing(b)`: b inside a, canonical `enclose(b, a)`); `scope` for `space`.
const CheckSpec = struct {
    op: Op,
    two: bool = false,
    swap: bool = false,
    scope: ?[]const u8 = null,
};

const OptionKind = union(enum) {
    metric: []const u8,
    shielded: bool,
    whole_edges,
    corners_ignored,
    rect: []const u8,
    corner: []const u8,
    angle_limit,
    projection_limits,
    unknown,
};

const Method = union(enum) {
    /// Recorded and otherwise ignored: run settings, logging.
    setting,
    def,
    /// LVS and antenna calls: phase 6/7.
    deferred,
    /// `antenna_check(gate, metal, ratio [, [diode, credit]])`.
    antenna,
    option: OptionKind,
    layout,
    input,
    connect: schema.ConnectKind,
    compare: schema.CompareKind,
    extractor: schema.DeviceClass,
    extract,
    netlist: u8,
    geometry: Op,
    local_geometry,
    /// `extended_in`, `extended_out`: the area along an edge layer's edges.
    extend_edges: Side,
    new_layer,
    data,
    boolean: Op,
    size,
    selector: Selector,
    filter: Filter,
    shape: Shape,
    check: CheckSpec,
    drc,
    output,
    edges,
    first,
    second,
    polygons,
    part: Op,
    merged,
    snap,
    ongrid,
    compare_op: []const u8,
    /// A question about a layer that carries no geometry (`count`, `forget`, `is_empty?`):
    /// recorded and ignored, as is whatever is called on its answer.
    query,
    /// An option word of another call (`absolute`, `both`), read there.
    keyword,
    /// A step with no canonical form; the text says what it is.
    no_form: []const u8,
    /// `with_bbox_*` and `without_bbox_*`, over a bounding-box measure.
    bbox: BBox,
};

/// Which side of an edge `extended_in` / `extended_out` grow to.
const Side = enum { in, out };

const BBox = struct { measure: []const u8, negate: bool = false };

const checks = std.StaticStringMap(CheckSpec).initComptime(.{
    .{ "width", CheckSpec{ .op = .width } },
    .{ "space", CheckSpec{ .op = .space, .scope = "both" } },
    .{ "notch", CheckSpec{ .op = .space, .scope = "intra" } },
    .{ "isolated", CheckSpec{ .op = .space, .scope = "inter" } },
    .{ "iso", CheckSpec{ .op = .space, .scope = "inter" } },
    .{ "separation", CheckSpec{ .op = .space, .two = true } },
    .{ "sep", CheckSpec{ .op = .space, .two = true } },
    .{ "enclosing", CheckSpec{ .op = .enclose, .two = true, .swap = true } },
    .{ "enc", CheckSpec{ .op = .enclose, .two = true, .swap = true } },
    .{ "enclosed", CheckSpec{ .op = .enclose, .two = true } },
});

/// Universal-DRC measurements that are filters, by their canonical op.
const measures = std.StaticStringMap(Op).initComptime(.{
    .{ "width", .width },
    .{ "space", .space },
    .{ "notch", .space },
    .{ "isolated", .space },
    .{ "separation", .space },
    .{ "enclosing", .enclose },
    .{ "enclosed", .enclose },
    .{ "length", .edge_filter },
    .{ "area", .with_area },
    .{ "with_holes", .with_holes },
    .{ "holes", .with_holes },
    .{ "projecting", .edge_filter },
});

const methods = std.StaticStringMap(Method).initComptime(.{
    // run settings
    .{ "deep", .setting },
    .{ "flat", .setting },
    .{ "tiles", .setting },
    .{ "tile_borders", .setting },
    .{ "no_borders", .setting },
    .{ "threads", .setting },
    .{ "verbose", .setting },
    .{ "report", .setting },
    .{ "log", .setting },
    .{ "info", .setting },
    .{ "warn", .setting },
    .{ "silent", .setting },
    .{ "profile", .setting },
    .{ "target", .setting },
    .{ "puts", .setting },
    .{ "def", .def },
    // layouts and inputs
    .{ "source", .layout },
    .{ "layout", .layout },
    .{ "cell_obj", .layout },
    .{ "select", .layout },
    .{ "input", .input },
    .{ "polygons", .input },
    .{ "extents", .local_geometry },
    .{ "texts", .local_geometry },
    .{ "extended", .local_geometry },
    .{ "not_overlapping", .local_geometry },
    .{ "overlapping", .local_geometry },
    .{ "extent", Method{ .geometry = .extent } },
    .{ "polygon_layer", Method{ .geometry = .empty } },
    // booleans
    .{ "and", Method{ .boolean = .@"and" } },
    .{ "&", Method{ .boolean = .@"and" } },
    .{ "or", Method{ .boolean = .@"or" } },
    .{ "|", Method{ .boolean = .@"or" } },
    .{ "+", Method{ .boolean = .@"or" } },
    .{ "join", Method{ .boolean = .@"or" } },
    .{ "not", Method{ .boolean = .not } },
    .{ "-", Method{ .boolean = .not } },
    .{ "xor", Method{ .boolean = .xor } },
    .{ "^", Method{ .boolean = .xor } },
    .{ "sized", .size },
    .{ "size", .size },
    // selectors
    .{ "interacting", Method{ .selector = .{ .op = .interacting } } },
    .{ "not_interacting", Method{ .selector = .{ .op = .interacting, .negate = true } } },
    .{ "inside", Method{ .selector = .{ .op = .inside } } },
    .{ "not_inside", Method{ .selector = .{ .op = .inside, .negate = true } } },
    .{ "outside", Method{ .selector = .{ .op = .outside } } },
    .{ "not_outside", Method{ .selector = .{ .op = .outside, .negate = true } } },
    .{ "covering", Method{ .selector = .{ .op = .covering } } },
    .{ "not_covering", Method{ .selector = .{ .op = .covering, .negate = true } } },
    // filters
    .{ "with_area", Method{ .filter = .{ .op = .with_area } } },
    .{ "without_area", Method{ .filter = .{ .op = .with_area, .negate = true } } },
    .{ "with_holes", Method{ .filter = .{ .op = .with_holes } } },
    .{ "without_holes", Method{ .filter = .{ .op = .with_holes, .negate = true } } },
    .{ "with_length", Method{ .filter = .{ .op = .edge_filter } } },
    .{ "without_length", Method{ .filter = .{ .op = .edge_filter, .negate = true } } },
    .{ "with_angle", Method{ .filter = .{ .op = .with_angle } } },
    .{ "without_angle", Method{ .filter = .{ .op = .with_angle, .negate = true } } },
    .{ "holes", Method{ .shape = .{ .op = .holes } } },
    .{ "rectangles", Method{ .shape = .{ .op = .rectangles } } },
    .{ "non_rectangles", Method{ .shape = .{ .op = .rectangles, .negate = true } } },
    .{ "squares", Method{ .shape = .{ .op = .squares } } },
    .{ "non_squares", Method{ .shape = .{ .op = .squares, .negate = true } } },
    .{ "merged", .merged },
    .{ "merge", .merged },
    // questions of a layer, option words and steps that have no canonical form
    .{ "forget", .query },
    .{ "count", .query },
    .{ "hier_count", .query },
    .{ "object_id", .query },
    .{ "is_empty?", .query },
    .{ "area", .query },
    .{ "bbox", .query },
    .{ "absolute", .keyword },
    .{ "both", .keyword },
    .{ "nets", Method{ .no_form = "the nets of a layer (connectivity)" } },
    .{ "in", Method{ .no_form = "the shapes also found exactly in another layer" } },
    .{ "not_in", Method{ .no_form = "the shapes not found exactly in another layer" } },
    .{ "overlap", Method{ .check = CheckSpec{ .op = .overlap, .two = true } } },
    .{ "corners", Method{ .no_form = "markers on the corners of polygons selected by an angle " ++
        "range (a bend test; rect_only is stricter)" } },
    .{ "centers", Method{ .no_form = "partial edges" } },
    .{ "start_segments", Method{ .no_form = "partial edges" } },
    .{ "end_segments", Method{ .no_form = "partial edges" } },
    .{ "extended_in", Method{ .extend_edges = .in } },
    .{ "extended_out", Method{ .extend_edges = .out } },
    .{ "with_bbox_width", Method{ .bbox = .{ .measure = "bbox_width" } } },
    .{ "without_bbox_width", Method{ .bbox = .{ .measure = "bbox_width", .negate = true } } },
    .{ "with_bbox_height", Method{ .bbox = .{ .measure = "bbox_height" } } },
    .{ "without_bbox_height", Method{ .bbox = .{ .measure = "bbox_height", .negate = true } } },
    .{ "with_bbox_min", Method{ .bbox = .{ .measure = "bbox_min" } } },
    .{ "without_bbox_min", Method{ .bbox = .{ .measure = "bbox_min", .negate = true } } },
    .{ "with_bbox_max", Method{ .bbox = .{ .measure = "bbox_max" } } },
    .{ "without_bbox_max", Method{ .bbox = .{ .measure = "bbox_max", .negate = true } } },
    .{ "with_area_ratio", Method{ .bbox = .{ .measure = "bbox_area_ratio" } } },
    .{ "without_area_ratio", Method{ .bbox = .{ .measure = "bbox_area_ratio", .negate = true } } },
    .{ "with_bbox_aspect_ratio", Method{ .bbox = .{ .measure = "bbox_aspect_ratio" } } },
    .{ "without_bbox_aspect_ratio", Method{ .bbox = .{
        .measure = "bbox_aspect_ratio",
        .negate = true,
    } } },
    .{ "snap", .snap },
    .{ "snapped", .snap },
    // edges and edge pairs
    .{ "edges", .edges },
    .{ "first_edges", .first },
    .{ "second_edges", .second },
    .{ "inside_part", Method{ .part = .inside_part } },
    .{ "outside_part", Method{ .part = .outside_part } },
    // checks and their options
    .{ "width", Method{ .check = checks.get("width").? } },
    .{ "space", Method{ .check = checks.get("space").? } },
    .{ "notch", Method{ .check = checks.get("notch").? } },
    .{ "isolated", Method{ .check = checks.get("isolated").? } },
    .{ "iso", Method{ .check = checks.get("iso").? } },
    .{ "separation", Method{ .check = checks.get("separation").? } },
    .{ "sep", Method{ .check = checks.get("sep").? } },
    .{ "enclosing", Method{ .check = checks.get("enclosing").? } },
    .{ "enc", Method{ .check = checks.get("enc").? } },
    .{ "enclosed", Method{ .check = checks.get("enclosed").? } },
    .{ "ongrid", .ongrid },
    .{ "drc", .drc },
    .{ "output", .output },
    .{ "euclidian", Method{ .option = .{ .metric = "euclidean" } } },
    .{ "euclidean", Method{ .option = .{ .metric = "euclidean" } } },
    .{ "square", Method{ .option = .{ .metric = "square" } } },
    .{ "projection", Method{ .option = .{ .metric = "projection" } } },
    .{ "transparent", Method{ .option = .{ .shielded = false } } },
    .{ "shielded", Method{ .option = .{ .shielded = true } } },
    .{ "whole_edges", Method{ .option = .whole_edges } },
    .{ "without_touching_corners", Method{ .option = .corners_ignored } },
    .{ "angle_limit", Method{ .option = .angle_limit } },
    .{ "projection_limits", Method{ .option = .projection_limits } },
    .{ "one_side_allowed", Method{ .option = .{ .rect = "one_side" } } },
    .{ "two_sides_allowed", Method{ .option = .{ .rect = "two_sides" } } },
    .{ "two_connected_sides_allowed", Method{ .option = .{ .rect = "two_connected_sides" } } },
    .{ "two_opposite_sides_allowed", Method{ .option = .{ .rect = "two_opposite_sides" } } },
    .{ "three_sides_allowed", Method{ .option = .{ .rect = "three_sides" } } },
    .{ "four_sides_allowed", Method{ .option = .{ .rect = "four_sides" } } },
    .{ "square_limit", Method{ .option = .{ .corner = "square" } } },
    .{ "octagon_limit", Method{ .option = .{ .corner = "octagon" } } },
    .{ "diamond_limit", Method{ .option = .{ .corner = "" } } },
    .{ "acute_limit", Method{ .option = .{ .corner = "" } } },
    .{ "no_limit", Method{ .option = .{ .corner = "" } } },
    .{ "without_touching_edges", Method{ .option = .unknown } },
    .{ "not_opposite", Method{ .option = .unknown } },
    .{ "only_opposite", Method{ .option = .unknown } },
    .{ "props_eq", Method{ .option = .unknown } },
    .{ "props_ne", Method{ .option = .unknown } },
    .{ "props_copy", Method{ .option = .unknown } },
    .{ "<", Method{ .compare_op = "lt" } },
    .{ "<=", Method{ .compare_op = "le" } },
    .{ ">", Method{ .compare_op = "gt" } },
    .{ ">=", Method{ .compare_op = "ge" } },
    .{ "==", Method{ .compare_op = "eq" } },
    .{ "!=", Method{ .compare_op = "ne" } },
    // LVS
    .{ "connect", Method{ .connect = .hard } },
    .{ "connect_global", Method{ .connect = .global } },
    .{ "soft_connect", Method{ .connect = .soft } },
    .{ "connect_implicit", Method{ .connect = .implicit } },
    .{ "same_device_classes", Method{ .compare = .equate_classes } },
    .{ "same_circuits", Method{ .compare = .equate_classes } },
    .{ "same_nets", Method{ .compare = .equate_nets } },
    .{ "tolerance", Method{ .compare = .tolerance } },
    .{ "blank_circuit", Method{ .compare = .blackbox } },
    .{ "equivalent_pins", Method{ .compare = .permute } },
    .{ "ignore_parameter", Method{ .compare = .delete_property } },
    .{ "enable_parameter", Method{ .compare = .enable_property } },
    .{ "max_depth", Method{ .compare = .max_depth } },
    .{ "max_branch_complexity", .deferred },
    .{ "align", Method{ .compare = .@"align" } },
    .{ "flatten_circuit", Method{ .compare = .flatten } },
    .{ "max_res", Method{ .compare = .max_resistance } },
    .{ "min_caps", Method{ .compare = .min_capacitance } },
    .{ "flag_missing_ports", Method{ .compare = .require_pins } },
    .{ "simplify", Method{ .compare = .prepare } },
    .{ "make_top_level_pins", Method{ .compare = .prepare } },
    .{ "combine_devices", Method{ .compare = .prepare } },
    .{ "purge", Method{ .compare = .prepare } },
    .{ "purge_nets", Method{ .compare = .prepare } },
    .{ "dmos3", Method{ .extractor = .mos3 } },
    .{ "dmos4", Method{ .extractor = .mos4 } },
    .{ "mos3", Method{ .extractor = .mos3 } },
    .{ "mos4", Method{ .extractor = .mos4 } },
    .{ "resistor", Method{ .extractor = .res } },
    .{ "resistor_with_bulk", Method{ .extractor = .res3 } },
    .{ "capacitor", Method{ .extractor = .cap } },
    .{ "capacitor_with_bulk", Method{ .extractor = .cap3 } },
    .{ "diode", Method{ .extractor = .diode } },
    .{ "bjt3", Method{ .extractor = .bjt3 } },
    .{ "bjt4", Method{ .extractor = .bjt4 } },
    .{ "extract_devices", .extract },
    .{ "labels", .input },
    .{ "label", .input },
    .{ "netlist", Method{ .netlist = 1 } },
    .{ "schematic", Method{ .netlist = 2 } },
    .{ "target_netlist", .setting },
    .{ "report_lvs", .setting },
    .{ "compare", .setting },
    .{ "soft_connect_global", Method{ .connect = .global } },
    .{ "clear_connections", .deferred },
    .{ "consider_net_names", .deferred },
    .{ "ignore_extraction_errors", .deferred },
    .{ "join_symmetric_nets", .deferred },
    .{ "split_gates", .deferred },
    .{ "same_nets!", .deferred },
    .{ "connect_explicit", .deferred },
    .{ "antenna_check", .antenna },
    // callbacks
    .{ "DRCLayer.new", .new_layer },
    .{ "data", .data },
});

// ---- callbacks ----

/// The most decisions one path through a check-time block may take (PLAN 5.1a).
const decisions_max = 10;

/// `measure op value` on a callback's polygon: `holes >= 1`.
const Atom = struct { measure: []const u8, op: []const u8, value: Decimal };

/// One path through a block: its decisions' answers and comparisons, and whether the
/// polygon was inserted.
const Leaf = struct { answers: []const bool, atoms: []const Atom, inserted: bool };

const cmp_words = std.StaticStringMap([]const u8).initComptime(.{
    .{ "<", "lt" },  .{ "<=", "le" }, .{ ">", "gt" },
    .{ ">=", "ge" }, .{ "==", "eq" }, .{ "!=", "ne" },
});

/// Polygon properties a callback compares that have a canonical filter.
const atom_filters = std.StaticStringMap(Op).initComptime(.{
    .{ "holes", .with_holes }, .{ "area", .with_area },
});

fn invert(cmp: []const u8) []const u8 {
    const pairs = [_][2][]const u8{ .{ "lt", "ge" }, .{ "le", "gt" }, .{ "eq", "ne" } };
    for (pairs) |p| {
        if (std.mem.eql(u8, p[0], cmp)) return p[1];
        if (std.mem.eql(u8, p[1], cmp)) return p[0];
    }
    unreachable;
}

fn isOp(t: *const exec.Trace, j: usize, name: []const u8) bool {
    return std.mem.eql(u8, t.str(t.ops.items[t.rows.items(.op)[j]]), name);
}

/// The path the `ord`th block of `t` took; null when a decision in it is not an `Atom`.
fn leafOf(arena: Allocator, t: *const exec.Trace, ord: u32, select: bool) Allocator.Error!?Leaf {
    const recv = t.rows.items(.recv);
    var seen: u32 = 0;
    const begin = for (0..t.rows.len) |j| {
        if (!isOp(t, j, "block_begin")) continue;
        if (seen == ord) break j;
        seen += 1;
    } else return null;
    var answers: std.ArrayList(bool) = .empty;
    var atoms: std.ArrayList(Atom) = .empty;
    var inserted = false;
    for (begin + 1..t.rows.len) |j| {
        if (isOp(t, j, "block_end") and recv[j] == recv[begin]) break;
        if (isOp(t, j, "insert")) inserted = true;
        if (select and isOp(t, j, "!")) return null;
        if (!isOp(t, j, "decide")) continue;
        const a = t.args(t.rows.items(.args)[j]);
        try answers.append(arena, a.len == 1 and a[0] == .boolean and a[0].boolean);
        try atoms.append(arena, atomOf(t, j) orelse return null);
    }
    assert(answers.items.len == atoms.items.len);
    if (select) {
        if (answers.items.len == 0) return null;
        inserted = answers.items[answers.items.len - 1];
    }
    return .{ .answers = answers.items, .atoms = atoms.items, .inserted = inserted };
}

/// The comparison decision row `d` answered, when it is `polygon.property op number`.
fn atomOf(t: *const exec.Trace, d: usize) ?Atom {
    const recv = t.rows.items(.recv);
    if (recv[d] == .none) return null;
    const c: usize = @backingInt(recv[d]);
    const op = t.str(t.ops.items[t.rows.items(.op)[c]]);
    if (cmp_words.get(op) == null or recv[c] == .none) return null;
    const ca = t.args(t.rows.items(.args)[c]);
    const value = if (ca.len == 1) decimalOf(ca[0]) orelse return null else return null;
    const m: usize = @backingInt(recv[c]);
    if (t.args(t.rows.items(.args)[m]).len != 0 or recv[m] == .none) return null;
    if (!isOp(t, @backingInt(recv[m]), "block_arg")) return null;
    const measure = t.str(t.ops.items[t.rows.items(.op)[m]]);
    // schema.zig's predicate calls the vertex count `points`.
    const named = if (std.mem.eql(u8, measure, "num_points")) "points" else measure;
    return .{ .measure = named, .op = op, .value = value };
}

// ---- arguments ----

/// The start index of each top-level argument in preorder `args`.
fn topItems(arena: Allocator, args: []const exec.Arg) Allocator.Error![]const usize {
    var out: std.ArrayList(usize) = .empty;
    var i: usize = 0;
    while (i < args.len) {
        try out.append(arena, i);
        var left: usize = 1; // items still to skip, this one included
        while (left > 0 and i < args.len) : (left -= 1) {
            left += switch (args[i]) {
                .list => |n| n,
                .hash => |n| 2 * n,
                .range => 2,
                else => 0,
            };
            i += 1;
        }
    }
    assert(out.items.len <= args.len);
    return out.items;
}

/// A whole number given as an integer or a float with no fraction.
fn numberArg(a: exec.Arg) ?i64 {
    return switch (a) {
        .int => |v| v,
        .float => |d| decOf(d).toInt(),
        else => null,
    };
}

fn decOf(d: exec.Decimal) Decimal {
    return .{ .coef = d.mant, .exp = d.exp };
}

/// A float or an integer as an exact decimal.
fn decimalOf(a: exec.Arg) ?Decimal {
    return switch (a) {
        .float => |d| decOf(d),
        .int => |v| Decimal.fromInt(v),
        else => null,
    };
}

/// A float in µm, an integer in database units (KLayout's rule for distances), a length.
fn lengthOf(a: exec.Arg) ?Length {
    return switch (a) {
        .float => |d| .{ .um = decOf(d) },
        .int => |v| .{ .um = .zero, .dbu = Decimal.fromInt(v) },
        .length => |x| .{ .um = decOf(x.um), .dbu = decOf(x.dbu) },
        else => null,
    };
}

fn contains(list: []const []const u8, s: []const u8) bool {
    for (list) |x| if (std.mem.eql(u8, x, s)) return true;
    return false;
}

/// `negate: true` when `negate`, else no option.
fn negated(negate: bool) []const Opt {
    return if (negate) &.{.{ .key = .negate, .value = .{ .flag = true } }} else &.{};
}

fn isZero(v: ir.Value) bool {
    return switch (v) {
        .len => |x| x.um.isZero() and x.plain(),
        .area => |x| x.isZero(),
        .int => |x| x == 0,
        else => false,
    };
}

fn wordArg(t: *const exec.Trace, a: exec.Arg) ?[]const u8 {
    return switch (a) {
        .str, .sym => |span| t.str(span),
        else => null,
    };
}

const Tol = struct { relative: Decimal = .zero, absolute: Decimal = .zero };

fn toleranceArgs(t: *const exec.Trace, args: []const exec.Arg) ?Tol {
    assert(args.len != 0);
    if (args[0] != .hash) {
        if (args.len > 2) return null;
        return .{
            .absolute = decimalOf(args[0]) orelse return null,
            .relative = if (args.len == 2) decimalOf(args[1]) orelse return null else .zero,
        };
    }
    var out: Tol = .{};
    if (args.len != 1 + @as(usize, args[0].hash) * 2) return null;
    for (0..args[0].hash) |j| {
        const key = wordArg(t, args[1 + j * 2]) orelse return null;
        const v = decimalOf(args[2 + j * 2]) orelse return null;
        if (std.mem.eql(u8, key, "relative")) {
            out.relative = v;
        } else if (std.mem.eql(u8, key, "absolute")) {
            out.absolute = v;
        } else return null;
    }
    return out;
}

fn pairValue(pairs: []const ir.Pair, key: []const u8) ?[]const u8 {
    for (pairs) |pair| if (std.mem.eql(u8, pair.key, key)) return pair.value;
    return null;
}

fn seedRole(c: schema.DeviceClass) []const u8 {
    return switch (c) {
        .mos3, .mos4 => "G",
        .res, .res3 => "R",
        .cap, .cap3 => "P1",
        .diode => "P",
        .bjt3, .bjt4 => "E",
    };
}

fn recognitionRole(c: schema.DeviceClass, pin: []const u8, symmetric: bool) []const u8 {
    const ch = pin[0];
    return switch (c) {
        .mos3, .mos4 => if (ch == 'B') "W" else if (symmetric and ch != 'G') "SD" else pin,
        .res, .res3 => if (ch == 'W') "W" else "C",
        .cap, .cap3 => if (ch == 'A') "P1" else if (ch == 'B') "P2" else "W",
        .diode => if (ch == 'A') "P" else "N",
        .bjt3, .bjt4 => pin,
    };
}

fn deviceMeasures(arena: Allocator, ex: Extractor) Allocator.Error![]const ir.Pair {
    const names = schema.deviceParams(ex.class);
    const metrics: []const schema.Measure = switch (ex.class) {
        .mos3, .mos4 => &.{
            .gate_width,
            .gate_length,
            .source_area,
            .drain_area,
            .source_perimeter,
            .drain_perimeter,
        },
        .res, .res3 => &.{ .squares, .width, .length, .area, .perimeter },
        .cap, .cap3 => &.{ .area, .area, .perimeter },
        .diode => &.{ .area, .perimeter },
        .bjt3, .bjt4 => &.{
            .emitter_area,
            .emitter_perimeter,
            .base_area,
            .base_perimeter,
            .collector_area,
            .collector_perimeter,
            .emitter_count,
        },
    };
    assert(names.len == metrics.len);
    const params = try arena.alloc(ir.Pair, names.len);
    for (params, names, metrics, 0..) |*p, name, measure, i| {
        const scale = i == 0 and ex.factor != null and (measure == .squares or measure == .area);
        p.* = .{ .key = name, .value = if (scale)
            try arena.print("{t} * {f}", .{ measure, ex.factor.? })
        else
            @tagName(measure) };
    }
    return params;
}

fn argStr(t: *const exec.Trace, args: []const exec.Arg, k: usize) ?[]const u8 {
    if (k >= args.len) return null;
    return if (args[k] == .str) t.str(args[k].str) else null;
}

fn argText(t: *const exec.Trace, a: exec.Arg) []const u8 {
    return switch (a) {
        .str => |s| t.str(s),
        .opaque_value => |s| t.str(s),
        else => @tagName(a),
    };
}

/// (layer, datatype or null for every datatype) of an `input`/`polygons` call.
fn gdsSpec(t: *const exec.Trace, args: []const exec.Arg) ?struct { i64, ?i64 } {
    if (args.len == 2 and args[0] == .int and args[1] == .int) return .{ args[0].int, args[1].int };
    if (args.len == 1 and args[0] == .int) return .{ args[0].int, null };
    if (args.len != 1 or args[0] != .str) return null;
    const s = t.str(args[0].str);
    const slash = std.mem.indexOfScalar(u8, s, '/') orelse {
        return .{ std.fmt.parseInt(i64, s, 10) catch return null, null };
    };
    const layer = std.fmt.parseInt(i64, s[0..slash], 10) catch return null;
    return .{ layer, std.fmt.parseInt(i64, s[slash + 1 ..], 10) catch return null };
}

/// Line `line` (from 1) of `text`.
fn lineText(text: []const u8, line: u32) []const u8 {
    var it = std.mem.splitScalar(u8, text, '\n');
    var n: u32 = 1;
    while (it.next()) |s| : (n += 1) if (n == line) return s;
    return "";
}

/// `name` of a line `name = ...` (not `==`), or null.
fn assignedName(text: []const u8) ?[]const u8 {
    const t = std.mem.trimStart(u8, text, " \t");
    var j: usize = 0;
    while (j < t.len and (std.ascii.isAlphanumeric(t[j]) or t[j] == '_')) j += 1;
    if (j == 0 or std.ascii.isDigit(t[0]) or std.ascii.isUpper(t[0])) return null;
    const rest = std.mem.trimStart(u8, t[j..], " \t");
    if (rest.len < 2 or rest[0] != '=' or rest[1] == '=' or rest[1] == '~') return null;
    return t[0..j];
}

test "macroText keeps the file's lines and decodes entities" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const src = "<?xml version=\"1.0\"?>\n<klayout-macro>\n <text>\na = b &amp; c\nx &lt; " ++
        "1</text>\n</klayout-macro>\n";
    const t = (try macroText(arena, src)).?;
    try std.testing.expectEqualStrings("a = b & c", lineText(t, 4));
    try std.testing.expectEqualStrings("x < 1", lineText(t, 5));
    try std.testing.expectEqual(
        @as(?[]const u8, null),
        try macroText(arena, "m1 = polygons(68, 20)\n"),
    );
}

test "switches: globals and the literals they are compared with" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const deck = "if $feol == \"1\" || $feol == 'true'\n# " ++
        "$commented\nend\nsource($input)\nlog(\"#{$x}\")\n$stdout.sync = 1\n";
    const s = try scanSwitches(arena, deck);
    try std.testing.expectEqual(@as(usize, 3), s.len);
    try std.testing.expectEqualStrings("feol", s[0].name);
    try std.testing.expectEqual(@as(usize, 2), s[0].literals.len);
    try std.testing.expectEqualStrings("true", s[0].literals[1]);
    try std.testing.expectEqualStrings("input", s[1].name);
    try std.testing.expectEqualStrings("x", s[2].name);
    try std.testing.expectEqualStrings("m1", assignedName("  m1 = polygons(68, 20)").?);
    try std.testing.expectEqual(@as(?[]const u8, null), assignedName("if a == b"));
}

test "callbacks: sky130's with_holes method becomes with_holes filters; other blocks opaque" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const deck =
        \\class DRC::DRCLayer
        \\  def with_holes(min, max)
        \\    new_data = RBA::Region::new
        \\    self.data.each do |p|
        \\      if p.holes >= (min || 0) && (!max || p.holes <= max)
        \\        new_data.insert(p)
        \\      end
        \\    end
        \\    DRC::DRCLayer::new(@engine, new_data)
        \\  end
        \\  def odd
        \\    out = RBA::Region::new
        \\    self.data.each { |p| out.insert(p) if p.area > p.perimeter }
        \\    DRC::DRCLayer::new(@engine, out)
        \\  end
        \\end
        \\m1 = polygons(68, 20)
        \\m1.with_holes(1, nil).output("a", "")
        \\m1.with_holes(1, 3).output("b", "")
        \\m1.odd.output("c", "")
        \\
    ;
    var report: ir.Report = .init(arena);
    const rules = try read(arena, std.testing.io, deck, "inline.rb", .{}, &report);
    const g = &rules.graph;
    try std.testing.expectEqual(@as(usize, 3), rules.checks.items.len);
    const a = rules.checks.items[0].expr;
    try std.testing.expectEqual(Op.with_holes, g.opOf(a));
    try std.testing.expectEqualStrings("ge", g.str(g.opt(a, .cmp).?.name));
    try std.testing.expectEqual(@as(i64, 1), g.opt(a, .value).?.int);
    const b = rules.checks.items[1].expr;
    try std.testing.expectEqualStrings("le", g.str(g.opt(b, .cmp).?.name));
    try std.testing.expectEqual(a, g.inputsOf(b)[0]);
    const c = rules.checks.items[2].expr;
    try std.testing.expectEqual(Op.@"opaque", g.opOf(c));
    const source = g.str(g.opt(c, .what).?.name);
    try std.testing.expect(std.mem.indexOf(u8, source, "p.perimeter") != null);
    var unsupported: u32 = 0;
    for (report.entries.items) |e| unsupported += @intFromBool(e.code == .unsupported);
    try std.testing.expectEqual(@as(u32, 1), unsupported);
}

test "ASAP7 forms: andnot, mm, sized(dx, 0) and a table value under with_angle" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const deck =
        \\nwell = input(1, 0)
        \\sram = input(99, 0)
        \\(inside, outside) = nwell.andnot(sram)
        \\outside.width(54.nm, projection).with_angle(0).output("W", "")
        \\inside.sized(55.nm, 0).sized(-1.mm).output("S", "")
        \\
    ;
    var report: ir.Report = .init(arena);
    const rules = try read(arena, std.testing.io, deck, "inline.rb", .{}, &report);
    try std.testing.expect(!report.hasErrors());
    try std.testing.expectEqual(@as(usize, 2), rules.checks.items.len);
    const g = &rules.graph;
    const w = rules.checks.items[0].expr;
    try std.testing.expectEqual(Op.with_angle, g.opOf(w));
    const width = g.inputsOf(w)[0];
    try std.testing.expectEqual(Op.not, g.opOf(g.inputsOf(width)[0]));
    const s = rules.checks.items[1].expr;
    try std.testing.expectEqual(Op.size, g.opOf(s));
    try std.testing.expect(g.opt(s, .value) == null);
    const inner = g.inputsOf(s)[0];
    try std.testing.expectEqual(Op.size, g.opOf(inner));
    try std.testing.expect(g.opt(inner, .dx).?.len.um.eql(Decimal.parse("0.055").?));
    try std.testing.expect(g.opt(inner, .dy).?.len.um.isZero());
    try std.testing.expect(g.opt(s, .dy).?.len.um.eql(Decimal.parse("-1000").?));
    const rules_json = @import("../rules_json.zig");
    var table: std.Io.Writer.Allocating = .init(arena);
    try rules_json.writeTable(&table.writer, &rules);
    try std.testing.expect(std.mem.indexOf(u8, table.written(), "\"W\":54") != null);
    try std.testing.expect(std.mem.indexOf(u8, table.written(), "\"S\":null") != null);
}

test "sky130A_mr.drc: 224 rules, no error, lossless through rules JSON" {
    const home = std.testing.environ.getPosix("HOME") orelse return error.SkipZigTest;
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = std.testing.io;
    const path = try std.fs.path.join(arena, &.{
        home, ".volare/sky130A/libs.tech/klayout/drc/sky130A_mr.drc",
    });
    const source = std.Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(1 << 20)) catch
        return error.SkipZigTest;
    const rd = [_]exec.Switch{
        .{ .key = "feol", .value = "1" },         .{ .key = "beol", .value = "1" },
        .{ .key = "offgrid", .value = "1" },      .{ .key = "seal", .value = "1" },
        .{ .key = "floating_met", .value = "1" },
    };
    var report: ir.Report = .init(arena);
    const rules = try read(arena, io, source, path, .{ .rd = &rd }, &report);
    try std.testing.expectEqual(@as(usize, 224), rules.checks.items.len);
    try std.testing.expect(!report.hasErrors());
    const g = &rules.graph;
    const m12 = for (rules.checks.items) |c| {
        if (std.mem.eql(u8, c.id, "m1.1")) break c.expr;
    } else return error.TestUnexpectedResult;
    try std.testing.expectEqual(Op.width, g.opOf(m12));
    try std.testing.expect(g.opt(m12, .value).?.len.um.eql(Decimal.parse("0.14").?));
    try std.testing.expect(g.opt(m12, .shielded).?.flag);
    const rules_json = @import("../rules_json.zig");
    var a: std.Io.Writer.Allocating = .init(arena);
    try rules_json.write(&a.writer, &rules);
    const back = (try rules_json.parse(arena, a.written(), &report)).?;
    var b: std.Io.Writer.Allocating = .init(arena);
    try rules_json.write(&b.writer, &back);
    try std.testing.expectEqualStrings(a.written(), b.written());
}

test "LVS labels, soft globals, terminal overrides, tolerance units and preparation sides" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const deck =
        \\m = polygons(1, 0)
        \\l = labels(1, 0)
        \\g = polygons(2, 0)
        \\connect(m, l)
        \\soft_connect_global(m, "VSS")
        \\connect_implicit("CELL*", "VDD")
        \\extract_devices(mos4("NM"), { :SD => m, :G => g, :W => m, :tG => m })
        \\tolerance("NM", "W", :absolute => 0.03, :relative => 0.1)
        \\netlist.simplify
        \\schematic.purge
        \\flag_missing_ports
        \\
    ;
    var report: ir.Report = .init(arena);
    const rules = try read(arena, std.testing.io, deck, "inline.lvs", .{}, &report);
    try std.testing.expect(!report.hasErrors());
    try std.testing.expectEqual(@as(usize, 4), rules.connects.items.len);
    const cn = rules.connects.items;
    try std.testing.expectEqual(schema.ConnectKind.label, cn[0].kind);
    try std.testing.expect(cn[0].a != cn[0].b);
    try std.testing.expectEqual(schema.ConnectKind.global, cn[1].kind);
    try std.testing.expectEqual(schema.ConnectKind.soft, cn[2].kind);
    try std.testing.expectEqual(cn[1].a, cn[2].b);
    try std.testing.expectEqualStrings("VDD", rules.graph.str(cn[3].a));
    try std.testing.expectEqual(@as(usize, 1), rules.devices.items.len);
    const dev = rules.devices.items[0];
    try std.testing.expectEqual(schema.DeviceClass.mos4, dev.class.?);
    try std.testing.expectEqualStrings("g", rules.graph.str(dev.seed));
    try std.testing.expectEqualStrings("m", pairValue(dev.terminals, "G").?);
    try std.testing.expectEqualStrings("gate_width", pairValue(dev.params, "W").?);
    const cmp = rules.compare.items;
    try std.testing.expectEqual(@as(usize, 4), cmp.len);
    try std.testing.expectEqual(@as(u32, 8), cmp[0].line);
    try std.testing.expectEqualStrings("0.1", cmp[0].args[1]);
    try std.testing.expectEqualStrings("0.03", cmp[0].args[2]);
    try std.testing.expectEqual(@as(u8, 1), cmp[1].circuit);
    try std.testing.expectEqual(@as(u8, 2), cmp[2].circuit);
    try std.testing.expectEqual(schema.CompareKind.require_pins, cmp[3].kind);
}

test "overlap is a two-layer check and extended_in/out an area along edges" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const deck =
        \\m1 = polygons(68, 20)
        \\m2 = polygons(69, 20)
        \\m1.overlap(m2, 0.1, euclidian).output("ov", "")
        \\m1.edges.extended_in(0.05).output("ei", "")
        \\m1.edges.extended_out(0.07).output("eo", "")
        \\
    ;
    var report: ir.Report = .init(arena);
    const rules = try read(arena, std.testing.io, deck, "inline.rb", .{}, &report);
    const g = &rules.graph;
    try std.testing.expectEqual(@as(usize, 3), rules.checks.items.len);
    const ov = rules.checks.items[0].expr;
    try std.testing.expectEqual(Op.overlap, g.opOf(ov));
    try std.testing.expectEqual(@as(usize, 2), g.inputsOf(ov).len);
    const tenth = decimal.Decimal.parse("0.1").?;
    try std.testing.expect(g.opt(ov, .value).?.len.um.eql(tenth));
    const ei = rules.checks.items[1].expr;
    try std.testing.expectEqual(Op.extended, g.opOf(ei));
    try std.testing.expect(g.opt(ei, .inward).?.len.um.eql(decimal.Decimal.parse("0.05").?));
    try std.testing.expect(g.opt(ei, .outward) == null);
    const eo = rules.checks.items[2].expr;
    try std.testing.expect(g.opt(eo, .outward).?.len.um.eql(decimal.Decimal.parse("0.07").?));
    for (report.entries.items) |e| try std.testing.expect(e.code != .unsupported);
}
