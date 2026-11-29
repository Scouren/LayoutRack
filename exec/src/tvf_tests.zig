//! TVF capture tests: the decks of tests/tvf against Calibre 2026.1's own expansion of them
//! (recorded next to each deck as `NAME[@ARG].expected.svrf`; re-made on Calibre when
//! LAYOUTRACK_CALIBRE_HOST and LAYOUTRACK_CALIBRE_SETUP are set), the report rows, the
//! TVF lines chunks point at, and the sandbox decks of tests/tvf/sandbox.
//! Cites: docs/verification.md 10; docs/dev/PLAN.md 5.1 (sandbox).
//! Run from the package root (exec/build.zig sets the working directory).

const std = @import("std");
const assert = std.debug.assert;
const tvf = @import("tvf.zig");

const gpa = std.testing.allocator;
const io = std.testing.io;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

/// Every refusal must end the run well inside this.
const sandbox_time_max_ms = 5_000;
const pwned = "/tmp/lrack-sandbox-pwned";

/// A deck and a TVF argument; in this order, so `globals` runs before the file it includes.
const cases = [_]struct { []const u8, []const u8 }{
    .{ "loops", "" },   .{ "procs", "" },      .{ "layers", "" },        .{ "verbatim", "" },
    .{ "tvfarg", "" },  .{ "tvfarg", "fast" }, .{ "tvfarg", "full" },    .{ "import", "" },
    .{ "sourced", "" }, .{ "globals", "" },    .{ "globals_child", "" }, .{ "error", "" },
    .{ "unknown", "" }, .{ "runtime", "" },
};

// ---- private ----

fn capture(path: []const u8, opts: tvf.Options) !tvf.Capture {
    const deck = try std.Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(1 << 20));
    defer gpa.free(deck);
    return tvf.captureTvf(gpa, io, deck, path, opts);
}

fn deckPath(name: []const u8) ![]u8 {
    return gpa.print("tests/tvf/{s}.tvf", .{name});
}

fn expectedName(name: []const u8, arg: []const u8) ![]u8 {
    if (arg.len == 0) return gpa.print("{s}.expected.svrf", .{name});
    return gpa.print("{s}@{s}.expected.svrf", .{ name, arg });
}

/// Lines trimmed, blank runs inside them made one space, empty lines dropped.
fn normalise(text: []const u8, out: *std.ArrayList(u8)) !void {
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        var words = std.mem.tokenizeAny(u8, line, " \t\r");
        var first = true;
        while (words.next()) |w| : (first = false) {
            if (!first) try out.append(gpa, ' ');
            try out.appendSlice(gpa, w);
        }
        if (!first) try out.append(gpa, '\n');
    }
}

/// Every case's capture against the expansion in `dir`.
fn compareAll(dir: std.Io.Dir) !void {
    var globals: tvf.Globals = .{};
    defer globals.deinit(gpa);
    for (cases) |k| {
        const path = try deckPath(k[0]);
        defer gpa.free(path);
        var cap = try capture(path, .{ .arg = k[1], .globals = &globals });
        defer cap.deinit(gpa);
        const name = try expectedName(k[0], k[1]);
        defer gpa.free(name);
        const want_raw = try dir.readFileAlloc(io, name, gpa, .limited(1 << 20));
        defer gpa.free(want_raw);
        var want: std.ArrayList(u8) = .empty;
        defer want.deinit(gpa);
        var got: std.ArrayList(u8) = .empty;
        defer got.deinit(gpa);
        try normalise(want_raw, &want);
        try normalise(cap.svrf.items, &got);
        errdefer std.debug.print("{s} (arg '{s}'):\n{s}", .{ path, k[1], cap.svrf.items });
        try expectEqualStrings(want.items, got.items);
    }
}

fn hasRow(cap: *const tvf.Capture, code: tvf.Code, line: u32, text: []const u8) bool {
    for (cap.rows.items) |r| {
        if (r.code != code or r.line != line) continue;
        if (std.mem.indexOf(u8, cap.str(r.msg), text) != null) return true;
    }
    return false;
}

fn countCode(cap: *const tvf.Capture, code: tvf.Code) usize {
    var n: usize = 0;
    for (cap.rows.items) |r| n += @intFromBool(r.code == code);
    return n;
}

/// The TVF line that wrote the first SVRF line equal to `text`.
fn originOf(cap: *const tvf.Capture, text: []const u8) ?struct { u16, u32 } {
    var lines = std.mem.splitScalar(u8, cap.svrf.items, '\n');
    var n: u32 = 1;
    while (lines.next()) |line| : (n += 1) {
        if (!std.mem.eql(u8, line, text)) continue;
        const o = cap.origin(n).?;
        return .{ o.file, o.line };
    }
    return null;
}

test "every deck's capture equals Calibre's recorded expansion" {
    var dir = try std.Io.Dir.cwd().openDir(io, "tests/tvf", .{});
    defer dir.close(io);
    try compareAll(dir);
}

test "every deck's capture equals Calibre's expansion, made now" {
    if (std.c.getenv("LAYOUTRACK_CALIBRE_HOST") == null or
        std.c.getenv("LAYOUTRACK_CALIBRE_SETUP") == null)
    {
        std.debug.print("skipped: LAYOUTRACK_CALIBRE_HOST/_SETUP not set, " ++
            "compared with the recorded expansions only\n", .{});
        return error.SkipZigTest;
    }
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const out = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(out);
    const run = try std.process.run(gpa, io, .{ .argv = &.{ "sh", "tests/tvf/calibre.sh", out } });
    defer gpa.free(run.stdout);
    defer gpa.free(run.stderr);
    errdefer std.debug.print("calibre.sh: {s}\n", .{run.stderr});
    try expect(run.term == .exited and run.term.exited == 0);
    try compareAll(tmp.dir);
}

test "report rows: errors, unknown and runtime-only commands, assumptions" {
    var e = try capture("tests/tvf/error.tvf", .{});
    defer e.deinit(gpa);
    try expect(hasRow(&e, .@"error", 10, "rule value 0 is not positive"));
    try expectEqual(1, e.rows.items.len);

    var u = try capture("tests/tvf/unknown.tvf", .{});
    defer u.deinit(gpa);
    try expect(hasRow(&u, .unknown_construct, 5, "tvf::SPACING"));
    try expectEqual(1, u.rows.items.len);

    var r = try capture("tests/tvf/runtime.tvf", .{});
    defer r.deinit(gpa);
    try expect(hasRow(&r, .unsupported, 5, "tvf::sys_var"));
    try expectEqual(1, r.rows.items.len);

    var a = try capture("tests/tvf/tvfarg.tvf", .{ .arg = "fast" });
    defer a.deinit(gpa);
    try expect(hasRow(&a, .assumed, 4, "tvf::get_tvf_arg answered 'fast'"));
    try expect(hasRow(&a, .assumed, 18, "tvf::get_calibre_version answered '2026.1_17.11'"));
    try expectEqual(2, countCode(&a, .assumed));

    var h = try capture("tests/tvf/layers.tvf", .{});
    defer h.deinit(gpa);
    try expectEqual(0, h.rows.items.len);
    var bad = try tvf.captureTvf(gpa, io, "\n#!tvf\ntvf::LAYER a 1\n", "blank.tvf", .{});
    defer bad.deinit(gpa);
    try expect(hasRow(&bad, .@"error", 1, "#!tvf"));
    try expectEqual(0, bad.svrf.items.len);
}

test "each chunk points at the TVF file and line that wrote it" {
    var p = try capture("tests/tvf/procs.tvf", .{});
    defer p.deinit(gpa);
    try expectEqual(.{ 0, 13 }, originOf(&p, "    close = cont INTERACT poly").?);
    try expectEqual(.{ 0, 8 }, originOf(&p, "cont.S {").?);
    try expectEqual(.{ 0, 9 }, originOf(&p, "    @ cont spacing < 0.17").?);

    var l = try capture("tests/tvf/loops.tvf", .{});
    defer l.deinit(gpa);
    try expectEqual(.{ 0, 17 }, originOf(&l, "    INT met2 < 0.2 ABUT < 90 SINGULAR REGION").?);

    var s = try capture("tests/tvf/sourced.tvf", .{});
    defer s.deinit(gpa);
    try expectEqual(.{ 1, 3 }, originOf(&s, "LAYOUT PRIMARY chip").?);
    try expectEqual(.{ 1, 5 }, originOf(&s, "    INT met1 < 0.14").?);
    try expectEqual(.{ 0, 6 }, originOf(&s, "LAYER met1 31").?);
    try expect(std.mem.endsWith(u8, s.str(s.trace.files.items[1]), "sourced_helper.tcl"));
}

test "the global-variable table passes from one file to the next" {
    var globals: tvf.Globals = .{};
    defer globals.deinit(gpa);
    var main = try capture("tests/tvf/globals.tvf", .{ .globals = &globals });
    defer main.deinit(gpa);
    try expectEqual(8, globals.pairs.items.len);
    var child = try capture("tests/tvf/globals_child.tvf", .{ .globals = &globals });
    defer child.deinit(gpa);
    try expect(std.mem.indexOf(u8, child.svrf.items, "// child sees 0.14 0 1\n") != null);
    // Without the table, the child's first query fails.
    var alone = try capture("tests/tvf/globals_child.tvf", .{});
    defer alone.deinit(gpa);
    try expect(hasRow(&alone, .@"error", 6, "width"));
}

test "sandbox: each hostile TVF deck is refused with an error row, in time" {
    const sandbox = [_]struct { []const u8, tvf.Code }{
        .{ "write", .denied },   .{ "shell", .denied }, .{ "socket", .denied },
        .{ "loop", .budget },    .{ "read", .denied },  .{ "open", .denied },
        .{ "open_rw", .denied },
    };
    for (sandbox) |k| {
        const path = try gpa.print("tests/tvf/sandbox/{s}.tvf", .{k[0]});
        defer gpa.free(path);
        const start = std.Io.Timestamp.now(io, .awake);
        var cap = try capture(path, .{ .memory_bytes = 64 << 20 });
        defer cap.deinit(gpa);
        const ms = start.untilNow(io, .awake).toMilliseconds();
        errdefer std.debug.print("{s}: {d} ms, {d} rows\n", .{ k[0], ms, cap.rows.items.len });
        try expect(ms < sandbox_time_max_ms);
        try expect(countCode(&cap, k[1]) >= 1);
        try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(io, pwned, .{}));
    }
}

test "open reads a data file beside the deck, and only reads" {
    var cap = try capture("tests/tvf/open_read.tvf", .{});
    defer cap.deinit(gpa);
    try expect(std.mem.indexOf(u8, cap.svrf.items, "// line 1 alpha\n") != null);
    try expect(std.mem.indexOf(u8, cap.svrf.items, "// line 2 beta\n") != null);
    try expect(std.mem.indexOf(u8, cap.svrf.items, "// all 10 1\n") != null);
    try expectEqual(0, countCode(&cap, .denied));
}

test "switch_conflict_check writes Calibre's guards, without its comment lines" {
    const deck = "#!tvf\ntvf::switch_conflict_check X Y\ntvf::switch_conflict_check P Q -group G\n";
    var cap = try tvf.captureTvf(gpa, io, deck, "conflict.tvf", .{});
    defer cap.deinit(gpa);
    try expectEqualStrings(
        \\#ifdef X
        \\VARIABLE CONTROL_VARIABLE_1 "X"
        \\#endif
        \\#ifdef Y
        \\VARIABLE CONTROL_VARIABLE_1 "Y"
        \\#endif
        \\VARIABLE NO_TECHNOLOGY_IS_SET_1 CONTROL_VARIABLE_1
        \\#ifdef P
        \\VARIABLE G "P"
        \\#endif
        \\#ifdef Q
        \\VARIABLE G "Q"
        \\#endif
        \\VARIABLE NO_TECHNOLOGY_IS_SET_2_G G
        \\
    , cap.svrf.items);
}
