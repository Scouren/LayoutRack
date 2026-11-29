//! Deck interpreters: a KLayout DRC deck (Ruby, in sandboxed mruby 4.0) or a Netgen setup
//! (Tcl, in a safe child of libtcl 8.6.16) runs against recording stubs → a `Trace` of the
//! calls it made, each with its source line. Lowering a trace to the rule IR is not here.
//! Cites: docs/dev/PLAN.md 5.1 (traced execution, sandbox), 5.1a (callbacks run once on
//! symbolic arguments; enumerating their decisions is a later phase), 5.2 (targets).
//!
//! Not thread-safe for Tcl: libtcl is built unthreaded, so one thread traces Tcl decks.
//!
//! Contents:
//! - `pub const Trace`, `Arg`, `Row`, `Decision`, `ErrorRow`, `ErrorKind`, `Decimal`,
//!   `Length`, `Span`, `Recv`, `writeTsv`, `decimal15` (from trace.zig)
//! - `pub const Switch = struct`, `pub const Options = struct`
//! - `pub fn traceRuby(gpa, io, deck, deck_path, opts) Allocator.Error!Trace`
//! - `pub fn traceTcl(gpa, io, deck, deck_path, opts) Allocator.Error!Trace`
//! - `pub const tvf`, `pub const captureTvf` (from tvf.zig)

const std = @import("std");
const Allocator = std.mem.Allocator;
const assert = std.debug.assert;
const tcl_targets = @import("tcl_targets");
const trace = @import("trace.zig");
comptime {
    _ = @import("json.zig");
}
const tsv = @import("tsv.zig");

pub const Trace = trace.Trace;
pub const Arg = trace.Arg;
pub const Row = trace.Row;
pub const Decision = trace.Decision;
pub const ErrorRow = trace.ErrorRow;
pub const ErrorKind = trace.ErrorKind;
pub const Decimal = trace.Decimal;
pub const Length = trace.Length;
pub const Span = trace.Span;
pub const Recv = trace.Recv;
pub const writeTsv = tsv.writeTsv;
pub const decimal15 = trace.decimal15;
/// Calibre compile-time TVF capture (phase 5b): `tvf.Options`, `tvf.Capture`, ...
pub const tvf = @import("tvf.zig");
pub const captureTvf = tvf.captureTvf;

/// A deck switch, KLayout's `-rd key=value`: a Ruby global `$key`, a Tcl global `::key`.
pub const Switch = struct { key: []const u8, value: []const u8 };

pub const Options = struct {
    rd: []const Switch = &.{},
    /// mruby VM instructions, or Tcl commands, before the run stops with a `budget` row.
    budget: u64 = 20_000_000,
    /// Tcl only: wall time before a `budget` row (a bytecode loop like `while 1 {}` runs
    /// no commands, so the command budget alone cannot stop it).
    time_ms: u64 = 2_000,
    /// Bytes the interpreter may allocate beyond what it holds at the start.
    memory_bytes: usize = 256 << 20,
    /// Directories besides the deck's own that `require`, `load` and `source` may read.
    include_roots: []const []const u8 = &.{},
    /// Tcl: Netgen's answer to `model blackbox`.
    blackbox: bool = true,
    /// Tcl: what `cells list` answers, before `cells_regexp` matches and `symbolic_cell`.
    cells: []const []const u8 = &.{},
    /// Tcl: an ARE whose matches in the deck text are added to the cell list.
    cells_regexp: []const u8 = "",
    /// Tcl: the cell standing for every cell not listed; a `regexp` on it is a decision.
    symbolic_cell: []const u8 = "<CELL>",
    /// Ruby: forced decisions. When set, a comparison on a proxy inside a block (a
    /// check-time callback) is answered by character N of this string for the run's Nth
    /// such comparison (`0` no, anything else yes; past the end, yes) and recorded with a
    /// `decide` row holding the answer. Null: comparisons return proxies (one path).
    decide: ?[]const u8 = null,
};

/// `lr_str`, `lr_ruby_in` and `lr_tcl_in` of `c/host.h`.
const Str = extern struct {
    s: [*]const u8,
    n: usize,

    fn of(s: []const u8) Str {
        return .{ .s = s.ptr, .n = s.len };
    }
};

const RubyIn = extern struct {
    deck: Str,
    path: Str,
    prelude: Str,
    rd: [*]const Str,
    rd_n: usize,
    budget: u64,
    mem_cap: usize,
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

extern fn lr_ruby_trace(ctx: *trace.Builder, in: *const RubyIn) void;
extern fn lr_tcl_trace(ctx: *trace.Builder, in: *const TclIn) void;

/// Name/content pairs of the embedded Tcl script library.
const tcl_library = blk: {
    var pairs: [tcl_targets.library.len * 2]Str = undefined;
    for (tcl_targets.library, 0..) |name, i| {
        pairs[2 * i] = .of(name);
        pairs[2 * i + 1] = .of(@embedFile("tcl-library/" ++ name));
    }
    break :blk pairs;
};

/// Runs a KLayout DRC deck (`deck`, the bytes of the file at `deck_path`) and returns what
/// it recorded; the caller owns the trace. A deck error, a sandbox refusal or an exhausted
/// budget is an `ErrorRow`, never an error return. `io` reads included files.
pub fn traceRuby(
    gpa: Allocator,
    io: std.Io,
    deck: []const u8,
    deck_path: []const u8,
    opts: Options,
) Allocator.Error!Trace {
    assert(opts.budget > 0);
    var b = try trace.Builder.init(gpa, io, deck_path, opts.include_roots);
    const path = gpa.dupeSentinel(u8, deck_path, 0) catch |err| return fail(&b, err);
    defer gpa.free(path);
    const rd = switches(gpa, opts.rd, opts.decide) catch |err| return fail(&b, err);
    defer gpa.free(rd);
    const in: RubyIn = .{
        .deck = .of(deck),
        .path = .of(b.deck_real orelse path),
        .prelude = .of(@embedFile("stubs/klayout.rb")),
        .rd = rd.ptr,
        .rd_n = rd.len,
        .budget = opts.budget,
        .mem_cap = opts.memory_bytes,
    };
    lr_ruby_trace(&b, &in);
    assert(b.trace.files.items.len >= 1);
    return b.finish();
}

/// Runs a Netgen setup file in a safe Tcl child and returns what it recorded; the caller
/// owns the trace. Errors as for `traceRuby`.
pub fn traceTcl(
    gpa: Allocator,
    io: std.Io,
    deck: []const u8,
    deck_path: []const u8,
    opts: Options,
) Allocator.Error!Trace {
    assert(opts.budget > 0);
    var b = try trace.Builder.init(gpa, io, deck_path, opts.include_roots);
    const rd = switches(gpa, opts.rd, null) catch |err| return fail(&b, err);
    defer gpa.free(rd);
    const cells = gpa.alloc(Str, opts.cells.len) catch |err| return fail(&b, err);
    defer gpa.free(cells);
    for (cells, opts.cells) |*c, name| c.* = .of(name);
    const in: TclIn = .{
        .deck = .of(deck),
        .path = .of(deck_path),
        .prelude = .of(@embedFile("stubs/netgen.tcl")),
        .rd = rd.ptr,
        .rd_n = rd.len,
        .cells = cells.ptr,
        .cells_n = cells.len,
        .library = &tcl_library,
        .library_n = tcl_library.len,
        .symbolic_cell = .of(opts.symbolic_cell),
        .cells_regexp = .of(opts.cells_regexp),
        .budget = opts.budget,
        .time_ms = opts.time_ms,
        .mem_cap = opts.memory_bytes,
        .blackbox = @intFromBool(opts.blackbox),
    };
    lr_tcl_trace(&b, &in);
    assert(b.trace.files.items.len >= 1);
    return b.finish();
}

// ---- private ----

/// Frees the run after a failed setup step.
fn fail(b: *trace.Builder, err: Allocator.Error) Allocator.Error {
    b.oom = true;
    if (b.finish()) |_| unreachable else |_| return err;
}

/// Key/value pairs flattened, keys at even indices; `decide` last, as `$__lr_decide`.
fn switches(gpa: Allocator, rd: []const Switch, decide: ?[]const u8) Allocator.Error![]Str {
    const extra: usize = @intFromBool(decide != null);
    const out = try gpa.alloc(Str, (rd.len + extra) * 2);
    for (rd, 0..) |s, i| {
        out[2 * i] = .of(s.key);
        out[2 * i + 1] = .of(s.value);
    }
    if (decide) |d| {
        out[2 * rd.len] = .of("__lr_decide");
        out[2 * rd.len + 1] = .of(d);
    }
    assert(out.len == (rd.len + extra) * 2);
    return out;
}

test {
    _ = trace;
    _ = tsv;
    _ = tvf;
    _ = @import("tests.zig");
}
