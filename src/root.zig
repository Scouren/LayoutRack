//! LayoutRack: physical-verification rule decks translated between tools
//! through one canonical rule vocabulary, the way SpiceRack translates
//! netlists. This is the surface the command line and the Python extension
//! call: deck text (or a file) in a dialect → canonical rules + a report,
//! and canonical rules → `rules` JSON or a rule-value table.
//!
//! Cites: README.md, docs/dev/PLAN.md 5 (architecture), 5.4 (command line).
//!
//! Contents:
//! - `pub const ir`, `schema`, `decimal`, `rules_json`, `magic`, `write`, `caps`, `klayout`,
//!   `magic_write`, `klayout_read`, `netgen`, `lef`, `lef_write`, `ihp_json`, `fp45_rules`,
//!   `layermap`, `netgen_write`
//! - `pub const Dialect = enum`, `pub fn dialectByName(name: []const u8) ?Dialect`
//! - `pub const ReadOptions = struct`
//! - `pub fn read(arena: Allocator, dialect: Dialect, source: []const u8,
//!   opts: ReadOptions, report: *ir.Report) Allocator.Error!?ir.Rules`
//! - `pub fn readFile(io: std.Io, arena: Allocator, dialect: Dialect, path: []const u8,
//!   opts: ReadOptions, report: *ir.Report) ReadFileError!?ir.Rules`
//! - `pub const ReadFileError`
//! - `pub fn parseLayerNames(arena: Allocator, text: []const u8,
//!   report: *ir.Report) Allocator.Error![]const magic.GdsName`
//! - `pub const input_bytes_max`
//! - `pub fn writeVocabulary(w: *std.Io.Writer) std.Io.Writer.Error!void`

const std = @import("std");
pub const ir = @import("core/ir.zig");
pub const schema = @import("core/schema.zig");
pub const decimal = @import("core/decimal.zig");
pub const rules_json = @import("rules_json.zig");
pub const magic = @import("dialects/magic.zig");
pub const svrf = @import("dialects/svrf.zig");
/// Canonical rules to a target dialect (`write.write`), and the capability table.
pub const write = @import("write.zig");
pub const caps = @import("caps.zig");
pub const klayout = @import("dialects/klayout.zig");
pub const klayout_erc = @import("dialects/klayout_erc.zig");
pub const magic_write = @import("dialects/magic_write.zig");
pub const klayout_read = @import("dialects/klayout_read.zig");
pub const netgen = @import("dialects/netgen.zig");
/// Canonical compare settings → a Netgen LVS setup.
pub const netgen_write = @import("dialects/netgen_write.zig");
pub const lef = @import("dialects/lef.zig");
pub const lef_write = @import("dialects/lef_write.zig");
pub const ihp_json = @import("dialects/ihp_json.zig");
pub const fp45_rules = @import("dialects/fp45_rules.zig");
pub const layermap = @import("dialects/layermap.zig");
/// Calibre compile-time TVF, read as the SVRF it writes (an SVRF deck whose first line is `#!tvf`).
pub const tvf = @import("dialects/tvf.zig");
const exec = @import("exec");
/// `-rd key=value` of a KLayout run (`ReadOptions.rd`).
pub const RdSwitch = exec.Switch;
const stmts = @import("syntax/stmts.zig");
const records = @import("syntax/records.zig");
const Allocator = std.mem.Allocator;
const assert = std.debug.assert;

/// The dialects this build reads.
pub const Dialect = enum { rules, magic, svrf, klayout, netgen, lef, @"ihp-json", @"fp45-rules" };

pub fn dialectByName(name: []const u8) ?Dialect {
    return std.meta.stringToEnum(Dialect, name);
}

pub const ReadOptions = struct {
    /// Names Magic types after GDS layers (`layer_names` of `read`).
    layer_names: []const magic.GdsName = &.{},
    /// The Magic rc script's text; `readFile` finds it beside the tech file.
    rc: ?[]const u8 = null,
    /// Directories besides the deck's own that an SVRF `INCLUDE` may read.
    include_roots: []const []const u8 = &.{},
    /// Reads SVRF `INCLUDE`s; `readFile` makes one for the deck's directory.
    resolver: ?stmts.Resolver = null,
    /// KLayout: `-rd key=value`, the deck's `$key` globals for the run.
    rd: []const exec.Switch = &.{},
    /// KLayout: run every combination of the deck's switches (up to 64) and merge them.
    all_switches: bool = false,
    /// KLayout, Netgen: the deck is run, and its includes read, through this; `readFile`
    /// sets it. Without it these dialects are not read.
    io: ?std.Io = null,
    /// Source path for checks. Its directory also locates includes for KLayout and Netgen.
    path: []const u8 = "",
    /// SVRF that is TVF (run when `io` is set): what `tvf::get_tvf_arg` answers.
    tvf_arg: []const u8 = "",
    /// SVRF that is TVF: the global-variable table its TVF files share; `readFile` sets it.
    tvf_globals: ?*tvf.Globals = null,
};

/// The largest deck or rc file read, in bytes.
pub const input_bytes_max = 64 << 20;

/// Canonical rules from `source`; null when nothing could be read (a
/// `rules` text that is not such a document). What was not understood is
/// in `report`.
pub fn read(
    arena: Allocator,
    dialect: Dialect,
    source: []const u8,
    opts: ReadOptions,
    report: *ir.Report,
) Allocator.Error!?ir.Rules {
    assert(source.len <= input_bytes_max);
    return switch (dialect) {
        .rules => rules_json.parse(arena, source, report),
        .magic => try magic.read(
            arena,
            source,
            .{ .rc = opts.rc, .layer_names = opts.layer_names, .path = opts.path },
            report,
        ),
        .svrf => try readSvrf(arena, source, opts, null, report),
        .lef => try lef.read(arena, source, .{
            .layer_names = opts.layer_names,
            .path = opts.path,
        }, report),
        .@"ihp-json" => try ihp_json.readPath(arena, source, opts.path, report),
        .@"fp45-rules" => try fp45_rules.readPath(
            arena,
            source,
            opts.path,
            opts.layer_names,
            report,
        ),
        .klayout, .netgen => {
            const io = opts.io orelse {
                try report.add(.@"error", .unsupported, 0, "a {t} deck is run, so it is read " ++
                    "from a file (read_file)", .{dialect});
                return null;
            };
            if (dialect == .netgen) return try netgen.read(arena, io, source, opts.path, report);
            return try klayout_read.read(arena, io, source, opts.path, .{
                .rd = opts.rd,
                .all_switches = opts.all_switches,
                .include_roots = opts.include_roots,
            }, report);
        },
    };
}

/// SVRF, or TVF (`#!tvf`) run for the SVRF it writes when `opts.io` is set.
fn readSvrf(
    arena: Allocator,
    source: []const u8,
    opts: ReadOptions,
    includes: ?*const std.ArrayList(svrf.SourceFile),
    report: *ir.Report,
) Allocator.Error!ir.Rules {
    const svrf_opts: svrf.Options = .{
        .resolver = opts.resolver,
        .source_file = .{ .path = opts.path },
        .includes = includes,
    };
    const io = opts.io orelse return svrf.read(arena, source, svrf_opts, report);
    if (!tvf.isTvf(source)) return svrf.read(arena, source, svrf_opts, report);
    assert(source.len >= 5);
    return tvf.read(io, arena, source, opts.path, .{
        .arg = opts.tvf_arg,
        .include_roots = opts.include_roots,
        .globals = opts.tvf_globals,
        .svrf = svrf_opts,
    }, report);
}

pub const ReadFileError = Allocator.Error || std.Io.Dir.ReadFileAllocError;

/// `read` on a file. For Magic, the rc script beside it (`magic.rcPath`)
/// is read too when it exists and `opts.rc` is null. Fails when `path`
/// cannot be read; a missing rc is no error (the report says what was assumed).
pub fn readFile(
    io: std.Io,
    arena: Allocator,
    dialect: Dialect,
    path: []const u8,
    opts: ReadOptions,
    report: *ir.Report,
) ReadFileError!?ir.Rules {
    const source = try std.Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(input_bytes_max));
    var o = opts;
    if (dialect == .magic and o.rc == null) {
        const rc_path = try magic.rcPath(arena, path);
        o.rc = std.Io.Dir.cwd().readFileAlloc(
            io,
            rc_path,
            arena,
            .limited(input_bytes_max),
        ) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            else => null,
        };
    }
    var globals: tvf.Globals = .{};
    if (o.tvf_globals == null) o.tvf_globals = &globals;
    var origins: std.ArrayList(svrf.SourceFile) = .empty;
    const files: Includes = .{
        .origins = &origins,
        .io = io,
        .dir = std.fs.path.dirname(path) orelse ".",
        .roots = opts.include_roots,
        .tvf_arg = opts.tvf_arg,
        .tvf_globals = o.tvf_globals.?,
    };
    if (o.io == null) o.io = io;
    if (o.path.len == 0) o.path = path;
    if (dialect == .svrf and o.resolver == null) {
        o.resolver = .{ .ctx = &files, .read = Includes.read };
        return try readSvrf(arena, source, o, &origins, report);
    }
    assert(source.len <= input_bytes_max);
    return read(arena, dialect, source, o, report);
}

/// Whether `real`, a real path (symlinks resolved), is the directory `dir` or lies below it,
/// `dir` taken by its real path too. A directory that does not exist admits nothing.
fn under(arena: Allocator, io: std.Io, real: []const u8, dir: []const u8) Allocator.Error!bool {
    assert(std.fs.path.isAbsolute(real));
    const root = std.Io.Dir.cwd().realPathFileAlloc(io, dir, arena) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return false,
    };
    if (!std.mem.startsWith(u8, real, root)) return false;
    return real.len == root.len or root.len == 1 or real[root.len] == std.fs.path.sep;
}

/// SVRF `INCLUDE`s, read only under the deck's directory and `roots`.
/// A relative path is taken from the deck's directory.
const Includes = struct {
    origins: *std.ArrayList(svrf.SourceFile),
    io: std.Io,
    dir: []const u8,
    roots: []const []const u8,
    /// An included TVF file is run, in its own interpreter, sharing this table.
    tvf_arg: []const u8,
    tvf_globals: *tvf.Globals,

    fn read(
        ctx: *const anyopaque,
        arena: Allocator,
        path: []const u8,
        line: u32,
        report: *ir.Report,
    ) Allocator.Error!?[]const u8 {
        const f: *const Includes = @ptrCast(@alignCast(ctx));
        var want = path;
        if (std.mem.indexOfScalar(u8, path, '$') != null) {
            want = std.fs.path.basename(path);
            try report.add(.warning, .assumed, line, "INCLUDE {s}: environment variables are " ++
                "not read; looking for '{s}' beside the deck", .{ path, want });
        }
        const full = try std.fs.path.resolve(arena, &.{ f.dir, want });
        // The file by its real path, so a symlink in the deck's folder cannot lead out of it.
        const real = std.Io.Dir.cwd().realPathFileAlloc(f.io, full, arena) catch |e| {
            if (e == error.OutOfMemory) return error.OutOfMemory;
            try report.add(.@"error", .unsupported, line, "INCLUDE {s}: cannot read {s}: {t}", .{
                path, full, e,
            });
            return null;
        };
        var allowed = try under(arena, f.io, real, f.dir);
        for (f.roots) |r| allowed = allowed or try under(arena, f.io, real, r);
        if (!allowed) {
            try report.add(.@"error", .unsupported, line, "INCLUDE {s}: outside the deck's " ++
                "directory and the include roots, so not read", .{path});
            return null;
        }
        assert(full.len > 0);
        const limit: std.Io.Limit = .limited(input_bytes_max);
        const text = std.Io.Dir.cwd().readFileAlloc(f.io, real, arena, limit) catch |e| {
            if (e == error.OutOfMemory) return error.OutOfMemory;
            try report.add(.@"error", .unsupported, line, "INCLUDE {s}: cannot read {s}: {t}", .{
                path, full, e,
            });
            return null;
        };
        if (!tvf.isTvf(text)) {
            try f.origins.append(arena, .{ .path = full });
            return text;
        }
        const cap = try arena.create(exec.tvf.Capture);
        cap.* = try tvf.capture(f.io, arena, text, full, .{
            .arg = f.tvf_arg,
            .include_roots = f.roots,
            .globals = f.tvf_globals,
        }, report);
        try f.origins.append(arena, .{ .path = full, .capture = cap });
        return cap.svrf.items;
    }
};

/// A GDS layer-name table, `{"met1": [68, 20], ...}`, or a SpiceRack PDK
/// manifest holding one at `layout.layers`. A row that is not a name and two
/// whole numbers is an `unknown_construct` row and left out.
pub fn parseLayerNames(
    arena: Allocator,
    text: []const u8,
    report: *ir.Report,
) Allocator.Error![]const magic.GdsName {
    const root = std.json.parseFromSliceLeaky(
        std.json.Value,
        arena,
        text,
        .{},
    ) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            try report.add(
                .@"error",
                .unknown_construct,
                0,
                "layer names: not valid JSON: {t}",
                .{e},
            );
            return &.{};
        },
    };
    const manifest = if (root == .object) root.object.get("layout") else null;
    const nested = if (manifest) |m| (if (m == .object) m.object.get("layers") else null) else null;
    const table = nested orelse root;
    if (table != .object) {
        try report.add(
            .@"error",
            .unknown_construct,
            0,
            "layer names: an object of name: [layer, datatype]",
            .{},
        );
        return &.{};
    }
    var out: std.ArrayList(magic.GdsName) = .empty;
    for (table.object.keys(), table.object.values()) |k, v| {
        const pair = if (v == .array and v.array.items.len == 2) v.array.items else null;
        const ok = pair != null and pair.?[0] == .integer and pair.?[1] == .integer;
        if (!ok) {
            try report.add(
                .@"error",
                .unknown_construct,
                0,
                "layer names: '{s}' is not [layer, datatype]",
                .{k},
            );
            continue;
        }
        try out.append(
            arena,
            .{ .name = k, .layer = pair.?[0].integer, .datatype = pair.?[1].integer },
        );
    }
    assert(out.items.len <= table.object.count());
    return out.items;
}

/// The canonical vocabulary as JSON, for the Python builder (PLAN 4.6), made
/// from `schema` so it cannot drift: `{"ops": {op: {"inputs": [min, max or
/// null], "check", "positional": [key...], "required": [key...], "options": {key: type of
/// each key the op allows}}},
/// "words": {key: [word...]}, "stages": [...]}`.
pub fn writeVocabulary(w: *std.Io.Writer) std.Io.Writer.Error!void {
    const keys = std.enums.values(schema.Key);
    try w.writeAll("{\"ops\":{");
    for (std.enums.values(schema.Op), 0..) |op, i| {
        const in = schema.info(op);
        try w.print("{s}\"{t}\":{{\"inputs\":[{d},", .{ sep(i), op, in.inputs_min });
        if (in.inputs_max == schema.inputs_max_any) try w.writeAll("null") else try w.print(
            "{d}",
            .{in.inputs_max},
        );
        try w.print("],\"check\":{s},\"positional\":[", .{if (in.check) "true" else "false"});
        for (in.positional, 0..) |k, n| try w.print("{s}\"{t}\"", .{ sep(n), k });
        try w.writeAll("],\"required\":[");
        for (schema.required(op), 0..) |k, n| try w.print("{s}\"{t}\"", .{ sep(n), k });
        try w.writeAll("],\"options\":{");
        for (schema.allowed(op), 0..) |k, n| {
            try w.print("{s}\"{t}\":\"{t}\"", .{ sep(n), k, schema.keyType(op, k) });
        }
        try w.writeAll("}}");
    }
    try w.writeAll("},\"words\":{");
    var n: usize = 0;
    for (keys) |k| {
        const ws = schema.words(k);
        if (ws.len == 0) continue;
        try w.print("{s}\"{t}\":[", .{ sep(n), k });
        for (ws, 0..) |word, j| try w.print("{s}\"{s}\"", .{ sep(j), word });
        try w.writeByte(']');
        n += 1;
    }
    try w.writeAll("},\"stages\":[");
    for (std.enums.values(schema.Stage), 0..) |s, j| try w.print("{s}\"{t}\"", .{ sep(j), s });
    assert(n <= keys.len);
    try w.writeAll("]}\n");
}

fn sep(i: usize) []const u8 {
    return if (i == 0) "" else ",";
}

test {
    _ = decimal;
    _ = schema;
    _ = ir;
    _ = records;
    _ = rules_json;
    _ = magic;
    _ = stmts;
    _ = svrf;
    _ = tvf;
    _ = write;
    _ = caps;
    _ = klayout;
    _ = klayout_erc;
    _ = magic_write;
    _ = klayout_read;
    _ = netgen;
    _ = netgen_write;
    _ = lef;
    _ = lef_write;
    _ = ihp_json;
    _ = fp45_rules;
    _ = layermap;
}

test "sky130A.tech: met1.1 is 0.14 um, and every row has a line or a rule" {
    const home = std.testing.environ.getPosix("HOME") orelse return error.SkipZigTest;
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const path = try std.fs.path.join(
        arena,
        &.{ home, ".volare/sky130A/libs.tech/magic/sky130A.tech" },
    );
    var report: ir.Report = .init(arena);
    const rules = (readFile(
        std.testing.io,
        arena,
        .magic,
        path,
        .{},
        &report,
    ) catch |e| switch (e) {
        error.FileNotFound => return error.SkipZigTest,
        else => return e,
    }).?;
    const g = &rules.graph;
    const check = for (rules.checks.items) |c| {
        if (std.mem.eql(u8, c.id, "met1.1")) break c;
    } else return error.TestUnexpectedResult;
    try std.testing.expectEqual(schema.Op.width, g.opOf(check.expr));
    const v = g.opt(check.expr, .value).?.len;
    try std.testing.expect(v.um.eql(decimal.Decimal.parse("0.14").?));
    // Its operand `*m1,rm1` is a derived layer whose first type is metal1.
    const operand = g.str(g.opt(g.inputsOf(check.expr)[0], .what).?.name);
    try std.testing.expectEqualStrings("*m1,rm1", operand);
    const layer = for (rules.layers.items) |l| {
        if (l.name == g.opt(g.inputsOf(check.expr)[0], .what).?.name) break l;
    } else return error.TestUnexpectedResult;
    const first = g.inputsOf(layer.expr)[0];
    try std.testing.expectEqualStrings("metal1", g.str(g.opt(first, .what).?.name));
    try std.testing.expectEqualStrings("euclidean", g.str(g.opt(check.expr, .metric).?.name));
    for (report.entries.items) |e| try std.testing.expect(e.line > 0 or e.rule.len > 0);
}

test "FreePDK45 calibreDRC.rul: read with no error row; its SVRF rewrite reads back the same" {
    const home = std.testing.environ.getPosix("HOME") orelse return error.SkipZigTest;
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const path = try std.fs.path.join(
        arena,
        &.{ home, "pdks/FreePDK45/FreePDK45/ncsu_basekit/techfile/calibre/calibreDRC.rul" },
    );
    var report: ir.Report = .init(arena);
    const rules = (readFile(std.testing.io, arena, .svrf, path, .{}, &report) catch |e| switch (e) {
        error.FileNotFound => return error.SkipZigTest,
        else => return e,
    }).?;
    for (report.entries.items) |e| try std.testing.expect(e.severity != .@"error");
    try std.testing.expectEqual(@as(usize, 156), rules.checks.items.len);
    var text: std.Io.Writer.Allocating = .init(arena);
    try write.write(arena, .svrf, &rules, .{}, &text.writer, &report);
    const back = (try read(arena, .svrf, text.written(), .{}, &report)).?;
    var a: std.Io.Writer.Allocating = .init(arena);
    var b: std.Io.Writer.Allocating = .init(arena);
    for ([_]ir.Rules{ rules, back }) |r| for (r.checks.items) |*c| {
        c.file = "";
        c.line = 0;
    };
    try rules_json.write(&a.writer, &rules);
    try rules_json.write(&b.writer, &back);
    try std.testing.expectEqualStrings(a.written(), b.written());
}

test "FreePDK45 calibreLVS.rul: all lowered or reported; its LVS rewrite reads back the same" {
    const home = std.testing.environ.getPosix("HOME") orelse return error.SkipZigTest;
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const path = try std.fs.path.join(
        arena,
        &.{ home, "pdks/FreePDK45/FreePDK45/ncsu_basekit/techfile/calibre/calibreLVS.rul" },
    );
    var report: ir.Report = .init(arena);
    var rules = (readFile(std.testing.io, arena, .svrf, path, .{}, &report) catch |e| switch (e) {
        error.FileNotFound => return error.SkipZigTest,
        else => return e,
    }).?;
    for (report.entries.items) |e| {
        try std.testing.expect(e.severity != .@"error");
        try std.testing.expect(e.code != .deferred);
    }
    try std.testing.expectEqual(@as(usize, 8), rules.devices.items.len);
    try std.testing.expectEqual(@as(usize, 31), rules.connects.items.len);
    var text: std.Io.Writer.Allocating = .init(arena);
    const opts: write.Options = .{ .stages = &.{.lvs} };
    try write.write(arena, .svrf, &rules, opts, &text.writer, &report);
    var back = (try read(arena, .svrf, text.written(), .{}, &report)).?;
    for ([_]*ir.Rules{ &rules, &back }) |r| {
        for (r.connects.items) |*c| c.line = 0;
        for (r.compare.items) |*c| c.line = 0;
    }
    var a: std.Io.Writer.Allocating = .init(arena);
    var b: std.Io.Writer.Allocating = .init(arena);
    try rules_json.write(&a.writer, &rules);
    try rules_json.write(&b.writer, &back);
    try std.testing.expectEqualStrings(a.written(), b.written());
}

fn expectFileSource(
    dialect: Dialect,
    relative: []const u8,
    opts: ReadOptions,
    id: []const u8,
    line: u32,
) !void {
    const home = std.testing.environ.getPosix("HOME") orelse return error.SkipZigTest;
    var state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    const path = try std.fs.path.join(arena, &.{ home, relative });
    var report: ir.Report = .init(arena);
    const rules = (readFile(std.testing.io, arena, dialect, path, opts, &report) catch |e|
        switch (e) {
            error.FileNotFound => return error.SkipZigTest,
            else => return e,
        }) orelse return error.TestUnexpectedResult;
    for (rules.checks.items) |c| if (std.mem.eql(u8, c.id, id)) {
        try std.testing.expectEqualStrings(path, c.file);
        return std.testing.expectEqual(line, c.line);
    };
    return error.TestUnexpectedResult;
}

test "an INCLUDE through a symlink out of the deck's folder is refused, one inside is read" {
    std.Io.Dir.cwd().access(std.testing.io, "/etc/hostname", .{}) catch return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    try tmp.dir.writeFile(io, .{ .sub_path = "inner.svrf", .data = "LAYER M1 1\n" });
    try tmp.dir.symLink(io, "/etc/hostname", "outer.svrf", .{});
    try tmp.dir.symLink(io, "inner.svrf", "alias.svrf", .{});
    try tmp.dir.writeFile(io, .{
        .sub_path = "deck.svrf",
        .data = "INCLUDE outer.svrf\nINCLUDE alias.svrf\n",
    });
    const dir = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const path = try std.fs.path.join(arena, &.{ dir, "deck.svrf" });
    var report: ir.Report = .init(arena);
    _ = try readFile(io, arena, .svrf, path, .{}, &report);
    var refused: usize = 0;
    var other: usize = 0;
    for (report.entries.items) |e| {
        if (std.mem.indexOf(u8, e.message, "INCLUDE outer.svrf: outside the deck's") != null) {
            refused += 1;
        } else if (std.mem.indexOf(u8, e.message, "INCLUDE") != null) other += 1;
    }
    try std.testing.expectEqual(@as(usize, 1), refused);
    try std.testing.expectEqual(@as(usize, 0), other);
}

test "Magic check source is the DRC statement" {
    const deck = ".volare/sky130A/libs.tech/magic/sky130A.tech";
    try expectFileSource(.magic, deck, .{}, "met1.1", 4424);
}

test "KLayout check source is the output call" {
    try expectFileSource(.klayout, ".volare/sky130A/libs.tech/klayout/drc/sky130A_mr.drc", .{
        .rd = &.{.{ .key = "beol", .value = "1" }},
    }, "m1.1", 434);
}

test "SVRF check source is the block name" {
    const deck = "pdks/FreePDK45/FreePDK45/ncsu_basekit/techfile/calibre/calibreDRC.rul";
    try expectFileSource(.svrf, deck, .{}, "Well.1", 56);
}

test "LEF check source is the defining statement" {
    const deck = ".volare/sky130A/libs.ref/sky130_fd_sc_hd/techlef/sky130_fd_sc_hd__nom.tlef";
    try expectFileSource(.lef, deck, .{}, "met1.width", 103);
}

test "IHP check source is the JSON entry" {
    const deck = "pdks/IHP-Open-PDK/ihp-sg13g2/libs.tech/klayout/tech/drc/" ++
        "rule_decks/sg13g2_tech_default.json";
    try expectFileSource(.@"ihp-json", deck, .{}, "M1_a", 201);
}

test "FreePDK45 check source is the table row" {
    const deck = "pdks/FreePDK45/FreePDK45/ncsu_basekit/techfile/rules.txt";
    try expectFileSource(.@"fp45-rules", deck, .{}, "Well.2", 4);
}

/// No row of `report` is an `unknown_construct`: every deck call is either read or says
/// in an `unsupported` row what has no canonical form.
fn expectNoUnknown(report: *const ir.Report) !void {
    for (report.entries.items) |e| try std.testing.expect(e.code != .unknown_construct);
}

fn expectKlayoutDeck(relative: []const u8, checks: usize, connects: usize, devices: usize) !void {
    const home = std.testing.environ.getPosix("HOME") orelse return error.SkipZigTest;
    var state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    const path = try std.fs.path.join(arena, &.{ home, relative });
    var report: ir.Report = .init(arena);
    const rules = (readFile(std.testing.io, arena, .klayout, path, .{}, &report) catch |e|
        switch (e) {
            error.FileNotFound => return error.SkipZigTest,
            else => return e,
        }) orelse return error.TestUnexpectedResult;
    try std.testing.expect(rules.checks.items.len >= checks);
    try std.testing.expect(rules.connects.items.len >= connects);
    try std.testing.expect(rules.devices.items.len >= devices);
    try expectNoUnknown(&report);
}

test "IHP sg13g2 DRC deck reads whole: 543 checks, no unknown_construct row" {
    try expectKlayoutDeck("pdks/IHP-Open-PDK/ihp-sg13g2/libs.tech/klayout/tech/drc/" ++
        "ihp-sg13g2.drc", 543, 25, 0);
}

test "IHP sg13g2 LVS deck reads whole: 121 connects, 19 devices, no unknown_construct row" {
    try expectKlayoutDeck(
        "pdks/IHP-Open-PDK/ihp-sg13g2/libs.tech/klayout/tech/lvs/sg13g2.lvs",
        0,
        121,
        19,
    );
}

test "gf180mcuD LVS deck reads whole: 102 connects, 92 devices, no unknown_construct row" {
    try expectKlayoutDeck(".volare/gf180mcuD/libs.tech/klayout/lvs/gf180mcu.lvs", 0, 102, 92);
}

// gf180mcu's DRC is `main.drc`, the tables `run_drc.py` joins (flat, front and back end,
// connectivity and off-grid on, 5LM, MIM option B) and `tail.drc`, read as one deck.
test "gf180mcuD DRC deck reads whole: 574 checks, no unknown_construct row" {
    const home = std.testing.environ.getPosix("HOME") orelse return error.SkipZigTest;
    const io = std.testing.io;
    var state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    const tables = try std.fs.path.join(arena, &.{
        home, ".volare/gf180mcuD/libs.tech/klayout/drc/rule_decks",
    });
    var dir = std.Io.Dir.cwd().openDir(io, tables, .{ .iterate = true }) catch
        return error.SkipZigTest;
    defer dir.close(io);
    var names: std.ArrayList([]const u8) = .empty;
    var it = dir.iterate();
    const skip = [_][]const u8{ "antenna", "density", "main", "layers_def", "tail" };
    next: while (try it.next(io)) |e| {
        if (!std.mem.endsWith(u8, e.name, ".drc")) continue;
        for (skip) |s| if (std.mem.indexOf(u8, e.name, s) != null) continue :next;
        try names.append(arena, try arena.dupe(u8, e.name));
    }
    std.mem.sort([]const u8, names.items, {}, struct {
        fn less(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.less);
    var source: std.Io.Writer.Allocating = .init(arena);
    try source.writer.writeAll("# %include main.drc\n");
    for (names.items) |n| try source.writer.print("# %include {s}\n", .{n});
    try source.writer.writeAll("# %include tail.drc\n");
    const rd = [_]exec.Switch{
        .{ .key = "feol", .value = "true" },       .{ .key = "beol", .value = "true" },
        .{ .key = "conn_drc", .value = "true" },   .{ .key = "offgrid", .value = "true" },
        .{ .key = "run_mode", .value = "flat" },   .{ .key = "metal_top", .value = "11K" },
        .{ .key = "metal_level", .value = "5LM" }, .{ .key = "mim_option", .value = "B" },
    };
    var report: ir.Report = .init(arena);
    const main = try std.fs.path.join(arena, &.{ tables, "main.drc" });
    const rules = (try read(arena, .klayout, source.written(), .{
        .io = io,
        .path = main,
        .rd = &rd,
    }, &report)).?;
    try std.testing.expect(rules.checks.items.len >= 574);
    try expectNoUnknown(&report);
}
