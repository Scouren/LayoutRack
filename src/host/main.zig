//! The `layoutrack` command: arguments and a deck file → canonical rules as
//! JSON (`read`), a rule-value table (`table`) or the deck in another dialect
//! (`translate`) on standard output, the
//! report on standard error, an exit status.
//!
//! Exit status: 0 the report has no error, 1 it has one, 2 the command line
//! is wrong or a file could not be read. Cites: docs/dev/PLAN.md 5.4.
//!
//! Contents:
//! - `pub fn main(init: std.process.Init) !void`

const std = @import("std");
const lr = @import("layoutrack");
const assert = std.debug.assert;
const Writer = std.Io.Writer;

const usage =
    \\usage:
    \\  layoutrack read  --from <dialect> <file> [--layer-names FILE.json]
    \\        The deck as canonical rules, JSON (the `rules` dialect).
    \\  layoutrack table --from <dialect> <file> [--layer-names FILE.json]
    \\        {"<rule id>": value, ...}: lengths in nm, areas in nm², where exact.
    \\  layoutrack translate --from <dialect> --to <dialect> <file> [-o OUT]
    \\        [--layer-names FILE.json] [--stages STAGE] [--switch NAME=VALUE]...
    \\        The deck in another dialect (klayout, magic, svrf, rules); --switch sets the
    \\        written default of a switch (drc_variant=full). The report has
    \\        both the read and the write.
    \\        --to magic needs --base TECH: the tech file whose drc section is
    \\        replaced (every other section is kept); --rc-out FILE writes the rc
    \\        lines the rules need (drc euclidean on|off).
    \\  layoutrack write --to <dialect> <rules.json> [-o OUT] [--format lyp|map]
    \\        translate --from rules. --to lef writes a technology LEF; --to layermap the
    \\        drawn layers as a KLayout .lyp (--format lyp, the default) or a GDS map.
    \\  layoutrack expand-tvf <file> [--tvfarg S]
    \\        The SVRF a Calibre TVF file (first line #!tvf) writes, run in a sandbox.
    \\        --tvfarg sets what tvf::get_tvf_arg answers (also for read --from svrf).
    \\
    \\KLayout decks (--from klayout, .drc or .lydrc) run in a sandbox: --rd NAME=VALUE
    \\sets the deck's $NAME (KLayout's -rd), --all-switches runs every combination
    \\of the switches the deck compares (up to 64) and merges them. Netgen setups
    \\(--from netgen) give compare settings.
    \\
    \\Dialects read: magic, svrf, klayout, netgen, lef, ihp-json, fp45-rules, rules. Written:
    \\klayout, magic, svrf, lef, layermap, rules. An SVRF deck's INCLUDEs are read from its
    \\own directory only. A Magic tech file is read with the rc script
    \\beside it (<stem>.magicrc) when there is one. --layer-names names Magic
    \\types after GDS layers, and gives LEF and rules.txt layers their GDS numbers:
    \\{"met1": [68, 20], ...} or a SpiceRack PDK manifest (its layout.layers).
    \\The report goes to standard error. Exit status 1 when it has an error.
    \\
;

const Args = struct {
    from: ?[]const u8 = null,
    file: ?[]const u8 = null,
    layer_names: ?[]const u8 = null,
    to: ?[]const u8 = null,
    out: ?[]const u8 = null,
    base: ?[]const u8 = null,
    rc_out: ?[]const u8 = null,
    switches: [switches_max]lr.write.SwitchValue = undefined,
    switches_len: u8 = 0,
    rd: [switches_max]lr.RdSwitch = undefined,
    rd_len: u8 = 0,
    all_switches: bool = false,
    stage: ?lr.schema.Stage = null,
    tvfarg: []const u8 = "",
    format: ?[]const u8 = null,
};

/// The most `--switch` options one command takes.
const switches_max = 16;

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const io = init.io;
    const argv = try init.minimal.args.toSlice(arena);
    if (argv.len < 2) die(io, "{s}", .{usage});
    assert(argv.len >= 2);
    const cmd = argv[1];
    if (std.mem.eql(u8, cmd, "expand-tvf")) return expandTvf(io, arena, parseArgs(io, argv[2..]));
    const table = std.mem.eql(u8, cmd, "table");
    const write_cmd = std.mem.eql(u8, cmd, "write");
    const translate = write_cmd or std.mem.eql(u8, cmd, "translate");
    if (!table and !translate and !std.mem.eql(u8, cmd, "read")) die(
        io,
        "unknown command '{s}'\n{s}",
        .{ cmd, usage },
    );
    const args = parseArgs(io, argv[2..]);
    const from = args.from orelse if (write_cmd) "rules" else die(io, "--from is required\n{s}", .{
        usage,
    });
    const dialect = lr.dialectByName(from) orelse die(
        io,
        "unknown dialect '{s}': magic, svrf, klayout, netgen, lef, ihp-json, fp45-rules, " ++
            "rules\n",
        .{from},
    );
    const path = args.file orelse die(io, "a deck file is required\n{s}", .{usage});

    var report: lr.ir.Report = .init(arena);
    var opts: lr.ReadOptions = .{
        .rd = args.rd[0..args.rd_len],
        .all_switches = args.all_switches,
    };
    opts.tvf_arg = args.tvfarg;
    if (args.layer_names) |p| {
        const text = std.Io.Dir.cwd().readFileAlloc(
            io,
            p,
            arena,
            .limited(lr.input_bytes_max),
        ) catch |e|
            die(io, "cannot read {s}: {t}\n", .{ p, e });
        opts.layer_names = try lr.parseLayerNames(arena, text, &report);
    }
    const rules = lr.readFile(io, arena, dialect, path, opts, &report) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => die(io, "cannot read {s}: {t}\n", .{ path, e }),
    };

    var out_buf: [64 * 1024]u8 = undefined;
    var out_file = std.Io.File.stdout().writer(io, &out_buf);
    const out = &out_file.interface;
    if (translate) {
        try writeDeck(io, arena, &args, if (rules) |*r| r else null, &report);
    } else if (rules) |*r| {
        if (table) try lr.rules_json.writeTable(out, r) else try lr.rules_json.write(out, r);
    }
    try out.flush();
    var err_buf: [8 * 1024]u8 = undefined;
    var err_file = std.Io.File.stderr().writer(io, &err_buf);
    try report.print(&err_file.interface);
    try err_file.interface.flush();
    if (report.hasErrors()) std.process.exit(1);
}

// ---- private ----

/// Standard error, then exit status 2: the command line is wrong.
fn die(io: std.Io, comptime fmt: []const u8, args: anytype) noreturn {
    var buf: [2048]u8 = undefined;
    var fw = std.Io.File.stderr().writer(io, &buf);
    // tidy: allow(swallowed-error) standard error itself failed: there is no other place to say so
    fw.interface.print(fmt, args) catch {};
    // tidy: allow(swallowed-error) as the line above
    fw.interface.flush() catch {};
    std.process.exit(2);
}

/// `expand-tvf`: the SVRF a TVF file writes on standard output, the report on standard error.
fn expandTvf(io: std.Io, arena: std.mem.Allocator, args: Args) !void {
    const path = args.file orelse die(io, "a TVF file is required\n{s}", .{usage});
    const limit: std.Io.Limit = .limited(lr.input_bytes_max);
    const source = std.Io.Dir.cwd().readFileAlloc(io, path, arena, limit) catch |e|
        die(io, "cannot read {s}: {t}\n", .{ path, e });
    var report: lr.ir.Report = .init(arena);
    const text = try lr.tvf.expand(io, arena, source, path, .{ .arg = args.tvfarg }, &report);
    assert(path.len > 0);
    var buf: [64 * 1024]u8 = undefined;
    var out = std.Io.File.stdout().writer(io, &buf);
    try out.interface.writeAll(text);
    try out.interface.flush();
    var err_buf: [8 * 1024]u8 = undefined;
    var err = std.Io.File.stderr().writer(io, &err_buf);
    try report.print(&err.interface);
    try err.interface.flush();
    if (report.hasErrors()) std.process.exit(1);
}

/// `translate`: the deck in `--to` to `-o` (standard output without it).
fn writeDeck(
    io: std.Io,
    arena: std.mem.Allocator,
    args: *const Args,
    rules: ?*const lr.ir.Rules,
    report: *lr.ir.Report,
) !void {
    const to = args.to orelse die(io, "translate needs --to\n{s}", .{usage});
    const target = lr.write.targetByName(to) orelse
        die(io, "cannot write '{s}': klayout, magic, svrf, lef, layermap, rules\n", .{to});
    const r = rules orelse return;
    var text: Writer.Allocating = .init(arena);
    var rc: Writer.Allocating = .init(arena);
    var opts: lr.write.Options = .{
        .switches = args.switches[0..args.switches_len],
        .rc = &rc.writer,
        .stages = if (args.stage) |*s| @as(*const [1]lr.schema.Stage, s) else null,
    };
    if (args.format) |f| opts.format = std.meta.stringToEnum(lr.layermap.Format, f) orelse
        die(io, "--format is lyp or map\n", .{});
    if (args.base) |p| opts.base = std.Io.Dir.cwd().readFileAlloc(
        io,
        p,
        arena,
        .limited(lr.input_bytes_max),
    ) catch |e| die(io, "cannot read {s}: {t}\n", .{ p, e });
    try lr.write.write(arena, target, r, opts, &text.writer, report);
    assert(text.written().len > 0 or report.hasErrors());
    if (args.rc_out) |p| {
        std.Io.Dir.cwd().writeFile(io, .{ .sub_path = p, .data = rc.written() }) catch |e|
            die(io, "cannot write {s}: {t}\n", .{ p, e });
    }
    if (args.out) |p| {
        std.Io.Dir.cwd().writeFile(io, .{ .sub_path = p, .data = text.written() }) catch |e|
            die(io, "cannot write {s}: {t}\n", .{ p, e });
        return;
    }
    var buf: [64 * 1024]u8 = undefined;
    var f = std.Io.File.stdout().writer(io, &buf);
    try f.interface.writeAll(text.written());
    try f.interface.flush();
}

fn parseArgs(io: std.Io, argv: []const [:0]const u8) Args {
    var args: Args = .{};
    var i: usize = 0;
    while (i < argv.len) : (i += 1) {
        const a = argv[i];
        const value: ?[]const u8 = if (i + 1 < argv.len) argv[i + 1] else null;
        if (std.mem.eql(u8, a, "--from") and value != null) {
            args.from = value;
        } else if (std.mem.eql(u8, a, "--layer-names") and value != null) {
            args.layer_names = value;
        } else if (std.mem.eql(u8, a, "--to") and value != null) {
            args.to = value;
        } else if (std.mem.eql(u8, a, "-o") and value != null) {
            args.out = value;
        } else if (std.mem.eql(u8, a, "--base") and value != null) {
            args.base = value;
        } else if (std.mem.eql(u8, a, "--rc-out") and value != null) {
            args.rc_out = value;
        } else if (std.mem.eql(u8, a, "--stages") and value != null) {
            args.stage = std.meta.stringToEnum(lr.schema.Stage, value.?) orelse
                die(io, "unknown stage '{s}'\n", .{value.?});
        } else if (std.mem.eql(u8, a, "--switch") and value != null) {
            const eq = std.mem.indexOfScalar(u8, value.?, '=') orelse
                die(io, "--switch takes NAME=VALUE\n", .{});
            const full = args.switches_len == switches_max;
            if (full) die(io, "at most {d} --switch\n", .{switches_max});
            const sw: lr.write.SwitchValue = .{
                .name = value.?[0..eq],
                .value = value.?[eq + 1 ..],
            };
            args.switches[args.switches_len] = sw;
            args.switches_len += 1;
        } else if (std.mem.eql(u8, a, "--rd") and value != null) {
            const eq = std.mem.indexOfScalar(u8, value.?, '=') orelse
                die(io, "--rd takes NAME=VALUE\n", .{});
            if (args.rd_len == switches_max) die(io, "at most {d} --rd\n", .{switches_max});
            args.rd[args.rd_len] = .{ .key = value.?[0..eq], .value = value.?[eq + 1 ..] };
            args.rd_len += 1;
        } else if (std.mem.eql(u8, a, "--format") and value != null) {
            args.format = value;
        } else if (std.mem.eql(u8, a, "--tvfarg") and value != null) {
            args.tvfarg = value.?;
        } else if (std.mem.eql(u8, a, "--all-switches")) {
            args.all_switches = true;
            continue;
        } else if (a.len > 1 and a[0] == '-') {
            die(io, "unknown option '{s}'\n{s}", .{ a, usage });
        } else {
            if (args.file != null) die(io, "one deck file only\n{s}", .{usage});
            args.file = a;
            continue;
        }
        i += 1; // the option's value
    }
    assert(i >= argv.len);
    return args;
}
