//! Calibre compile-time TVF: a `#!tvf` file runs in a safe Tcl child against recording
//! `tvf::` stubs (stubs/tvf.tcl) → the SVRF text it writes, each chunk with the TVF
//! file:line that wrote it, and report rows. The SVRF reader reads the text.
//! Cites: docs/dev/PLAN.md 5.1 (traced execution, TVF, sandbox); docs/verification.md 10
//! (what Calibre 2026.1 writes for the same files).
//!
//! One run is one interpreter: Tcl `source` shares it, and a TVF file an SVRF `INCLUDE`
//! names is its own run, sharing only `Options.globals` (the `tvf::*_global_variable`
//! table) with the others of the same deck load.
//!
//! Contents:
//! - `pub const Options = struct`, `pub const Globals = struct`, `Globals.deinit`
//! - `pub const Code = enum`, `pub const Row = struct`, `pub const Chunk = struct`
//! - `pub const Capture = struct`, `Capture.deinit`, `Capture.origin`, `Capture.str`
//! - `pub fn isTvf(text: []const u8) bool`
//! - `pub fn captureTvf(gpa, io, deck, path, opts) Allocator.Error!Capture`

const std = @import("std");
const Allocator = std.mem.Allocator;
const assert = std.debug.assert;
const tcl_targets = @import("tcl_targets");
const trace = @import("trace.zig");
const Trace = trace.Trace;
const Span = trace.Span;

pub const Options = struct {
    /// What `tvf::get_tvf_arg` answers (Calibre's `-tvfarg`).
    arg: []const u8 = "",
    /// The `::env` array the file sees; nothing of the host's environment.
    env: []const Pair = &.{},
    /// What `tvf::get_calibre_version` answers.
    calibre_version: []const u8 = "2026.1_17.11",
    /// Directories besides the file's own that `source` may read.
    include_roots: []const []const u8 = &.{},
    /// The global-variable table of the deck load: read at the start, replaced at the end.
    globals: ?*Globals = null,
    /// Tcl commands before the run stops with a `budget` row.
    budget: u64 = 20_000_000,
    /// Wall time before a `budget` row.
    time_ms: u64 = 2_000,
    /// Bytes the interpreter may allocate beyond what it holds at the start.
    memory_bytes: usize = 256 << 20,
};

pub const Pair = struct { key: []const u8, value: []const u8 };

/// `tvf::set_global_variable` values shared by the TVF files of one deck load. Owns its
/// strings: key, value, key, value, where a key is the Tcl list `name ?index ...?`.
pub const Globals = struct {
    pairs: std.ArrayList([]u8) = .empty,

    pub fn deinit(g: *Globals, gpa: Allocator) void {
        for (g.pairs.items) |s| gpa.free(s);
        g.pairs.deinit(gpa);
        g.* = undefined;
    }
};

/// Why a report row exists: the reader's three codes, then what stopped or refused the
/// run (in `trace.ErrorKind` order).
pub const Code = enum {
    unknown_construct,
    unsupported,
    assumed,
    @"error",
    budget,
    memory,
    denied,
    not_found,
};

/// One report row; `file` indexes `Capture.trace.files` (0 is the TVF file), `line` 0 is
/// about no line.
pub const Row = struct { code: Code, file: u16, line: u32, msg: Span };

/// One piece of SVRF text: it starts on line `svrf_line` (from 1) of `Capture.svrf` and was
/// written by line `line` of `file`.
pub const Chunk = struct { svrf_line: u32, line: u32, file: u16 };

pub const Capture = struct {
    /// The run's record: `files` (paths) and the bytes `Row.msg` points into.
    trace: Trace,
    /// The SVRF the file wrote, every chunk ending in a newline.
    svrf: std.ArrayList(u8) = .empty,
    chunks: std.ArrayList(Chunk) = .empty,
    rows: std.ArrayList(Row) = .empty,

    pub fn deinit(cap: *Capture, gpa: Allocator) void {
        cap.trace.deinit(gpa);
        cap.svrf.deinit(gpa);
        cap.chunks.deinit(gpa);
        cap.rows.deinit(gpa);
        cap.* = undefined;
    }

    /// The TVF file and line that wrote line `svrf_line` (from 1) of `svrf`; null past
    /// the end or when nothing was written.
    pub fn origin(cap: *const Capture, svrf_line: u32) ?struct { file: u16, line: u32 } {
        const items = cap.chunks.items;
        const n = std.sort.partitionPoint(Chunk, items, svrf_line, chunkStartsBy);
        if (n == 0 or svrf_line == 0) return null;
        const c = items[n - 1];
        assert(c.svrf_line <= svrf_line);
        return .{ .file = c.file, .line = c.line };
    }

    /// The text of a row's message or of a path in `trace.files`.
    pub fn str(cap: *const Capture, s: Span) []const u8 {
        return cap.trace.str(s);
    }
};

/// Whether `text` is a compile-time TVF file: its first line starts `#!`, optional blanks,
/// then `tvf` in any case (a blank line before it makes it no TVF file).
pub fn isTvf(text: []const u8) bool {
    if (!std.mem.startsWith(u8, text, "#!")) return false;
    const rest = std.mem.trimStart(u8, text[2..], " \t");
    return rest.len >= 3 and std.ascii.eqlIgnoreCase(rest[0..3], "tvf");
}

/// Runs the TVF file `deck` (the bytes of the file at `path`) and returns the SVRF it wrote;
/// the caller owns the capture. A Tcl error, an unknown `tvf::` command, a sandbox refusal
/// or an exhausted budget is a `Row` (the SVRF written before it is kept), never an error
/// return. `io` reads `source`d files. Not thread-safe (libtcl is unthreaded).
pub fn captureTvf(
    gpa: Allocator,
    io: std.Io,
    deck: []const u8,
    path: []const u8,
    opts: Options,
) Allocator.Error!Capture {
    assert(opts.budget > 0);
    var b = try trace.Builder.init(gpa, io, path, opts.include_roots);
    var scratch: std.heap.ArenaAllocator = .init(gpa);
    defer scratch.deinit();
    if (isTvf(deck)) {
        const rd = inputs(scratch.allocator(), path, opts) catch |err| return fail(&b, err);
        const in: TclIn = .{
            .deck = .of(deck),
            .path = .of(path),
            .prelude = .of(@embedFile("stubs/tvf.tcl")),
            .rd = rd.ptr,
            .rd_n = rd.len,
            .cells = &.{},
            .cells_n = 0,
            .library = &tcl_library,
            .library_n = tcl_library.len,
            .symbolic_cell = .of(""),
            .cells_regexp = .of(""),
            .budget = opts.budget,
            .time_ms = opts.time_ms,
            .mem_cap = opts.memory_bytes,
            .blackbox = 0,
        };
        lr_tcl_trace(&b, &in);
    }
    var cap: Capture = .{ .trace = try b.finish() };
    errdefer cap.deinit(gpa);
    if (!isTvf(deck)) {
        const msg = "the first line is not #!tvf";
        try addRow(gpa, &cap, .@"error", 0, 1, msg);
        return cap;
    }
    try collect(gpa, &cap, opts.globals);
    return cap;
}

// ---- private ----

/// `lr_str` and `lr_tcl_in` of `c/host.h` (root.zig has the same mirror for `traceTcl`).
const Str = extern struct {
    s: [*]const u8,
    n: usize,

    fn of(s: []const u8) Str {
        return .{ .s = s.ptr, .n = s.len };
    }
};

const TclIn = extern struct {
    deck: Str,
    path: Str,
    prelude: Str,
    rd: [*]const Str,
    rd_n: usize,
    cells: [*]const Str,
    cells_n: usize,
    library: [*]const Str,
    library_n: usize,
    symbolic_cell: Str,
    cells_regexp: Str,
    budget: u64,
    time_ms: u64,
    mem_cap: usize,
    blackbox: i32,
};

extern fn lr_tcl_trace(ctx: *trace.Builder, in: *const TclIn) void;

const tcl_library = blk: {
    var pairs: [tcl_targets.library.len * 2]Str = undefined;
    for (tcl_targets.library, 0..) |name, i| {
        pairs[2 * i] = .of(name);
        pairs[2 * i + 1] = .of(@embedFile("tcl-library/" ++ name));
    }
    break :blk pairs;
};

fn chunkStartsBy(line: u32, c: Chunk) bool {
    return c.svrf_line <= line;
}

fn fail(b: *trace.Builder, err: Allocator.Error) Allocator.Error {
    b.oom = true;
    if (b.finish()) |_| unreachable else |_| return err;
}

/// The prelude's `::lr::rd` pairs (stubs/tvf.tcl names the keys).
fn inputs(scratch: Allocator, path: []const u8, opts: Options) Allocator.Error![]Str {
    var rd: std.ArrayList(Str) = .empty;
    try rd.appendSlice(scratch, &.{ .of("arg"), .of(opts.arg) });
    try rd.appendSlice(scratch, &.{ .of("version"), .of(opts.calibre_version) });
    // What Calibre's own `calibre -E <out> [-tvfarg <arg>] <file>` would give the file.
    const tail = std.fs.path.basename(path);
    const argv_tvfarg = [_][]const u8{ "-E", "lrack.svrf", "-tvfarg", opts.arg, tail };
    const argv_plain = [_][]const u8{ "-E", "lrack.svrf", tail };
    const argv: []const []const u8 = if (opts.arg.len > 0) &argv_tvfarg else &argv_plain;
    for (argv) |w| try rd.appendSlice(scratch, &.{ .of("argv"), .of(w) });
    for (opts.env) |e| {
        const key = try scratch.print("env:{s}", .{e.key});
        try rd.appendSlice(scratch, &.{ .of(key), .of(e.value) });
    }
    if (opts.globals) |g| {
        assert(g.pairs.items.len % 2 == 0);
        var i: usize = 0;
        while (i < g.pairs.items.len) : (i += 2) {
            const key = try scratch.print("g:{s}", .{g.pairs.items[i]});
            try rd.appendSlice(scratch, &.{ .of(key), .of(g.pairs.items[i + 1]) });
        }
    }
    assert(rd.items.len % 2 == 0);
    return rd.items;
}

/// The trace's rows → SVRF chunks and report rows, in the order the run made them.
fn collect(gpa: Allocator, cap: *Capture, globals: ?*Globals) Allocator.Error!void {
    const t = &cap.trace;
    const rows = t.rows.slice();
    var e: usize = 0;
    var svrf_line: u32 = 1;
    for (0..rows.len) |i| {
        while (e < t.errors.items.len and t.errors.items[e].at <= i) : (e += 1) {
            try addError(gpa, cap, t.errors.items[e]);
        }
        const r = rows.get(i);
        const op = t.str(t.ops.items[r.op]);
        const args = t.args(r.args);
        if (std.mem.eql(u8, op, "globals")) {
            if (globals) |g| try replaceGlobals(gpa, g, t, args);
            continue;
        }
        assert(args.len == 1);
        const text = t.str(args[0].str);
        if (std.mem.eql(u8, op, "svrf")) {
            try cap.chunks.append(gpa, .{ .svrf_line = svrf_line, .line = r.line, .file = r.file });
            try cap.svrf.ensureUnusedCapacity(gpa, text.len + 1);
            cap.svrf.appendSliceAssumeCapacity(text);
            cap.svrf.appendAssumeCapacity('\n');
            svrf_line += @intCast(std.mem.countScalar(u8, text, '\n') + 1);
            continue;
        }
        const code: Code = if (std.mem.eql(u8, op, "unknown"))
            .unknown_construct
        else if (std.mem.eql(u8, op, "unsupported"))
            .unsupported
        else
            .assumed;
        assert(code != .assumed or std.mem.eql(u8, op, "assumed"));
        const row: Row = .{ .code = code, .file = r.file, .line = r.line, .msg = args[0].str };
        try cap.rows.append(gpa, row);
    }
    for (t.errors.items[e..]) |er| try addError(gpa, cap, er);
}

/// A trace error as a row; a Tcl error where an `unknown_construct` or `unsupported` row
/// already stands is that row's own consequence, and is left out.
fn addError(gpa: Allocator, cap: *Capture, er: trace.ErrorRow) Allocator.Error!void {
    const code: Code = switch (er.kind) {
        .@"error" => .@"error",
        .budget => .budget,
        .memory => .memory,
        .denied => .denied,
        .not_found => .not_found,
    };
    if (code == .@"error") for (cap.rows.items) |r| {
        const said = r.code == .unknown_construct or r.code == .unsupported or r.code == .denied;
        if (said and r.file == er.file and r.line == er.line) return;
    };
    try cap.rows.append(gpa, .{ .code = code, .file = er.file, .line = er.line, .msg = er.msg });
}

fn addRow(gpa: Allocator, cap: *Capture, code: Code, file: u16, line: u32, msg: []const u8) !void {
    const start: u32 = @intCast(cap.trace.bytes.items.len);
    try cap.trace.bytes.appendSlice(gpa, msg);
    const span: Span = .{ .start = start, .len = @intCast(msg.len) };
    try cap.rows.append(gpa, .{ .code = code, .file = file, .line = line, .msg = span });
}

fn replaceGlobals(gpa: Allocator, g: *Globals, t: *const Trace, args: []const trace.Arg) !void {
    assert(args.len % 2 == 0);
    var fresh: std.ArrayList([]u8) = .empty;
    errdefer {
        for (fresh.items) |s| gpa.free(s);
        fresh.deinit(gpa);
    }
    try fresh.ensureTotalCapacity(gpa, args.len);
    for (args) |a| fresh.appendAssumeCapacity(try gpa.dupe(u8, t.str(a.str)));
    g.deinit(gpa);
    g.* = .{ .pairs = fresh };
}

test {
    _ = @import("tvf_tests.zig");
}
