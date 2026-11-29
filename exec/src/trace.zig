//! A deck run's record: the C hosts' callbacks (`lr_row`, `lr_decision`, `lr_error`,
//! `lr_include`, declared in `c/host.h`) → `Trace` rows.
//! Cites: docs/dev/PLAN.md 5.1 (traced execution: rows, numbers, sandbox), 3 (lengths are
//! `decimal µm + integer dbu`); docs/verification.md 3 (15-significant-digit rule).
//!
//! Contents:
//! - `pub const ErrorKind = enum(u8)`, `pub const Decimal = struct`, `pub const Length = struct`
//! - `pub const Span = struct`, `pub const Arg = union(enum)`, `pub const Recv = enum(u32)`
//! - `pub const Row = struct`, `pub const Decision = struct`, `pub const ErrorRow = struct`
//! - `pub const Trace = struct`, `Trace.deinit`, `Trace.str`, `Trace.args`
//! - `pub const Builder = struct`, `Builder.init`, `Builder.finish`
//! - `pub fn decimal15(x: f64) ?Decimal`

const std = @import("std");
const Allocator = std.mem.Allocator;
const assert = std.debug.assert;
const Io = std.Io;

/// What stopped or refused part of a run. Same order as `enum lr_err` in `c/host.h`.
pub const ErrorKind = enum(u8) { @"error", budget, memory, denied, not_found };

/// An exact decimal: `mant * 10^exp`, with no trailing zero in `mant` (zero is `0e0`).
pub const Decimal = struct { mant: i64, exp: i16 };

/// A length that depends on the layout: `um` microns plus `dbu` database units.
pub const Length = struct { um: Decimal, dbu: Decimal };

/// A byte range in `Trace.bytes`.
pub const Span = struct { start: u32, len: u32 };

/// One argument value. `list` and `hash` give how many values follow as their items (a
/// hash: key, value, key, value); `range` is followed by its two ends.
pub const Arg = union(enum) {
    proxy: u32,
    int: i64,
    float: Decimal,
    str: Span,
    sym: Span,
    nil,
    boolean: bool,
    list: u32,
    hash: u32,
    range: enum { inclusive, exclusive },
    length: Length,
    /// A value the trace does not carry: its class name, or `NaN`/`Infinity`.
    opaque_value: Span,
};

/// The row a call was made on, or `none`.
pub const Recv = enum(u32) { none = std.math.maxInt(u32), _ };

/// One recorded call. `file` indexes `Trace.files` (0 is the deck); `args` is a range of
/// `Trace.arg_pool` holding the arguments in preorder.
pub const Row = struct {
    line: u32,
    file: u16,
    op: u32,
    recv: Recv,
    args: Span,
};

/// A branch the run took on a symbolic value (Tcl: `regexp` on the symbolic cell), recorded
/// before row `at`.
pub const Decision = struct { at: u32, line: u32, file: u16, op: u32, args: Span };

/// A refusal or failure, recorded before row `at`.
pub const ErrorRow = struct { at: u32, line: u32, file: u16, kind: ErrorKind, msg: Span };

/// Everything one deck run recorded. Owns all its memory; `deinit` frees it.
pub const Trace = struct {
    rows: std.MultiArrayList(Row) = .empty,
    decisions: std.ArrayList(Decision) = .empty,
    errors: std.ArrayList(ErrorRow) = .empty,
    arg_pool: std.ArrayList(Arg) = .empty,
    /// Interned op names: `Row.op` indexes this list.
    ops: std.ArrayList(Span) = .empty,
    /// Paths of the deck (index 0) and of every file it included.
    files: std.ArrayList(Span) = .empty,
    /// Text of every string, op name, path and message the trace holds.
    bytes: std.ArrayList(u8) = .empty,

    pub fn deinit(trace: *Trace, gpa: Allocator) void {
        trace.rows.deinit(gpa);
        trace.decisions.deinit(gpa);
        trace.errors.deinit(gpa);
        trace.arg_pool.deinit(gpa);
        trace.ops.deinit(gpa);
        trace.files.deinit(gpa);
        trace.bytes.deinit(gpa);
        trace.* = undefined;
    }

    /// The text of a span. Invalidated by any later append to the trace.
    pub fn str(trace: *const Trace, s: Span) []const u8 {
        return trace.bytes.items[s.start..][0..s.len];
    }

    /// The arguments of a row or decision, in preorder.
    pub fn args(trace: *const Trace, s: Span) []const Arg {
        return trace.arg_pool.items[s.start..][0..s.len];
    }
};

/// The run in progress: the `ctx` the C hosts pass back to the callbacks. Holds the files
/// read so far, so an included file is read once and its bytes outlive the run.
pub const Builder = struct {
    gpa: Allocator,
    io: Io,
    trace: Trace = .{},
    /// Absolute, symlink-free directories an include may resolve into.
    roots: std.ArrayList([]u8) = .empty,
    /// The bytes of every file in `trace.files` past the deck, NUL-terminated paths first.
    sources: std.ArrayList(Source) = .empty,
    path_result: std.ArrayList(u8) = .empty,
    op_index: std.StringArrayHashMapUnmanaged(u32) = .empty,
    /// The deck's real path: Tcl reports frames by it, so it also means file 0.
    deck_real: ?[:0]u8 = null,
    /// Set when a callback ran out of memory; the run's result is then `error.OutOfMemory`.
    oom: bool = false,

    const Source = struct { path: [:0]u8, bytes: []u8 };

    /// Starts a trace of the deck at `deck_path`. The deck's directory and `include_roots`
    /// are where includes may resolve. `finish` ends the run and frees it on every path.
    pub fn init(
        gpa: Allocator,
        io: Io,
        deck_path: []const u8,
        include_roots: []const []const u8,
    ) Allocator.Error!Builder {
        var b: Builder = .{ .gpa = gpa, .io = io };
        errdefer b.deinit();
        try b.trace.files.append(gpa, try b.text(deck_path));
        b.deck_real = Io.Dir.cwd().realPathFileAlloc(io, deck_path, gpa) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => null, // a deck given only as bytes
        };
        try b.addRoot(std.fs.path.dirname(deck_path) orelse ".");
        for (include_roots) |root| try b.addRoot(root);
        assert(b.trace.files.items.len == 1);
        return b;
    }

    /// Ends the run: returns the trace (the caller owns it) and frees the run's other state.
    pub fn finish(b: *Builder) Allocator.Error!Trace {
        defer b.deinit();
        if (b.oom) return error.OutOfMemory;
        const trace = b.trace;
        b.trace = .{};
        return trace;
    }

    // ---- private ----

    fn deinit(b: *Builder) void {
        for (b.roots.items) |r| b.gpa.free(r);
        b.roots.deinit(b.gpa);
        for (b.sources.items) |s| {
            b.gpa.free(s.path);
            b.gpa.free(s.bytes);
        }
        b.sources.deinit(b.gpa);
        b.path_result.deinit(b.gpa);
        for (b.op_index.keys()) |k| b.gpa.free(k);
        if (b.deck_real) |r| b.gpa.free(r);
        b.op_index.deinit(b.gpa);
        b.trace.deinit(b.gpa);
    }

    fn addRoot(b: *Builder, dir: []const u8) Allocator.Error!void {
        const real = Io.Dir.cwd().realPathFileAlloc(b.io, dir, b.gpa) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return, // a root that does not exist admits nothing
        };
        defer b.gpa.free(real);
        try b.roots.append(b.gpa, try b.gpa.dupe(u8, real));
    }

    fn text(b: *Builder, s: []const u8) Allocator.Error!Span {
        const start: u32 = @intCast(b.trace.bytes.items.len);
        try b.trace.bytes.appendSlice(b.gpa, s);
        return .{ .start = start, .len = @intCast(s.len) };
    }

    fn op(b: *Builder, name: []const u8) Allocator.Error!u32 {
        if (b.op_index.get(name)) |i| return i;
        const key = try b.gpa.dupe(u8, name);
        errdefer b.gpa.free(key);
        const i: u32 = @intCast(b.trace.ops.items.len);
        try b.op_index.put(b.gpa, key, i);
        try b.trace.ops.append(b.gpa, try b.text(name));
        return i;
    }

    /// The `Trace.files` index of a path the hosts report; an unknown path is added.
    fn file(b: *Builder, path: []const u8) Allocator.Error!u16 {
        if (path.len == 0) return 0;
        if (b.deck_real) |r| if (samePath(r, path)) return 0;
        for (b.trace.files.items, 0..) |f, i| {
            if (std.mem.eql(u8, b.trace.str(f), path)) return @intCast(i);
        }
        try b.trace.files.append(b.gpa, try b.text(path));
        return @intCast(b.trace.files.items.len - 1);
    }

    fn appendArgs(b: *Builder, vals: []const c.Val) Allocator.Error!Span {
        const start: u32 = @intCast(b.trace.arg_pool.items.len);
        try b.trace.arg_pool.ensureUnusedCapacity(b.gpa, vals.len);
        for (vals) |v| b.trace.arg_pool.appendAssumeCapacity(try b.arg(v));
        assert(b.trace.arg_pool.items.len == start + vals.len);
        return .{ .start = start, .len = @intCast(vals.len) };
    }

    fn arg(b: *Builder, v: c.Val) Allocator.Error!Arg {
        assert(v.tag <= @backingInt(c.Tag.@"opaque"));
        if (v.s == null) assert(v.n == 0);
        const s = if (v.s) |p| p[0..v.n] else "";
        return switch (@as(c.Tag, @fromBackingInt(v.tag))) {
            .proxy => .{ .proxy = @intCast(v.i) },
            .int => .{ .int = v.i },
            .float => if (decimal15(v.f)) |d|
                .{ .float = d }
            else
                .{ .opaque_value = try b.text(floatName(v.f)) },
            .str => .{ .str = try b.text(s) },
            .sym => .{ .sym = try b.text(s) },
            .nil => .nil,
            .true => .{ .boolean = true },
            .false => .{ .boolean = false },
            .list => .{ .list = v.count },
            .hash => .{ .hash = v.count },
            .range => .{ .range = if (v.i != 0) .exclusive else .inclusive },
            .length => .{ .length = .{
                .um = decimal15(v.f) orelse .{ .mant = 0, .exp = 0 },
                .dbu = decimal15(v.f2) orelse .{ .mant = 0, .exp = 0 },
            } },
            .@"opaque" => .{ .opaque_value = try b.text(s) },
        };
    }

    fn row(b: *Builder, at: c.Where, name: []const u8, recv: i64, vals: []const c.Val) !u32 {
        const id: u32 = @intCast(b.trace.rows.len);
        try b.trace.rows.append(b.gpa, .{
            .line = lineOf(at),
            .file = try b.file(at.path()),
            .op = try b.op(name),
            .recv = if (recv < 0) .none else @fromBackingInt(@as(u32, @intCast(recv))),
            .args = try b.appendArgs(vals),
        });
        return id;
    }
};

/// The C side of `c/host.h`.
const c = struct {
    const Tag = enum(u32) {
        proxy,
        int,
        float,
        str,
        sym,
        nil,
        true,
        false,
        list,
        hash,
        range,
        length,
        @"opaque",
    };
    const Val = extern struct {
        tag: u32,
        count: u32,
        i: i64,
        f: f64,
        f2: f64,
        s: ?[*]const u8,
        n: usize,
    };
    const Where = extern struct {
        file: ?[*]const u8,
        file_n: usize,
        line: i32,

        fn path(w: Where) []const u8 {
            return if (w.file) |f| f[0..w.file_n] else "";
        }
    };
    const Call = extern struct {
        at: Where,
        op: [*]const u8,
        op_n: usize,
        recv: i64,
        args: ?[*]const Val,
        args_n: usize,

        fn name(call: *const Call) []const u8 {
            return call.op[0..call.op_n];
        }

        fn vals(call: *const Call) []const Val {
            return if (call.args) |a| a[0..call.args_n] else &.{};
        }
    };
    const Request = extern struct {
        name: [*]const u8,
        name_n: usize,
        from: ?[*]const u8,
        from_n: usize,
        ext: [*:0]const u8,
        path: ?[*:0]const u8,
        path_n: usize,
        bytes: ?[*]const u8,
        bytes_n: usize,
    };
};
/// Rounds `x` to 15 significant digits, the digits mruby's reader is good for (it is not
/// correctly rounded: `0.3` reads one unit off), and returns the exact decimal of that.
/// Returns null for NaN and the infinities.
pub fn decimal15(x: f64) ?Decimal {
    if (!std.math.isFinite(x)) return null;
    if (x == 0) return .{ .mant = 0, .exp = 0 };
    var buf: [40]u8 = undefined;
    // -d.dddddddddddddde-ddd: at most 22 bytes.
    const s = std.fmt.bufPrint(&buf, "{e:.14}", .{x}) catch |err| switch (err) {
        error.NoSpaceLeft => unreachable,
    };
    const e_at = std.mem.indexOfScalar(u8, s, 'e').?;
    var mant: i64 = 0;
    for (s[0..e_at]) |ch| {
        if (ch >= '0' and ch <= '9') mant = mant * 10 + (ch - '0');
    }
    if (s[0] == '-') mant = -mant;
    const exp10 = std.fmt.parseInt(i16, s[e_at + 1 ..], 10) catch |err| switch (err) {
        error.Overflow, error.InvalidCharacter => unreachable, // std.fmt wrote it
    };
    var exp: i16 = exp10 - 14;
    while (@rem(mant, 10) == 0) : (exp += 1) mant = @divExact(mant, 10);
    assert(mant != 0);
    return .{ .mant = mant, .exp = exp };
}

// ---- private ----

/// Equal paths, either separator (Tcl writes `C:/x` for Windows' `C:\x`).
fn samePath(a: []const u8, b: []const u8) bool {
    if (a.len != b.len) return false;
    for (a, b) |x, y| {
        if (x != y and !(std.fs.path.isSep(x) and std.fs.path.isSep(y))) return false;
    }
    return true;
}

fn lineOf(at: c.Where) u32 {
    return @intCast(@max(at.line, 0));
}

fn floatName(x: f64) []const u8 {
    if (std.math.isNan(x)) return "NaN";
    return if (x > 0) "Infinity" else "-Infinity";
}

fn builderOf(ctx: ?*anyopaque) *Builder {
    return @ptrCast(@alignCast(ctx.?));
}

/// A callback cannot return a Zig error through C: the run carries on and `finish` fails.
fn noteOom(b: *Builder, err: Allocator.Error) void {
    assert(err == error.OutOfMemory);
    b.oom = true;
}

export fn lr_row(ctx: ?*anyopaque, call: *const c.Call) u32 {
    const b = builderOf(ctx);
    return b.row(call.at, call.name(), call.recv, call.vals()) catch |err| {
        noteOom(b, err);
        return 0;
    };
}

export fn lr_decision(ctx: ?*anyopaque, call: *const c.Call) void {
    const b = builderOf(ctx);
    assert(call.recv < 0);
    addDecision(b, call) catch |err| noteOom(b, err);
}

fn addDecision(b: *Builder, call: *const c.Call) Allocator.Error!void {
    try b.trace.decisions.append(b.gpa, .{
        .at = @intCast(b.trace.rows.len),
        .line = lineOf(call.at),
        .file = try b.file(call.at.path()),
        .op = try b.op(call.name()),
        .args = try b.appendArgs(call.vals()),
    });
}

export fn lr_error(ctx: ?*anyopaque, kind: i32, at: c.Where, msg: [*]const u8, msg_n: usize) void {
    const b = builderOf(ctx);
    addError(b, @fromBackingInt(@as(u8, @intCast(kind))), at, msg[0..msg_n]) catch |err|
        noteOom(b, err);
}

fn addError(b: *Builder, kind: ErrorKind, at: c.Where, msg: []const u8) Allocator.Error!void {
    try b.trace.errors.append(b.gpa, .{
        .at = @intCast(b.trace.rows.len),
        .line = lineOf(at),
        .file = try b.file(at.path()),
        .kind = kind,
        .msg = try b.text(msg),
    });
}

/// Resolver-backed Ruby metadata. Bytes are copied to mruby before the next call.
export fn lr_path(ctx: ?*anyopaque, req: *c.Request, mode: c_int) i32 {
    const b = builderOf(ctx);
    b.path_result.clearRetainingCapacity();
    const from = if (req.from) |f| f[0..req.from_n] else b.trace.str(b.trace.files.items[0]);
    metadata(b, req.name[0..req.name_n], from, mode) catch |err| return switch (err) {
        error.OutOfMemory => blk: {
            noteOom(b, error.OutOfMemory);
            break :blk @backingInt(ErrorKind.memory);
        },
        error.Denied => @backingInt(ErrorKind.denied),
        error.NotFound => @backingInt(ErrorKind.not_found),
    };
    req.bytes = b.path_result.items.ptr;
    req.bytes_n = b.path_result.items.len;
    assert(mode >= 0);
    assert(mode <= 2);
    return -1;
}

fn metadata(b: *Builder, name: []const u8, from: []const u8, mode: c_int) !void {
    if (b.roots.items.len == 0 or std.mem.indexOfScalar(u8, name, 0) != null) return error.Denied;
    const real = resolveFile(b, name, from) catch |err| {
        if (err != error.NotFound or mode != 0) return err;
        return expandMissing(b, name, from);
    };
    defer b.gpa.free(real);
    if (mode == 0) return b.path_result.appendSlice(b.gpa, real);
    if (mode == 1) {
        const stat = Io.Dir.cwd().statFile(b.io, real, .{}) catch return error.NotFound;
        return b.path_result.append(b.gpa, if (stat.kind == .directory) 'd' else 'f');
    }
    assert(mode == 2);
    var dir = Io.Dir.cwd().openDir(b.io, real, .{ .iterate = true }) catch return error.NotFound;
    defer dir.close(b.io);
    var iter = dir.iterate();
    while (iter.next(b.io) catch return error.NotFound) |entry| {
        if (b.path_result.items.len >= 4 << 20) return error.Denied;
        try b.path_result.appendSlice(b.gpa, entry.name);
        try b.path_result.append(b.gpa, 0);
    }
}

/// Expand a prospective path under an admitted existing ancestor.
fn expandMissing(b: *Builder, name: []const u8, from: []const u8) !void {
    const base = std.fs.path.dirname(from) orelse b.roots.items[0];
    const wanted = try std.fs.path.resolveAlloc(b.gpa, &.{ base, name });
    defer b.gpa.free(wanted);
    if (!underRoots(b, wanted)) return error.Denied;
    var ancestor = wanted;
    while (std.fs.path.dirname(ancestor)) |parent| {
        if (parent.len >= ancestor.len) break;
        ancestor = wanted[0..parent.len];
        const real = realIn(b, base, ancestor) catch |err| switch (err) {
            error.NotFound => continue,
            else => return err,
        };
        defer b.gpa.free(real);
        assert(underRoots(b, real));
        try b.path_result.appendSlice(b.gpa, real);
        return b.path_result.appendSlice(b.gpa, wanted[ancestor.len..]);
    }
    return error.NotFound;
}

export fn lr_include(ctx: ?*anyopaque, req: *c.Request) i32 {
    const b = builderOf(ctx);
    const from = if (req.from) |f| f[0..req.from_n] else b.trace.str(b.trace.files.items[0]);
    const name = req.name[0..req.name_n];
    const source = include(b, name, from, std.mem.span(req.ext)) catch |err| switch (err) {
        error.OutOfMemory => {
            noteOom(b, error.OutOfMemory);
            return @backingInt(ErrorKind.denied);
        },
        error.Denied => return @backingInt(ErrorKind.denied),
        error.NotFound => return @backingInt(ErrorKind.not_found),
    };
    req.path = source.path.ptr;
    req.path_n = source.path.len;
    req.bytes = source.bytes.ptr;
    req.bytes_n = source.bytes.len;
    assert(req.path_n > 0);
    return -1;
}

/// The file `name` names, read once and kept for the run: `ext` appended when it has no
/// extension, looked up beside `from` and then (Tcl's `source` rule) in the working
/// directory, and admitted only when its real path lies under one of the roots.
fn include(b: *Builder, name: []const u8, from: []const u8, ext: []const u8) !Builder.Source {
    const gpa = b.gpa;
    if (std.mem.indexOfScalar(u8, name, 0) != null) return error.Denied;
    const ext_used = if (std.fs.path.extension(name).len == 0) ext else "";
    const named = try std.mem.concat(gpa, u8, &.{ name, ext_used });
    defer gpa.free(named);
    assert(named.len == name.len + ext_used.len);
    return read(b, try resolveFile(b, named, from));
}

fn resolveFile(b: *Builder, name: []const u8, from: []const u8) ![:0]u8 {
    assert(std.mem.indexOfScalar(u8, name, 0) == null);
    // Denied only when every place it could be is outside the roots.
    var denied = true;
    for (0..b.roots.items.len + 2) |index| {
        const base = switch (index) {
            0 => std.fs.path.dirname(from) orelse ".",
            1 => ".",
            else => b.roots.items[index - 2],
        };
        return realIn(b, base, name) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Denied => continue,
            error.NotFound => {
                denied = false;
                continue;
            },
        };
    }
    return if (denied) error.Denied else error.NotFound;
}

/// The real path of `name` under `base`; the caller owns it.
fn realIn(b: *Builder, base: []const u8, name: []const u8) ![:0]u8 {
    const gpa = b.gpa;
    const dir = Io.Dir.cwd().realPathFileAlloc(b.io, base, gpa) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.NotFound,
    };
    defer gpa.free(dir);
    assert(std.fs.path.isAbsolute(dir));
    const wanted = try std.fs.path.resolveAlloc(gpa, &.{ dir, name });
    defer gpa.free(wanted);
    if (!underRoots(b, wanted)) return error.Denied;
    const real = Io.Dir.cwd().realPathFileAlloc(b.io, wanted, gpa) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.NotFound,
    };
    errdefer gpa.free(real);
    assert(std.fs.path.isAbsolute(real));
    if (!underRoots(b, real)) return error.Denied; // a symlink out of the roots
    return real;
}

/// The file at `real` (owned by the caller until this returns), read on first use.
fn read(b: *Builder, real: [:0]u8) !Builder.Source {
    const gpa = b.gpa;
    errdefer gpa.free(real);
    assert(real.len > 0);
    for (b.sources.items) |s| {
        if (std.mem.eql(u8, s.path, real)) {
            gpa.free(real);
            return s;
        }
    }
    const limit: Io.Limit = .limited(64 << 20);
    const bytes = Io.Dir.cwd().readFileAlloc(b.io, real, gpa, limit) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.NotFound,
    };
    errdefer gpa.free(bytes);
    try b.sources.ensureUnusedCapacity(gpa, 1);
    _ = try b.file(real);
    b.sources.appendAssumeCapacity(.{ .path = real, .bytes = bytes });
    assert(b.trace.files.items.len >= b.sources.items.len);
    return b.sources.items[b.sources.items.len - 1];
}

/// Whether the absolute, normalized `path` is a root or lies below one.
fn underRoots(b: *const Builder, path: []const u8) bool {
    for (b.roots.items) |root| {
        if (!std.mem.startsWith(u8, path, root)) continue;
        if (path.len == root.len or std.fs.path.isSep(path[root.len])) return true;
    }
    return false;
}

test "decimal15 gives back the literal mruby misreads" {
    const cases = [_]struct { x: f64, mant: i64, exp: i16 }{
        .{ .x = 0.17500000000000002, .mant = 175, .exp = -3 },
        .{ .x = 0.1 + 0.2, .mant = 3, .exp = -1 },
        .{ .x = 100.0, .mant = 1, .exp = 2 },
        .{ .x = -1.5, .mant = -15, .exp = -1 },
        .{ .x = 1e-5, .mant = 1, .exp = -5 },
        .{ .x = 0, .mant = 0, .exp = 0 },
    };
    for (cases) |k| {
        const d = decimal15(k.x).?;
        try std.testing.expectEqual(k.mant, d.mant);
        try std.testing.expectEqual(k.exp, d.exp);
    }
    try std.testing.expectEqual(null, decimal15(std.math.inf(f64)));
}
