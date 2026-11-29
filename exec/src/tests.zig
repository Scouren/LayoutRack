//! Deck tests: the sky130 KLayout deck and Netgen setup (skipped when ~/.volare has no
//! sky130A) checked against the counts measured in docs/verification.md 3, the sandbox
//! decks in tests/sandbox (each must be refused with an error row, quickly), a deck-defined
//! layer method (tests/callback), and includes.
//! Cites: docs/verification.md 3; docs/dev/PLAN.md 5.1 (sandbox), 10 (hostile-deck test).
//! Run from the package root (exec/build.zig sets the working directory).

const std = @import("std");
const assert = std.debug.assert;
const exec = @import("root.zig");

const gpa = std.testing.allocator;
const io = std.testing.io;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

/// Every refusal must end the run well inside this.
const sandbox_time_max_ms = 5_000;
const pwned = "/tmp/lrack-sandbox-pwned";

// ---- private ----

fn traceFile(path: []const u8, opts: exec.Options) !exec.Trace {
    const deck = try readFile(path);
    defer gpa.free(deck);
    if (std.mem.endsWith(u8, path, ".rb")) return exec.traceRuby(gpa, io, deck, path, opts);
    return exec.traceTcl(gpa, io, deck, path, opts);
}

fn readFile(path: []const u8) ![]u8 {
    return std.Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(16 << 20));
}

/// `~/.volare/sky130A/libs.tech/<rel>`, or a skipped test when it is not installed.
fn volare(alloc: std.mem.Allocator, rel: []const u8) ![]u8 {
    const home = std.c.getenv("HOME") orelse return error.SkipZigTest;
    const path = try alloc.print("{s}/.volare/sky130A/libs.tech/{s}", .{ std.mem.span(home), rel });
    std.Io.Dir.cwd().access(io, path, .{}) catch {
        alloc.free(path);
        return error.SkipZigTest;
    };
    return path;
}

fn ext(path: []const u8) []const u8 {
    return path[std.mem.lastIndexOfScalar(u8, path, '.').? + 1 ..];
}

fn opIs(t: *const exec.Trace, r: exec.Row, name: []const u8) bool {
    return std.mem.eql(u8, t.str(t.ops.items[r.op]), name);
}

fn firstRow(t: *const exec.Trace, name: []const u8) ?usize {
    for (0..t.rows.len) |i| if (opIs(t, t.rows.get(i), name)) return i;
    return null;
}

fn countOp(t: *const exec.Trace, name: []const u8) u32 {
    var n: u32 = 0;
    for (0..t.rows.len) |i| n += @intFromBool(opIs(t, t.rows.get(i), name));
    return n;
}

fn hasError(t: *const exec.Trace, kind: exec.ErrorKind) bool {
    for (t.errors.items) |e| if (e.kind == kind) return true;
    return false;
}

fn lineText(deck: []const u8, line: u32) []const u8 {
    assert(line > 0);
    var it = std.mem.splitScalar(u8, deck, '\n');
    for (1..line) |_| _ = it.next();
    return it.next() orelse "";
}

fn isOutputLine(text: []const u8) bool {
    const code = std.mem.trimStart(u8, text, " \t");
    return code.len > 0 and code[0] != '#' and std.mem.indexOf(u8, code, ".output(") != null;
}

/// Whether `text` holds a decimal literal (`0.14`, `100.0`) equal to `d`.
fn hasLiteral(text: []const u8, d: exec.Decimal) bool {
    var i: usize = 0;
    while (i < text.len) : (i += 1) {
        if (!std.ascii.isDigit(text[i])) continue;
        if (i > 0 and (std.ascii.isAlphanumeric(text[i - 1]) or text[i - 1] == '_')) {
            while (i < text.len and std.ascii.isDigit(text[i])) i += 1;
            continue;
        }
        var mant: i64 = 0;
        var exp: i16 = 0;
        var seen_point = false;
        while (i < text.len) : (i += 1) {
            const ch = text[i];
            if (ch == '.' and !seen_point and i + 1 < text.len and std.ascii.isDigit(text[i + 1])) {
                seen_point = true;
            } else if (std.ascii.isDigit(ch)) {
                mant = mant * 10 + (ch - '0');
                if (seen_point) exp -= 1;
            } else break;
        }
        while (mant != 0 and @rem(mant, 10) == 0) : (exp += 1) mant = @divExact(mant, 10);
        if (seen_point and @abs(mant) == @abs(d.mant) and exp == d.exp) return true;
    }
    return false;
}

test "sky130 KLayout deck: 930 rows and 1 def, 224 outputs, every float a literal of its line" {
    const path = try volare(gpa, "klayout/drc/sky130A_mr.drc");
    defer gpa.free(path);
    const deck = try readFile(path);
    defer gpa.free(deck);
    const rd = [_]exec.Switch{
        .{ .key = "input", .value = "in.gds" },     .{ .key = "top_cell", .value = "top" },
        .{ .key = "report", .value = "out.lyrdb" }, .{ .key = "feol", .value = "1" },
        .{ .key = "beol", .value = "1" },           .{ .key = "offgrid", .value = "1" },
        .{ .key = "seal", .value = "1" },           .{ .key = "floating_met", .value = "1" },
    };
    var t = try exec.traceRuby(gpa, io, deck, path, .{ .rd = &rd });
    defer t.deinit(gpa);
    try expectEqual(0, t.errors.items.len);

    // The one method the deck defines (DRCLayer#with_holes, never called) is a `def` row.
    try expectEqual(1, countOp(&t, "def"));
    const def = t.rows.get(firstRow(&t, "def").?);
    try expectEqual(222, def.line);
    try expectEqual(930, t.rows.len - 1);
    try expectEqual(0, countOp(&t, "block_begin"));
    var lines: std.AutoHashMapUnmanaged(u32, void) = .empty;
    defer lines.deinit(gpa);
    var floats: u32 = 0;
    var lengths: u32 = 0;
    for (0..t.rows.len) |i| {
        const r = t.rows.get(i);
        const text = lineText(deck, r.line);
        if (opIs(&t, r, "output")) {
            try expect(isOutputLine(text));
            try lines.put(gpa, r.line, {});
        }
        for (t.args(r.args)) |a| switch (a) {
            .float => |d| {
                floats += 1;
                try expect(hasLiteral(text, d));
            },
            .length => |len| {
                lengths += 1;
                try expectEqual(exec.Decimal{ .mant = 1, .exp = 0 }, len.dbu);
                if (len.um.mant != 0) try expect(hasLiteral(text, len.um));
            },
            else => {},
        };
    }
    try expectEqual(224, lines.count()); // 224 output rows, on 224 distinct lines
    try expectEqual(179, floats); // every float the run passes, each a literal of its line
    try expectEqual(14, lengths); // `1.dbu` and `0.2 + 1.dbu`
}

test "a deck-defined DRCLayer method runs where it is called, its block once" {
    var t = try traceFile("tests/callback/layer.rb", .{});
    defer t.deinit(gpa);
    try expectEqual(0, t.errors.items.len);
    const want = [_]struct { []const u8, u32 }{
        .{ "def", 3 },             .{ "def", 14 },      .{ "polygons", 15 },
        .{ "RBA::Region.new", 4 }, .{ "data", 5 },      .{ "each", 5 },
        .{ "block_begin", 5 },     .{ "block_arg", 5 }, .{ "holes", 6 },
        .{ ">=", 6 },              .{ "insert", 7 },    .{ "block_end", 5 },
        .{ "DRCLayer.new", 10 },   .{ "output", 16 },
    };
    try expectEqual(want.len, t.rows.len);
    for (want, 0..) |w, i| {
        const r = t.rows.get(i);
        try std.testing.expectEqualStrings(w[0], t.str(t.ops.items[r.op]));
        try expectEqual(w[1], r.line);
    }
    // The block's argument stands for one polygon: `holes` reads it, `insert` takes it.
    try expectEqual(@as(u32, 7), @backingInt(t.rows.get(8).recv));
    try expectEqual(exec.Arg{ .proxy = 7 }, t.args(t.rows.get(10).args)[0]);
    // The method's receiver is the layer it was called on.
    try expectEqual(@as(u32, 2), @backingInt(t.rows.get(4).recv));
}

test "sky130 Netgen setup: both answers to `model blackbox`" {
    const path = try volare(gpa, "netgen/sky130A_setup.tcl");
    defer gpa.free(path);
    const deck = try readFile(path);
    defer gpa.free(deck);
    const cells = "sky130_fd_pr__\\w+|\\m(?:mrdn|mrdp)\\w*";
    var t1 = try exec.traceTcl(gpa, io, deck, path, .{ .blackbox = true, .cells_regexp = cells });
    defer t1.deinit(gpa);
    var t0 = try exec.traceTcl(gpa, io, deck, path, .{ .blackbox = false, .cells_regexp = cells });
    defer t0.deinit(gpa);
    try expectEqual(0, t1.errors.items.len);
    try expectEqual(0, t0.errors.items.len);
    try expectEqual(1285, t1.rows.len);
    try expectEqual(1024, t0.rows.len);

    const counts = [_]struct { []const u8, u32 }{
        .{ "permute", 89 }, .{ "property", 934 }, .{ "model", 88 },
        .{ "puts", 87 },    .{ "equate", 87 },
    };
    for (counts) |k| try expectEqual(k[1], countOp(&t1, k[0]));
    for (0..t1.rows.len) |i| {
        const r = t1.rows.get(i);
        try expectEqual(0, r.file);
        const op = t1.str(t1.ops.items[r.op]);
        try expect(std.mem.indexOf(u8, lineText(deck, r.line), op) != null);
    }

    try expectEqual(16, t1.decisions.items.len);
    const first = t1.decisions.items[0];
    try expectEqual(389, first.line);
    const pattern = t1.args(first.args)[0];
    const decap = "sky130_ef_sc_[^_]+__decap_[[:digit:]]+";
    try std.testing.expectEqualStrings(decap, t1.str(pattern.str));
}

test "sandbox: each hostile deck is refused with an error row, in time" {
    const cases = [_]struct { []const u8, exec.ErrorKind }{
        .{ "write.rb", .denied },      .{ "shell.rb", .denied },      .{ "socket.rb", .denied },
        .{ "loop.rb", .budget },       .{ "alloc.rb", .memory },      .{ "require.rb", .denied },
        .{ "require_up.rb", .denied }, .{ "write.tcl", .denied },     .{ "shell.tcl", .denied },
        .{ "socket.tcl", .denied },    .{ "loop.tcl", .budget },      .{ "alloc.tcl", .memory },
        .{ "source.tcl", .denied },    .{ "source_up.tcl", .denied },
    };
    for (cases) |k| {
        const path = try gpa.print("tests/sandbox/{s}", .{k[0]});
        defer gpa.free(path);
        const start = std.Io.Timestamp.now(io, .awake);
        var t = try traceFile(path, .{ .memory_bytes = 64 << 20 });
        defer t.deinit(gpa);
        const ms = start.untilNow(io, .awake).toMilliseconds();
        errdefer std.debug.print("{s}: {d} ms, {d} errors\n", .{ k[0], ms, t.errors.items.len });
        try expect(ms < sandbox_time_max_ms);
        try expect(hasError(&t, k[1]));
        try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(io, pwned, .{}));
    }
}

test "forced decisions: a comparison in a block is answered by `decide`" {
    for ([_]bool{ true, false }) |yes| {
        var t = try traceFile("tests/callback/layer.rb", .{ .decide = if (yes) "" else "0" });
        defer t.deinit(gpa);
        try expectEqual(0, t.errors.items.len);
        const d = firstRow(&t, "decide").?;
        try expectEqual(exec.Arg{ .boolean = yes }, t.args(t.rows.get(d).args)[0]);
        try std.testing.expect(opIs(&t, t.rows.get(@backingInt(t.rows.get(d).recv)), ">="));
        // The branch's `insert` runs only on the yes path.
        try expectEqual(@as(u32, @intFromBool(yes)), countOp(&t, "insert"));
    }
}

test "includes under the deck's directory load, with their own file and lines" {
    for ([_][]const u8{ "tests/include/main.rb", "tests/include/main.tcl" }) |path| {
        var t = try traceFile(path, .{});
        defer t.deinit(gpa);
        errdefer for (t.errors.items) |e| std.debug.print("{s}: {s}\n", .{ path, t.str(e.msg) });
        try expectEqual(0, t.errors.items.len);
        // Ruby also records the helper's top-level `def`.
        const ruby = std.mem.endsWith(u8, path, ".rb");
        try expectEqual(@as(usize, if (ruby) 4 else 3), t.rows.len);
        try expectEqual(2, t.files.items.len);
        const helper = t.rows.get(t.rows.len - 2);
        try expectEqual(1, helper.file);
        try expectEqual(2, helper.line);
        const helper_path = t.str(t.files.items[1]);
        try expect(std.mem.endsWith(u8, helper_path, ext(path)));
        try expect(std.mem.indexOf(u8, helper_path, "sub/helper.") != null);
    }
}

test "the budget and the memory cap are options" {
    var t = try traceFile("tests/include/main.rb", .{ .budget = 10 });
    defer t.deinit(gpa);
    try expect(hasError(&t, .budget));
    var m = try traceFile("tests/include/main.rb", .{ .memory_bytes = 1 << 10 });
    defer m.deinit(gpa);
    try expect(hasError(&m, .memory));
}

test "large Ruby scopes preserve closures and both sides of long branches" {
    var src: std.Io.Writer.Allocating = .init(gpa);
    defer src.deinit();
    for (0..320) |i| try src.writer.print("var{d} = {d}\n", .{ i, i });
    try src.writer.writeAll("if $run\n");
    for (0..4000) |_| try src.writer.writeAll("var319 += 1\n");
    try src.writer.writeAll("end\n1.times { observed(var319) }\n");
    for ([_]bool{ false, true }) |run| {
        const rd: []const exec.Switch = if (run) &.{.{ .key = "run", .value = "1" }} else &.{};
        var t = try exec.traceRuby(gpa, io, src.written(), "long.rb", .{ .rd = rd });
        defer t.deinit(gpa);
        try expectEqual(0, t.errors.items.len);
        const row = t.rows.get(firstRow(&t, "observed") orelse return error.MissingRow);
        try expectEqual(@as(i64, if (run) 4319 else 319), t.args(row.args)[0].int);
    }
}

test "resolver provides read-only glob, expansion and metadata, JSON and regexp are values" {
    const deck =
        \\paths = Dir.glob("sub/*.rb")
        \\raise "glob" unless paths == ["sub/helper.rb"]
        \\path = File.expand_path(paths.first)
        \\raise "stat" unless File.file?(path) && File.directory?(File.dirname(path))
        \\raise "read" unless File.read(path).include?("helper_layer")
        \\raise "regexp" unless "R.7" =~ /^(r\.\d)$/i
        \\raise "capture" unless Regexp.last_match(1) == "R.7"
        \\doc = JSON.parse('{"\u03b1":[3,1.5,true,false,null]}')
        \\raise "json" unless doc["α"] == [3,1.5,true,false,nil]
        \\observed(1)
    ;
    var t = try exec.traceRuby(gpa, io, deck, "tests/include/main.rb", .{});
    defer t.deinit(gpa);
    try expectEqual(0, t.errors.items.len);
    try expect(firstRow(&t, "observed") != null);
    for ([_][]const u8{
        "Dir.glob('../*.rb')", "File.expand_path('../outside')", "File.exist?('../secret')",
    }) |denied| {
        var failure = try exec.traceRuby(gpa, io, denied, "tests/include/main.rb", .{});
        defer failure.deinit(gpa);
        try expect(hasError(&failure, .denied));
    }
}
