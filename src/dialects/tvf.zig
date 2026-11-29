//! Calibre compile-time TVF in front of the SVRF reader: a `#!tvf` file runs in the
//! sandboxed Tcl host (`exec.captureTvf`), and the SVRF it writes is read as SVRF. Every
//! report row about that SVRF points at the TVF file and line that wrote the statement.
//! Cites: docs/dev/PLAN.md 5.1 (TVF), docs/verification.md 10 (equal to Calibre's own
//! expansion on LayoutRack's decks).
//!
//! Contents:
//! - `pub const Options = struct`, `pub const Globals`, `pub const isTvf`
//! - `pub fn expand(io, arena, source, path, opts, report) Allocator.Error![]const u8`
//! - `pub fn read(io, arena, source, path, opts, report) Allocator.Error!ir.Rules`

const std = @import("std");
const exec = @import("exec");
const ir = @import("../core/ir.zig");
const schema = @import("../core/schema.zig");
const svrf = @import("svrf.zig");
const Allocator = std.mem.Allocator;
const assert = std.debug.assert;

pub const Options = struct {
    /// What `tvf::get_tvf_arg` answers (Calibre's `-tvfarg`).
    arg: []const u8 = "",
    /// Directories besides the file's own that Tcl `source` may read.
    include_roots: []const []const u8 = &.{},
    /// The global-variable table shared by the TVF files of one deck load; null: this
    /// file's own.
    globals: ?*Globals = null,
    /// How `read` reads the SVRF the file writes.
    svrf: svrf.Options = .{},
};

/// The `tvf::*_global_variable` table; its strings are owned by the arena given to
/// `expand`, so it is never freed on its own.
pub const Globals = exec.tvf.Globals;

/// Whether a file's text is compile-time TVF (its first line is `#!tvf`).
pub const isTvf = exec.tvf.isTvf;

/// The SVRF the TVF file `source` (at `path`) writes. The capture's own rows (a Tcl error,
/// an unknown or runtime-only `tvf::` command, an assumed answer) go to `report`.
pub fn expand(
    io: std.Io,
    arena: Allocator,
    source: []const u8,
    path: []const u8,
    opts: Options,
    report: *ir.Report,
) Allocator.Error![]const u8 {
    const cap = try capture(io, arena, source, path, opts, report);
    return cap.svrf.items;
}

/// The canonical rules of a TVF file: `expand`, then `svrf.read` on the result, with the
/// reader's rows moved from lines of the SVRF to the TVF lines that wrote them.
pub fn read(
    io: std.Io,
    arena: Allocator,
    source: []const u8,
    path: []const u8,
    opts: Options,
    report: *ir.Report,
) Allocator.Error!ir.Rules {
    var own: Globals = .{};
    var o = opts;
    if (o.globals == null) o.globals = &own;
    const cap = try capture(io, arena, source, path, o, report);
    const first = report.entries.items.len;
    var svrf_opts = opts.svrf;
    svrf_opts.source_file = .{ .path = path, .capture = &cap };
    const rules = try svrf.read(arena, cap.svrf.items, svrf_opts, report);
    assert(report.entries.items.len >= first);
    for (report.entries.items[first..]) |*e| {
        const at = cap.origin(e.line) orelse continue;
        e.line = at.line;
        if (at.file != 0) e.message = try arena.print("{s}: {s}", .{
            cap.str(cap.trace.files.items[at.file]), e.message,
        });
    }
    report.sortByLine();
    return rules;
}

// ---- private ----

/// The capture, its rows added to `report`. Its memory is the arena's.
pub fn capture(
    io: std.Io,
    arena: Allocator,
    source: []const u8,
    path: []const u8,
    opts: Options,
    report: *ir.Report,
) Allocator.Error!exec.tvf.Capture {
    const cap = try exec.captureTvf(arena, io, source, path, .{
        .arg = opts.arg,
        .include_roots = opts.include_roots,
        .globals = opts.globals,
    });
    for (cap.rows.items) |r| {
        const sev: schema.Severity, const code: schema.Code = switch (r.code) {
            .unknown_construct => .{ .@"error", .unknown_construct },
            .unsupported => .{ .@"error", .unsupported },
            .assumed => .{ .warning, .assumed },
            .@"error" => .{ .@"error", .unknown_construct },
            .budget, .memory, .denied, .not_found => .{ .@"error", .unsupported },
        };
        const msg = cap.str(r.msg);
        if (r.file == 0) {
            try report.add(sev, code, r.line, "TVF: {s}", .{msg});
        } else {
            const file = cap.str(cap.trace.files.items[r.file]);
            try report.add(sev, code, r.line, "TVF {s}: {s}", .{ file, msg });
        }
    }
    assert(cap.trace.files.items.len >= 1);
    return cap;
}

test "a TVF file reads as the SVRF it writes, rows at its own lines" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const deck =
        \\#!tvf
        \\set w 0.14
        \\tvf::LAYER met1 31
        \\
        \\tvf::RULECHECK met1.W { tvf::OUTLAYER INT met1 < $w }
        \\tvf::NOPE
        \\
    ;
    var report: ir.Report = .init(arena);
    const text = try expand(std.testing.io, arena, deck, "t.tvf", .{}, &report);
    try std.testing.expectEqualStrings("LAYER met1 31\nmet1.W {\n    INT met1 < 0.14\n}\n", text);
    try std.testing.expectEqual(schema.Code.unknown_construct, report.entries.items[0].code);
    try std.testing.expectEqual(6, report.entries.items[0].line);

    // A statement the SVRF reader does not know, written on line 3 of the TVF file.
    const odd = "#!tvf\ntvf::LAYER met1 31\ntvf::output_to_svrf \"NOSUCHSTATEMENT met1\"\n";
    var r2: ir.Report = .init(arena);
    _ = try read(std.testing.io, arena, odd, "t.tvf", .{}, &r2);
    var at_3 = false;
    for (r2.entries.items) |e| {
        try std.testing.expect(e.line <= 3);
        at_3 = at_3 or (e.line == 3 and e.severity == .@"error");
    }
    try std.testing.expect(at_3);
}
