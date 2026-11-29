//! `lrtrace`: command line → one deck run → its trace as TSV on stdout.
//! Cites: docs/dev/PLAN.md 5.4 (exit status: 0 clean, 1 the trace has an error row, 2 bad
//! command line).
//!
//!     lrtrace ruby|tcl <deck> [--rd key=value]... [--include dir]... [--budget n]
//!             [--memory bytes] [--time-ms n] [--blackbox 0|1] [--cell name]...
//!             [--cells-regexp are] [--symbolic-cell name]
//!
//! Contents:
//! - `pub fn main(init: std.process.Init) !u8`

const std = @import("std");
const exec = @import("exec");

const usage =
    \\usage: lrtrace ruby|tcl <deck> [--rd key=value]... [--include dir]... [--budget n]
    \\               [--memory bytes] [--time-ms n] [--blackbox 0|1] [--cell name]...
    \\               [--cells-regexp are] [--symbolic-cell name]
    \\
;

const Command = struct {
    language: enum { ruby, tcl },
    deck: []const u8,
    opts: exec.Options,
};

pub fn main(init: std.process.Init) !u8 {
    const arena = init.arena.allocator();
    const io = init.io;
    const argv = try init.minimal.args.toSlice(arena);
    std.debug.assert(argv.len >= 1);
    const cmd = parse(arena, argv[1..]) catch |err| {
        std.debug.print("lrtrace: {t}\n{s}", .{ err, usage });
        return 2;
    };
    const limit: std.Io.Limit = .limited(64 << 20);
    const deck = std.Io.Dir.cwd().readFileAlloc(io, cmd.deck, arena, limit) catch |err| {
        std.debug.print("lrtrace: cannot read {s}: {t}\n", .{ cmd.deck, err });
        return 2;
    };
    var trace = switch (cmd.language) {
        .ruby => try exec.traceRuby(init.gpa, io, deck, cmd.deck, cmd.opts),
        .tcl => try exec.traceTcl(init.gpa, io, deck, cmd.deck, cmd.opts),
    };
    defer trace.deinit(init.gpa);
    var buf: [64 << 10]u8 = undefined;
    var out = std.Io.File.stdout().writer(io, &buf);
    try exec.writeTsv(&trace, &out.interface);
    try out.interface.flush();
    std.debug.assert(trace.files.items.len >= 1);
    return if (trace.errors.items.len == 0) 0 else 1;
}

// ---- private ----

fn parse(arena: std.mem.Allocator, args: []const [:0]const u8) !Command {
    if (args.len < 2) return error.MissingDeck;
    var cmd: Command = .{
        .language = std.meta.stringToEnum(@FieldType(Command, "language"), args[0]) orelse
            return error.UnknownLanguage,
        .deck = args[1],
        .opts = .{},
    };
    var rd: std.ArrayList(exec.Switch) = .empty;
    var roots: std.ArrayList([]const u8) = .empty;
    var cells: std.ArrayList([]const u8) = .empty;
    var i: usize = 2;
    while (i < args.len) : (i += 2) {
        if (i + 1 >= args.len) return error.MissingValue;
        const flag = args[i];
        const value = args[i + 1];
        if (eql(flag, "--rd")) {
            const eq = std.mem.indexOfScalar(u8, value, '=') orelse return error.BadSwitch;
            try rd.append(arena, .{ .key = value[0..eq], .value = value[eq + 1 ..] });
        } else if (eql(flag, "--include")) {
            try roots.append(arena, value);
        } else if (eql(flag, "--cell")) {
            try cells.append(arena, value);
        } else if (eql(flag, "--budget")) {
            cmd.opts.budget = try std.fmt.parseInt(u64, value, 10);
        } else if (eql(flag, "--memory")) {
            cmd.opts.memory_bytes = try std.fmt.parseInt(usize, value, 10);
        } else if (eql(flag, "--time-ms")) {
            cmd.opts.time_ms = try std.fmt.parseInt(u64, value, 10);
        } else if (eql(flag, "--blackbox")) {
            cmd.opts.blackbox = !eql(value, "0");
        } else if (eql(flag, "--cells-regexp")) {
            cmd.opts.cells_regexp = value;
        } else if (eql(flag, "--symbolic-cell")) {
            cmd.opts.symbolic_cell = value;
        } else return error.UnknownOption;
    }
    std.debug.assert(i == args.len); // flags come in pairs
    cmd.opts.rd = rd.items;
    cmd.opts.include_roots = roots.items;
    cmd.opts.cells = cells.items;
    return cmd;
}

fn eql(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}
