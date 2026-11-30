//! Calibre SVRF rule decks ↔ canonical rules.
//!
//! The dialect table, LayoutRack's own specification of what each SVRF
//! construct means. Defaults are what Calibre 2026.1 did on LayoutRack's
//! fixtures (docs/verification.md sections 1 and 8):
//!
//! | SVRF | canonical |
//! |---|---|
//! | `LAYER n 3` | layer `n` = `gds_any(3)` (every datatype) |
//! | `LAYER MAP 68 DATATYPE 20 1000`, `LAYER m 1000` | layer `m` = `gds(68, 20)` |
//! | `x = a AND b`, `OR`, `NOT`, `XOR` | `and`, `or`, `not`, `xor` |
//! | `SIZE a BY d` / `UNDEROVER` / `OVERUNDER` | `size(d, d, square)` / `open(d)` / `close(d)` |
//! | `[NOT] INTERACT`, `INSIDE`, `OUTSIDE`, `ENCLOSE` | `interacting`, `inside`, `outside`, |
//! | | `covering`; `NOT` sets `negate` |
//! | `COINCIDENT EDGE a b`, `LENGTH e < v` | `coincident`, `edge_filter(cmp)` |
//! | `LENGTH a >= 0` | `edges(a)` |
//! | `AREA a < v`, `HOLES a`, `EXTENT`, `COPY a` | `with_area`, `holes`, `extent`, `a` |
//! | `INTERNAL a < v` | `width(a)` |
//! | `EXTERNAL a [b] < v` | `space(a [, b])`, `scope` both (`NOTCH` intra, `SPACE` inter) |
//! | `ENCLOSURE a b < v` | `enclose(a, b)`: b encloses a |
//! | `RECTANGLE ENCLOSURE a b GOOD 0 d 0 d` | `enclose(a, b, d, directional)` |
//! | `OFFGRID a g g` | `off_grid(a, g dbu)` |
//! | `name { @msg ... op }` | one `Check` per standalone op, id `name`, message the `@` lines |
//! | `CONNECT a b [BY c]` | `connect(a, b, c)` |
//! | `CONNECT a` | `connect(a, a)`, written as `CONNECT a` in an LVS deck |
//! | `#IFDEF n [v]` / `#IFNDEF` / `#ELSE` | switch `n`, values `undefined`, `defined`, each `v` |
//! | a statement under them | its `condition` |
//!
//! Check options the reader always fills (Calibre's measured defaults):
//! `metric` euclidean (`SQUARE` square, `OPPOSITE` projection), `cmp` as
//! written (`<` lt, `<=` le), `angled` normal, `shielded` false (`EXCLUDE
//! SHIELDED 3` or `4` true), `corner_touch` ignored (`SINGULAR` measured),
//! `acute` ignored (`ABUT` with angles under 90 measured); for `ENCLOSURE`
//! `zero_enclosure` ignored (`ABUT` including 0: flagged) and `outside`
//! ignored (`OUTSIDE ALSO` flagged); for a two-layer `EXTERNAL` an `ABUT`
//! including 0 sets `touching_illegal`.
//!
//! Lengths are µm as written. `PRECISION p` gives `dbu_nm = 1000 / p`
//! (default 1000); under `LAYOUT USE DATABASE PRECISION YES` a grid in
//! database units (`OFFGRID`) is a `dbu` term, since the layout decides it.
//!
//! Contents:
//! - `pub const Options = struct`
//! - `pub fn read(arena: Allocator, source: []const u8, opts: Options,
//!   report: *ir.Report) Allocator.Error!ir.Rules`

const std = @import("std");
const ir = @import("../core/ir.zig");
const schema = @import("../core/schema.zig");
const decimal = @import("../core/decimal.zig");
const stmts = @import("../syntax/stmts.zig");
const Allocator = std.mem.Allocator;
const assert = std.debug.assert;
const Decimal = decimal.Decimal;
const Length = decimal.Length;
const NodeId = ir.NodeId;
const Opt = ir.Opt;
const Key = schema.Key;
const Token = stmts.Token;
const Stmt = stmts.Stmt;
const write_mod = @import("../write.zig");
const caps_mod = @import("../caps.zig");
const lvs = @import("svrf_lvs.zig");

pub const SourceFile = struct {
    path: []const u8 = "",
    capture: ?*const @import("exec").tvf.Capture = null,

    fn origin(f: SourceFile, line: u32) struct { []const u8, u32 } {
        if (f.capture) |cap| if (cap.origin(line)) |at| {
            const path = if (at.file == 0) f.path else cap.str(cap.trace.files.items[at.file]);
            return .{ path, at.line };
        };
        return .{ f.path, line };
    }
};

pub const Options = struct {
    source_file: SourceFile = .{},
    /// One source per successful resolver read, in lexer file-id order.
    includes: ?*const std.ArrayList(SourceFile) = null,
    /// Reads `INCLUDE`d files; null: every `INCLUDE` is an `unsupported` row.
    resolver: ?stmts.Resolver = null,
};

/// The canonical rules of an SVRF deck. Every statement not lowered has a
/// row in `report`, sorted by line.
pub fn read(
    arena: Allocator,
    source: []const u8,
    opts: Options,
    report: *ir.Report,
) Allocator.Error!ir.Rules {
    var rules: ir.Rules = .init(Decimal.fromInt(1));
    if (isTvf(source)) {
        try report.add(
            .info,
            .deferred,
            1,
            "a TVF file (Tcl that writes SVRF): read through the Tcl host in phase 5b",
            .{},
        );
        return rules;
    }
    const doc = try stmts.lex(arena, source, opts.resolver, report);
    const top = try stmts.split(arena, doc.tokens, match, report);
    var c: Ctx = .{
        .arena = arena,
        .report = report,
        .rules = &rules,
        .doc = &doc,
        .opts = opts,
    };
    try c.collect(top);
    try lvs.collectMacros(&c);
    for (top) |st| try c.statement(st);
    try c.closeRefs();
    try c.switches();
    report.sortByLine();
    assert(rules.graph.ops.items.len == rules.graph.spans.items.len);
    return rules;
}

// ---- private ----

fn isTvf(source: []const u8) bool {
    const t = std.mem.trimStart(u8, source, " \t\r\n");
    if (!std.mem.startsWith(u8, t, "#!")) return false;
    const line = t[0 .. std.mem.indexOfScalar(u8, t, '\n') orelse t.len];
    return std.ascii.findIgnoreCase(line, "tvf") != null;
}

/// What a keyword is: a statement or operation head (`op`, `check`,
/// `spec`), a head whose statement is the rest of its line (`family`),
/// or an option inside an operation.
const KwKind = enum { op, check, spec, family, option };

/// Every keyword phrase, in full spelling (abbreviations are expanded by `fullWord`).
const keywords = std.StaticStringMap(KwKind).initComptime(.{
    // layer operations
    .{ "AND", .op },                         .{ "OR", .op },
    .{ "NOT", .op },                         .{ "XOR", .op },
    .{ "SIZE", .op },                        .{ "GROW", .op },
    .{ "SHRINK", .op },                      .{ "INTERACT", .op },
    .{ "NOT INTERACT", .op },                .{ "INSIDE", .op },
    .{ "NOT INSIDE", .op },                  .{ "OUTSIDE", .op },
    .{ "NOT OUTSIDE", .op },                 .{ "ENCLOSE", .op },
    .{ "NOT ENCLOSE", .op },                 .{ "TOUCH", .op },
    .{ "NOT TOUCH", .op },                   .{ "CUT", .op },
    .{ "NOT CUT", .op },                     .{ "WITH EDGE", .op },
    .{ "NOT WITH EDGE", .op },               .{ "COINCIDENT EDGE", .op },
    .{ "COINCIDENT INSIDE EDGE", .op },      .{ "COINCIDENT OUTSIDE EDGE", .op },
    .{ "NOT COINCIDENT EDGE", .op },         .{ "NOT COINCIDENT INSIDE EDGE", .op },
    .{ "NOT COINCIDENT OUTSIDE EDGE", .op }, .{ "INSIDE EDGE", .op },
    .{ "NOT INSIDE EDGE", .op },             .{ "OUTSIDE EDGE", .op },
    .{ "NOT OUTSIDE EDGE", .op },            .{ "TOUCH EDGE", .op },
    .{ "TOUCH INSIDE EDGE", .op },           .{ "TOUCH OUTSIDE EDGE", .op },
    .{ "NOT TOUCH EDGE", .op },              .{ "LENGTH", .op },
    .{ "NOT LENGTH", .op },                  .{ "ANGLE", .op },
    .{ "NOT ANGLE", .op },                   .{ "AREA", .op },
    .{ "NOT AREA", .op },                    .{ "PERIMETER", .op },
    .{ "VERTEX", .op },                      .{ "DONUT", .op },
    .{ "NOT DONUT", .op },                   .{ "HOLES", .op },
    .{ "RECTANGLE", .op },                   .{ "NOT RECTANGLE", .op },
    .{ "WITH WIDTH", .op },                  .{ "NOT WITH WIDTH", .op },
    .{ "WITH TEXT", .op },                   .{ "NOT WITH TEXT", .op },
    .{ "WITH NEIGHBOR", .op },               .{ "NOT WITH NEIGHBOR", .op },
    .{ "EXTENT", .op },                      .{ "EXTENT DRAWN", .op },
    .{ "EXTENTS", .op },                     .{ "EXTENT CELL", .op },
    .{ "EXPAND EDGE", .op },                 .{ "EXPAND TEXT", .op },
    .{ "COPY", .op },                        .{ "MERGE", .op },
    .{ "FLATTEN", .op },                     .{ "PUSH", .op },
    .{ "SNAP", .op },                        .{ "SHIFT", .op },
    .{ "ROTATE", .op },                      .{ "MAGNIFY", .op },
    .{ "DEANGLE", .op },                     .{ "RECTANGLES", .op },
    .{ "CONVEX EDGE", .op },                 .{ "PATH LENGTH", .op },
    .{ "OR EDGE", .op },                     .{ "DRAWN ACUTE", .op },
    .{ "DRAWN ANGLED", .op },                .{ "DRAWN SKEW", .op },
    .{ "DRAWN OFFGRID", .op },               .{ "DENSITY", .op },
    .{ "NET AREA RATIO", .op },              .{ "NET AREA", .op },
    .{ "NET", .op },                         .{ "NOT NET", .op },
    .{ "NET INTERACT", .op },                .{ "STAMP", .op },
    .{ "ORNET", .op },                       .{ "INSIDE CELL", .op },
    .{ "NOT INSIDE CELL", .op },             .{ "TVF", .op },
    .{ "ENCLOSE RECTANGLE", .op },           .{ "NOT ENCLOSE RECTANGLE", .op },
    // checks
    .{ "INTERNAL", .check },                 .{ "EXTERNAL", .check },
    .{ "ENCLOSURE", .check },                .{ "RECTANGLE ENCLOSURE", .check },
    .{ "OFFGRID", .check },                  .{ "TDDRC", .check },
    // specification statements
    .{ "LAYER", .spec },                     .{ "LAYER MAP", .spec },
    .{ "LAYER RESOLUTION", .spec },          .{ "TEXT LAYER", .spec },
    .{ "PORT LAYER TEXT", .spec },           .{ "PORT LAYER POLYGON", .spec },
    .{ "TEXT", .spec },                      .{ "TEXT DEPTH", .spec },
    .{ "PRECISION", .spec },                 .{ "RESOLUTION", .spec },
    .{ "TITLE", .spec },                     .{ "VARIABLE", .spec },
    .{ "GROUP", .spec },                     .{ "CONNECT", .spec },
    .{ "SCONNECT", .spec },                  .{ "DEVICE", .spec },
    .{ "ATTACH", .spec },                    .{ "DMACRO", .spec },
    .{ "CMACRO", .spec },                    .{ "POLYGON", .spec },
    // statements that run to the end of their line
    .{ "LAYOUT", .family },                  .{ "DRC", .family },
    .{ "LVS", .family },                     .{ "ERC", .family },
    .{ "PEX", .family },                     .{ "SOURCE", .family },
    .{ "MASK", .family },                    .{ "FLAG", .family },
    .{ "SVRF", .family },                    .{ "UNIT", .family },
    .{ "EXCLUDE", .family },                 .{ "TRACE", .family },
    .{ "PERC", .family },                    .{ "DFM", .family },
    // options
    .{ "BY", .option },                      .{ "UNDEROVER", .option },
    .{ "OVERUNDER", .option },               .{ "OVERLAP ONLY", .option },
    .{ "TRUNCATE", .option },                .{ "BEVEL", .option },
    .{ "INSIDE OF", .option },               .{ "OUTSIDE OF", .option },
    .{ "INSIDE OF LAYER", .option },         .{ "INSIDE BY", .option },
    .{ "OUTSIDE BY", .option },              .{ "STEP", .option },
    .{ "OPPOSITE", .option },                .{ "OPPOSITE EXTENDED", .option },
    .{ "SQUARE", .option },                  .{ "SINGULAR", .option },
    .{ "SINGULAR ALSO", .option },           .{ "SINGULAR ONLY", .option },
    .{ "ABUT", .option },                    .{ "OVERLAP", .option },
    .{ "NOTCH", .option },                   .{ "SPACE", .option },
    .{ "MEASURE ALL", .option },             .{ "MEASURE COINCIDENT", .option },
    .{ "EXCLUDE SHIELDED", .option },        .{ "EXCLUDE FALSE", .option },
    .{ "CONNECTED", .option },               .{ "NOT CONNECTED", .option },
    .{ "ACUTE ALSO", .option },              .{ "NOT ACUTE", .option },
    .{ "ACUTE ONLY", .option },              .{ "PARALLEL ALSO", .option },
    .{ "NOT PARALLEL", .option },            .{ "PARALLEL ONLY", .option },
    .{ "PERPENDICULAR ALSO", .option },      .{ "NOT PERPENDICULAR", .option },
    .{ "PERPENDICULAR ONLY", .option },      .{ "OBTUSE ALSO", .option },
    .{ "NOT OBTUSE", .option },              .{ "OBTUSE ONLY", .option },
    .{ "PROJECTING", .option },              .{ "NOT PROJECTING", .option },
    .{ "ANGLED", .option },                  .{ "CORNER", .option },
    .{ "NOT CORNER", .option },              .{ "CORNER TO CORNER", .option },
    .{ "CORNER TO EDGE", .option },          .{ "INTERSECTING ONLY", .option },
    .{ "INSIDE ALSO", .option },             .{ "OUTSIDE ALSO", .option },
    .{ "REGION", .option },                  .{ "REGION EXTENTS", .option },
    .{ "REGION CENTERLINE", .option },       .{ "MAXIMUM", .option },
    .{ "EXTEND TRIVIAL", .option },          .{ "COLLINEAR ALSO", .option },
    .{ "COLLINEAR ONLY", .option },          .{ "GOOD", .option },
    .{ "BAD", .option },                     .{ "ORTHOGONAL ONLY", .option },
    .{ "STRADDLING", .option },              .{ "ACCUMULATE", .option },
    .{ "DATATYPE", .option },                .{ "TEXTTYPE", .option },
    .{ "EDGE", .option },                    .{ "CENTERS", .option },
    .{ "OBTUSE", .option },                  .{ "BY NET", .option },
    .{ "EVEN", .option },                    .{ "ODD", .option },
    .{ "ENDPOINT ALSO", .option },           .{ "ENDPOINT ONLY", .option },
    .{ "WITH LENGTH", .option },             .{ "ASPECT", .option },
    .{ "FIXED", .option },                   .{ "MEASURE EXTENTS", .option },
    .{ "INNER", .option },                   .{ "EMPTY", .option },
    .{ "ENVIRONMENT", .option },             .{ "WINDOW", .option },
});

/// Abbreviated keyword words and their full spelling.
const abbreviations = std.StaticStringMap([]const u8).initComptime(.{
    .{ "EXT", "EXTERNAL" },       .{ "INT", "INTERNAL" },    .{ "ENC", "ENCLOSURE" },
    .{ "COIN", "COINCIDENT" },    .{ "PROJ", "PROJECTING" }, .{ "PARA", "PARALLEL" },
    .{ "PERP", "PERPENDICULAR" },
});

/// The longest keyword phrase in a table entry, in words.
const phrase_words_max = 4;

const Phrase = struct { kind: KwKind, len: u8, text: []const u8 };

/// The keyword phrase starting at `tokens[0]`, longest first; null if none.
/// `buf` holds the phrase's text.
fn phrase(tokens: []const Token, buf: *[64]u8) ?Phrase {
    assert(tokens.len > 0);
    var n: usize = @min(phrase_words_max, tokens.len);
    while (n > 0) : (n -= 1) {
        var len: usize = 0;
        const ok = for (tokens[0..n], 0..) |t, i| {
            const here = t.line == tokens[0].line and t.file == tokens[0].file;
            if (t.kind != .word or !here) break false;
            const w = fullWord(t.text);
            if (len + w.len + 1 > buf.len) break false;
            if (i > 0) {
                buf[len] = ' ';
                len += 1;
            }
            for (w, 0..) |ch, k| buf[len + k] = std.ascii.toUpper(ch);
            len += w.len;
        } else true;
        if (!ok) continue;
        if (keywords.get(buf[0..len])) |kind| {
            return .{ .kind = kind, .len = @intCast(n), .text = buf[0..len] };
        }
    }
    return null;
}

fn fullWord(w: []const u8) []const u8 {
    var up: [16]u8 = undefined;
    if (w.len > up.len) return w;
    return abbreviations.get(std.ascii.upperString(up[0..w.len], w)) orelse w;
}

/// The keyword matcher `stmts.split` uses: a family head takes the rest of
/// its line; it and `CMACRO` head a statement only at the start of a line.
pub fn match(tokens: []const Token) stmts.Match {
    var buf: [64]u8 = undefined;
    const p = phrase(tokens, &buf) orelse return .{};
    // A family head mid-line is a word of its statement (`CONNECT a b BY c MASK`).
    if (p.kind == .family and !tokens[0].bol) return .{ .len = 1 };
    if (p.kind == .family) {
        var n: usize = 1;
        while (n < tokens.len and n < 255 and tokens[n].line == tokens[0].line and
            tokens[n].file == tokens[0].file) n += 1;
        return .{ .len = @intCast(n), .primary = true };
    }
    if (std.mem.eql(u8, p.text, "CMACRO") and !tokens[0].bol) return .{ .len = 1 };
    return .{ .len = p.len, .primary = p.kind != .option };
}

/// One element of an operation: a keyword phrase, a layer, a number, a
/// constraint (`< 0.1`), or a `( )` / `[ ]` group.
const Item = struct {
    kind: enum { keyword, name, number, cons, group, bracket },
    /// The keyword in full upper-case spelling, the name, the number's
    /// text, or the comparison symbol.
    text: []const u8,
    /// The number, or the constraint's value.
    num: ?Decimal = null,
    /// A group's tokens, without the brackets.
    inner: []const Token = &.{},
    tok: Token,
};

/// A parsed operation: its primary keyword (`""` when it has none) and
/// every other element, in order.
const Parsed = struct {
    kw: []const u8,
    kw_tok: Token,
    items: []const Item,

    fn layers(p: Parsed, out: *[8]Item) []const Item {
        var n: usize = 0;
        for (p.items) |it| if (it.kind == .name or it.kind == .group) {
            if (n == out.len) break;
            out[n] = it;
            n += 1;
        };
        return out[0..n];
    }

    fn has(p: Parsed, kw: []const u8) bool {
        return p.index(kw) != null;
    }

    fn index(p: Parsed, kw: []const u8) ?usize {
        for (p.items, 0..) |it, i| {
            if (it.kind == .keyword and std.mem.eql(u8, it.text, kw)) return i;
        }
        return null;
    }

    /// The number right after keyword `kw`.
    fn numAfter(p: Parsed, kw: []const u8) ?Decimal {
        const i = p.index(kw) orelse return null;
        if (i + 1 < p.items.len and p.items[i + 1].kind == .number) return p.items[i + 1].num;
        return null;
    }
};

const Cmp = enum { lt, le, gt, ge, eq, ne };

fn cmpOf(sym: []const u8) ?Cmp {
    const table = std.StaticStringMap(Cmp).initComptime(.{
        .{ "<", .lt },  .{ "<=", .le }, .{ ">", .gt },
        .{ ">=", .ge }, .{ "==", .eq }, .{ "!=", .ne },
    });
    return table.get(sym);
}

fn invert(c: Cmp) Cmp {
    return switch (c) {
        .lt => .ge,
        .le => .gt,
        .gt => .le,
        .ge => .lt,
        .eq => .ne,
        .ne => .eq,
    };
}

const bool_ops = std.StaticStringMap(schema.Op).initComptime(.{
    .{ "AND", .@"and" }, .{ "OR", .@"or" }, .{ "NOT", .not }, .{ "XOR", .xor },
});

/// Selectors: the op and whether it is the `NOT` form.
const select_ops = std.StaticStringMap(struct { schema.Op, bool }).initComptime(.{
    .{ "INTERACT", .{ .interacting, false } }, .{ "NOT INTERACT", .{ .interacting, true } },
    .{ "INSIDE", .{ .inside, false } },        .{ "NOT INSIDE", .{ .inside, true } },
    .{ "OUTSIDE", .{ .outside, false } },      .{ "NOT OUTSIDE", .{ .outside, true } },
    .{ "ENCLOSE", .{ .covering, false } },     .{ "NOT ENCLOSE", .{ .covering, true } },
});

/// Filters by one measure: the op and whether it is the `NOT` form.
const filter_ops = std.StaticStringMap(struct { schema.Op, bool }).initComptime(.{
    .{ "LENGTH", .{ .edge_filter, false } }, .{ "NOT LENGTH", .{ .edge_filter, true } },
    .{ "AREA", .{ .with_area, false } },     .{ "NOT AREA", .{ .with_area, true } },
});

/// A `LAYER MAP l DATATYPE d t` row.
const Map = struct { layer: i64, datatype: i64, target: i64 };

/// The phase that reads what this phase defers, by keyword.
const later = std.StaticStringMap([]const u8).initComptime(.{
    .{ "NET AREA RATIO", "an antenna ratio of a form not read" },
    .{ "DENSITY", "a density of a form not read" },
    .{ "NET AREA", "net-based selection, read with connectivity (phase 6)" },
    .{ "NET", "net-based selection, read with connectivity (phase 6)" },
    .{ "NOT NET", "net-based selection, read with connectivity (phase 6)" },
    .{ "NET INTERACT", "net-based selection, read with connectivity (phase 6)" },
    .{ "STAMP", "net transfer, read with connectivity (phase 6)" },
    .{ "ORNET", "net-based union, read with connectivity (phase 6)" },
    .{ "TVF", "a call into TVF (Tcl), read through the Tcl host in phase 5b" },
    .{ "ERC", "ERC settings, read in phase 7" },
    .{ "PERC", "PERC settings, read in phase 7" },
    .{ "PEX", "parasitic extraction, read in phase 9" },
});

/// `DRC ...` and `LAYOUT ...` statements that only configure a run.
const run_settings = [_][]const u8{
    "DRC RESULTS DATABASE",  "DRC MAXIMUM RESULTS", "DRC SUMMARY REPORT",
    "DRC CHECK TEXT",        "DRC KEEP EMPTY",      "DRC CELL NAME",
    "DRC MAXIMUM VERTEX",    "DRC CHECK MAP",       "DRC INCREMENTAL CONNECT",
    "DRC MAGNIFY RESULTS",   "LAYOUT PATH",         "LAYOUT PRIMARY",
    "LAYOUT SYSTEM",         "LAYOUT CASE",         "LAYOUT DEPTH",
    "LAYOUT ERROR ON INPUT", "LAYOUT PRECISION",
};

pub const Ctx = struct {
    opts: Options,
    arena: Allocator,
    report: *ir.Report,
    rules: *ir.Rules,
    doc: *const stmts.Doc,
    /// Global layer names, lower case → the spelling first defined.
    names: std.StringHashMapUnmanaged(ir.Name) = .empty,
    /// Names used but never defined, given an `unsupported` layer at the end.
    missing: std.StringArrayHashMapUnmanaged(u32) = .empty,
    /// The current rule check's local layers, lower case → node.
    locals: std.StringHashMapUnmanaged(NodeId) = .empty,
    vars: std.StringHashMapUnmanaged(Decimal) = .empty,
    maps: std.ArrayList(Map) = .empty,
    use_db_precision: bool = false,
    size_noted: bool = false,
    lvs: lvs.State = .{},

    pub fn graph(c: *Ctx) *ir.Graph {
        return &c.rules.graph;
    }

    /// The deck line of `t` (an included file's line is its `INCLUDE`'s).
    pub fn lineOf(c: *const Ctx, t: Token) u32 {
        return if (t.file == 0) t.line else c.doc.include_lines[t.file - 1];
    }

    pub fn row(
        c: *Ctx,
        severity: schema.Severity,
        code: schema.Code,
        t: Token,
        comptime fmt: []const u8,
        args: anytype,
    ) Allocator.Error!void {
        const msg = try c.arena.print(fmt, args);
        if (t.file == 0) return c.report.add(severity, code, t.line, "{s}", .{msg});
        const file = c.doc.files[t.file - 1];
        try c.report.add(severity, code, c.lineOf(t), "{s}:{d}: {s}", .{ file, t.line, msg });
    }

    pub fn unsupported(
        c: *Ctx,
        t: Token,
        comptime fmt: []const u8,
        args: anytype,
    ) Allocator.Error!void {
        try c.row(.@"error", .unsupported, t, fmt, args);
    }

    pub fn unknown(
        c: *Ctx,
        t: Token,
        comptime fmt: []const u8,
        args: anytype,
    ) Allocator.Error!void {
        try c.row(.@"error", .unknown_construct, t, fmt, args);
    }

    pub fn lower(c: *Ctx, s: []const u8) Allocator.Error![]const u8 {
        return std.ascii.allocLowerString(c.arena, s);
    }

    /// Pass 1: global names, `LAYER MAP` rows and the precision, which
    /// the deck may state after their first use.
    fn collect(c: *Ctx, top: []const Stmt) Allocator.Error!void {
        for (top) |st| {
            if (st.body != null or st.tokens.len == 0) continue;
            const t = st.tokens;
            if (t.len >= 2 and t[1].kind == .symbol and std.mem.eql(u8, t[1].text, "=")) {
                try c.define(t[0].text);
                continue;
            }
            var buf: [64]u8 = undefined;
            const p = phrase(t, &buf) orelse continue;
            if (std.mem.eql(u8, p.text, "LAYER") and t.len >= 2) try c.define(t[1].text);
            if (std.mem.eql(u8, p.text, "LAYER MAP")) try c.layerMap(st);
            if (std.mem.eql(u8, p.text, "PRECISION")) try c.precision(st);
            const db = std.mem.eql(u8, p.text, "LAYOUT") and t.len >= 5 and
                stmts.eqlWord(t[1].text, "USE") and stmts.eqlWord(t[3].text, "PRECISION");
            if (db) c.use_db_precision = !stmts.eqlWord(t[t.len - 1].text, "NO");
        }
        assert(c.names.count() <= top.len);
    }

    fn define(c: *Ctx, name: []const u8) Allocator.Error!void {
        const key = try c.lower(name);
        const got = try c.names.getOrPut(c.arena, key);
        if (!got.found_existing) got.value_ptr.* = try c.graph().intern(c.arena, name);
    }

    fn layerMap(c: *Ctx, st: Stmt) Allocator.Error!void {
        const t = st.tokens;
        const ok = t.len == 6 and t[2].kind == .number and t[4].kind == .number and
            t[5].kind == .number and stmts.eqlWord(t[3].text, "DATATYPE");
        if (!ok) return; // statement() reports it
        try c.maps.append(c.arena, .{
            .layer = std.fmt.parseInt(i64, t[2].text, 10) catch return,
            .datatype = std.fmt.parseInt(i64, t[4].text, 10) catch return,
            .target = std.fmt.parseInt(i64, t[5].text, 10) catch return,
        });
    }

    fn precision(c: *Ctx, st: Stmt) Allocator.Error!void {
        const t = st.tokens;
        const p = if (t.len >= 2) std.fmt.parseInt(i64, t[t.len - 1].text, 10) catch 0 else 0;
        const q = if (t.len == 3) std.fmt.parseInt(i64, t[1].text, 10) catch 0 else 1;
        if (p <= 0 or q <= 0 or t.len > 3) return; // statement() reports it
        // dbu in nm = 1000 × q / p
        c.rules.dbu_nm = Decimal.fromInt(1000 * q).divInt(p) orelse c.rules.dbu_nm;
    }

    /// One top-level statement.
    pub fn statement(c: *Ctx, st: Stmt) Allocator.Error!void {
        assert(st.line > 0 or st.tokens.len == 0);
        if (st.tokens.len == 0) return;
        const t0 = st.tokens[0];
        if (try c.dead(t0)) return;
        if (st.body) |body| return c.block(st, body);
        if (t0.kind == .message) return c.unknown(t0, "'@' message outside a rule check", .{});
        const t = st.tokens;
        if (t.len >= 2 and t[1].kind == .symbol and std.mem.eql(u8, t[1].text, "=")) {
            return c.derivation(t[0], t[2..]);
        }
        var buf: [64]u8 = undefined;
        const p = phrase(t, &buf) orelse return c.unknown(
            t0,
            "'{s}' starts no statement this reader knows",
            .{t0.text},
        );
        switch (p.kind) {
            .spec => try c.spec(p.text, st),
            .family => try c.family(st),
            .op, .check => try c.unknown(t0, "{s}: a layer operation outside a rule check " ++
                "and not assigned to a layer has no output", .{p.text}),
            .option => try c.unknown(t0, "'{s}' starts no statement", .{t0.text}),
        }
    }

    /// True (after an info row) when `t` is guarded by a condition no
    /// switch value meets.
    fn dead(c: *Ctx, t: Token) Allocator.Error!bool {
        const conds = try c.condsOf(t.guard);
        for (conds) |cd| if (cd.values.len == 0) {
            try c.row(.info, .skipped, t, "under a condition no value of '{s}' meets", .{
                c.graph().str(cd.name),
            });
            return true;
        };
        return false;
    }

    fn spec(c: *Ctx, kw: []const u8, st: Stmt) Allocator.Error!void {
        assert(st.tokens.len > 0);
        const t = st.tokens;
        const t0 = t[0];
        if (std.mem.eql(u8, kw, "LAYER")) return c.layer(st);
        if (std.mem.eql(u8, kw, "LAYER MAP")) {
            const ok = t.len == 6 and t[2].kind == .number and t[4].kind == .number and
                t[5].kind == .number and stmts.eqlWord(t[3].text, "DATATYPE");
            if (!ok) return c.unsupported(t0, "LAYER MAP: only 'LAYER MAP l DATATYPE d n' " ++
                "with whole numbers is read (ranges and TEXTTYPE maps are not)", .{});
            return;
        }
        if (std.mem.eql(u8, kw, "PRECISION")) return c.precisionRow(st);
        if (std.mem.eql(u8, kw, "CONNECT")) return c.connect(st);
        if (std.mem.eql(u8, kw, "VARIABLE")) return c.variable(st);
        if (std.mem.eql(u8, kw, "RESOLUTION") or std.mem.eql(u8, kw, "LAYER RESOLUTION")) {
            return c.row(.info, .skipped, t0, "{s}: the grid for flagging off-grid drawn " ++
                "shapes (DRAWN OFFGRID), which no rule here reads", .{kw});
        }
        if (std.mem.eql(u8, kw, "TITLE")) {
            return c.row(.info, .skipped, t0, "TITLE: the deck's name, no rule meaning", .{});
        }
        if (std.mem.eql(u8, kw, "GROUP")) {
            return c.row(.info, .skipped, t0, "GROUP {s}: a rule group changes nothing " ++
                "unless a DRC SELECT CHECK names it", .{if (t.len > 1) t[1].text else ""});
        }
        if (try lvs.spec(c, kw, st)) return;
        if (later.get(kw)) |why| return c.row(.info, .deferred, t0, "{s}: {s}", .{ kw, why });
        try c.unsupported(t0, "{s} has no canonical form", .{kw});
    }

    fn precisionRow(c: *Ctx, st: Stmt) Allocator.Error!void {
        const t = st.tokens;
        const ok = t.len >= 2 and t.len <= 3 and t[1].kind == .number and
            t[t.len - 1].kind == .number;
        if (!ok) return c.unsupported(t[0], "PRECISION: one or two whole numbers", .{});
    }

    fn family(c: *Ctx, st: Stmt) Allocator.Error!void {
        const t = st.tokens;
        const t0 = t[0];
        var buf: [96]u8 = undefined;
        var len: usize = 0;
        for (t, 0..) |x, i| {
            if (i >= 4 or x.kind != .word or len + x.text.len + 1 > buf.len) break;
            if (i > 0) {
                buf[len] = ' ';
                len += 1;
            }
            _ = std.ascii.upperString(buf[len..][0..x.text.len], x.text);
            len += x.text.len;
        }
        const head = buf[0..len];
        assert(head.len > 0);
        if (std.mem.startsWith(u8, head, "LAYOUT USE DATABASE PRECISION")) {
            return c.row(.warning, .assumed, t0, "lengths use the layout's database unit; " ++
                "taken as {f} nm until a layout says otherwise, and grids in database units " ++
                "are kept as dbu terms", .{c.rules.dbu_nm});
        }
        if (try lvs.family(c, st)) return;
        for (run_settings) |s| if (std.mem.startsWith(u8, head, s)) {
            return c.row(.info, .skipped, t0, "{s}: run configuration, no rule meaning", .{s});
        };
        if (std.mem.startsWith(u8, head, "FLAG") or std.mem.startsWith(u8, head, "SVRF")) {
            return c.row(.info, .skipped, t0, "{s}: transcript messages only", .{head});
        }
        const first = head[0 .. std.mem.indexOfScalar(u8, head, ' ') orelse head.len];
        if (later.get(first)) |why| return c.row(.info, .deferred, t0, "{s}: {s}", .{ head, why });
        try c.unsupported(t0, "{s} has no canonical form", .{head});
    }

    fn layer(c: *Ctx, st: Stmt) Allocator.Error!void {
        assert(st.tokens.len > 0);
        const t = st.tokens;
        if (t.len < 3 or t[1].kind == .number or t[1].kind == .symbol) {
            return c.unsupported(t[0], "LAYER: a name and one or more layers", .{});
        }
        var parts: std.ArrayList(NodeId) = .empty;
        for (t[2..]) |x| {
            if (x.kind == .number) {
                const n = std.fmt.parseInt(i64, x.text, 10) catch {
                    return c.unsupported(x, "LAYER: '{s}' is not a layer number", .{x.text});
                };
                try parts.append(c.arena, try c.original(n, x));
            } else if (x.kind == .word or x.kind == .string) {
                try parts.append(c.arena, try c.named(x));
            } else return c.unsupported(x, "LAYER: '{s}' is not a layer", .{x.text});
        }
        const expr = try c.graph().node(c.arena, .@"or", parts.items, &.{});
        try c.addLayer(t[1], expr);
    }

    /// GDS layer `n` as Calibre reads it: every datatype, or the
    /// `LAYER MAP` rows that land on it.
    fn original(c: *Ctx, n: i64, at: Token) Allocator.Error!NodeId {
        assert(at.line > 0);
        var parts: std.ArrayList(NodeId) = .empty;
        var moved = false;
        for (c.maps.items) |m| {
            if (m.target == n) try parts.append(c.arena, try c.graph().node(c.arena, .gds, &.{}, &.{
                .{ .key = .layer, .value = .{ .int = m.layer } },
                .{ .key = .datatype, .value = .{ .int = m.datatype } },
            }));
            if (m.layer == n and m.target != n) moved = true;
        }
        if (parts.items.len == 0) {
            if (moved) try c.row(.warning, .approximated, at, "GDS layer {d}: some datatypes " ++
                "are mapped away by LAYER MAP; read as every datatype", .{n});
            return c.graph().node(
                c.arena,
                .gds_any,
                &.{},
                &.{.{ .key = .layer, .value = .{ .int = n } }},
            );
        }
        try c.row(.info, .assumed, at, "layer {d} is a LAYER MAP target: unmapped shapes drawn " ++
            "on GDS layer {d} itself are assumed absent", .{ n, n });
        return c.graph().node(c.arena, .@"or", parts.items, &.{});
    }

    fn addLayer(c: *Ctx, name_tok: Token, expr: NodeId) Allocator.Error!void {
        const key = try c.lower(name_tok.text);
        const name = c.names.get(key).?;
        for (c.rules.layers.items) |l| if (l.name == name) {
            return c.unknown(name_tok, "layer '{s}' is defined twice", .{name_tok.text});
        };
        try c.rules.layers.append(c.arena, .{ .name = name, .expr = expr });
    }

    /// A reference to layer name `t`, local first; a name defined nowhere
    /// gets an `unsupported` layer at the end.
    fn named(c: *Ctx, t: Token) Allocator.Error!NodeId {
        const key = try c.lower(t.text);
        if (c.locals.get(key)) |n| return n;
        if (c.names.get(key)) |n| return c.graph().ref(c.arena, n);
        const got = try c.missing.getOrPut(c.arena, key);
        if (!got.found_existing) {
            got.value_ptr.* = c.lineOf(t);
            try c.unknown(t, "layer '{s}' is not defined", .{t.text});
            try c.define(t.text);
        }
        return c.graph().ref(c.arena, c.names.get(key).?);
    }

    fn closeRefs(c: *Ctx) Allocator.Error!void {
        for (c.missing.keys()) |key| {
            const name = c.names.get(key).?;
            const node = try c.graph().node(c.arena, .unsupported, &.{}, &.{
                .{ .key = .what, .value = .{ .name = try c.graph().intern(
                    c.arena,
                    "undefined layer",
                ) } },
            });
            try c.rules.layers.append(c.arena, .{ .name = name, .expr = node });
        }
        // A layer referred to whose own statement was not lowered still has a layer.
        const g = c.graph();
        const n = g.ops.items.len;
        for (0..n) |i| {
            const id: NodeId = @fromBackingInt(@as(u32, @intCast(i)));
            if (g.opOf(id) != .ref) continue;
            const want = g.opt(id, .what).?.name;
            const have = for (c.rules.layers.items) |l| {
                if (l.name == want) break true;
            } else false;
            if (have) continue;
            const node = try g.node(c.arena, .unsupported, &.{}, &.{
                .{ .key = .what, .value = .{ .name = try g.intern(c.arena, "not lowered") } },
            });
            try c.rules.layers.append(c.arena, .{ .name = want, .expr = node });
        }
        assert(c.rules.layers.items.len >= c.missing.count());
    }

    fn derivation(c: *Ctx, name: Token, rhs: []const Token) Allocator.Error!void {
        if (rhs.len == 0) return c.unknown(name, "'{s} =' with nothing after it", .{name.text});
        const node = try c.lowerExpr(rhs) orelse return;
        try c.addLayer(name, node);
    }

    fn connect(c: *Ctx, st: Stmt) Allocator.Error!void {
        assert(st.tokens.len > 0);
        const t = st.tokens;
        var layers: std.ArrayList(ir.Name) = .empty;
        var via: ?ir.Name = null;
        var i: usize = 1;
        while (i < t.len) : (i += 1) {
            const x = t[i];
            if (stmts.eqlWord(x.text, "BY") and i + 1 < t.len) {
                via = try c.connName(t[i + 1]);
                i += 1;
            } else if (stmts.eqlWord(x.text, "MASK")) {
                try c.row(.info, .approximated, x, "CONNECT ... MASK: the mask-level " ++
                    "distinction is not kept", .{});
            } else try layers.append(c.arena, try c.connName(x));
        }
        if (layers.items.len == 1 and via == null) {
            // One layer alone: its touching shapes are one net.
            return c.rules.connects.append(c.arena, .{
                .a = layers.items[0],
                .b = layers.items[0],
                .via = null,
                .line = c.lineOf(t[0]),
            });
        }
        if (layers.items.len < 2) return c.unsupported(t[0], "CONNECT: two or more layers", .{});
        for (layers.items[1..]) |b| {
            try c.rules.connects.append(c.arena, .{ .a = layers.items[0], .b = b, .via = via });
        }
    }

    pub fn connName(c: *Ctx, t: Token) Allocator.Error!ir.Name {
        _ = try c.named(t);
        return c.names.get(try c.lower(t.text)).?;
    }

    fn variable(c: *Ctx, st: Stmt) Allocator.Error!void {
        const t = st.tokens;
        if (t.len == 3 and t[2].kind == .number) {
            if (Decimal.parse(t[2].text)) |v| {
                try c.vars.put(c.arena, try c.lower(t[1].text), v);
                return;
            }
        }
        try c.unsupported(t[0], "VARIABLE: only one plain number is read " ++
            "(expressions, strings and ENVIRONMENT are not)", .{});
    }

    /// A rule check `name { ... }`, or a `DMACRO` body.
    fn block(c: *Ctx, st: Stmt, body: []const Stmt) Allocator.Error!void {
        const t = st.tokens;
        if (t.len == 0) return c.unknown(body[0].tokens[0], "'{{' with no name before it", .{});
        // A DMACRO is expanded where a CMACRO or DEVICE calls it.
        if (stmts.eqlWord(t[0].text, "DMACRO")) return;
        if (t.len != 1 or t[0].kind == .symbol or t[0].kind == .number) {
            return c.unknown(t[0], "'{s} ... {{': a rule check is 'name {{ ... }}'", .{t[0].text});
        }
        c.locals.clearRetainingCapacity();
        var message: std.ArrayList(u8) = .empty;
        for (body) |b| if (b.tokens.len > 0 and b.tokens[0].kind == .message) {
            if (message.items.len > 0) try message.append(c.arena, '\n');
            try message.appendSlice(c.arena, b.tokens[0].text);
        };
        const token = t[0];
        const id = token.text;
        const src: SourceFile = if (token.file == 0)
            c.opts.source_file
        else if (c.opts.includes) |inc|
            inc.items[token.file - 1]
        else
            .{ .path = c.doc.files[token.file - 1] };
        const file, const line = src.origin(token.line);
        var outputs: u32 = 0;
        for (body) |b| {
            if (b.tokens.len == 0 or b.tokens[0].kind == .message) continue;
            if (try c.dead(b.tokens[0])) continue;
            const bt = b.tokens;
            if (b.body != null) {
                try c.unknown(bt[0], "a block inside rule check '{s}'", .{id});
                continue;
            }
            if (bt.len >= 2 and bt[1].kind == .symbol and std.mem.eql(u8, bt[1].text, "=")) {
                const node = try c.lowerExpr(bt[2..]) orelse continue;
                try c.locals.put(c.arena, try c.lower(bt[0].text), node);
                continue;
            }
            const node = try c.ruleOutput(bt) orelse continue;
            try c.rules.checks.append(c.arena, .{
                .id = id,
                .stage = switch (c.graph().opOf(node)) {
                    .antenna => .antenna,
                    .density => .density,
                    else => .drc,
                },
                .message = message.items,
                .expr = node,
                .condition = try c.condsOf(bt[0].guard),
                .file = file,
                .line = line,
            });
            outputs += 1;
        }
        c.locals.clearRetainingCapacity();
        assert(outputs <= body.len);
    }

    /// A standalone operation of a rule check. `AREA` there is an `area` check.
    fn ruleOutput(c: *Ctx, tokens: []const Token) Allocator.Error!?NodeId {
        const node = try c.lowerExpr(tokens) orelse return null;
        const g = c.graph();
        if (g.opOf(node) != .with_area) return node;
        const cmp = g.str(g.opt(node, .cmp).?.name);
        if (!std.mem.eql(u8, cmp, "lt") and !std.mem.eql(u8, cmp, "le")) return node;
        return try g.node(c.arena, .area, g.inputsOf(node), g.optsOf(node));
    }

    /// The node of one layer operation; null after a report row.
    // tidy: allow-fn(recursion) depth bound: ir.Graph.depth_max, as `(` groups nest
    fn lowerExpr(c: *Ctx, tokens: []const Token) Allocator.Error!?NodeId {
        assert(tokens.len > 0);
        if (tokens.len >= 3 and stmts.eqlWord(tokens[0].text, "NET") and
            stmts.eqlWord(tokens[1].text, "AREA") and stmts.eqlWord(tokens[2].text, "RATIO"))
        {
            return c.netAreaRatio(tokens);
        }
        if (stmts.eqlWord(tokens[0].text, "DENSITY")) return c.densityRule(tokens);
        const p = try c.parse(tokens) orelse return null;
        if (later.get(p.kw)) |why| {
            try c.row(.info, .deferred, p.kw_tok, "{s}: {s}", .{ p.kw, why });
            return null;
        }
        var lbuf: [8]Item = undefined;
        const ls = p.layers(&lbuf);
        var ins: [8]NodeId = undefined;
        for (ls, 0..) |it, i| ins[i] = try c.operand(it) orelse return null;
        const in = ins[0..ls.len];
        const t = p.kw_tok;
        if (p.kw.len == 0) {
            if (in.len == 1 and p.items.len == 1) return in[0];
            try c.unknown(t, "'{s}': no layer operation here", .{t.text});
            return null;
        }
        if (keywords.get(p.kw).? == .check) return c.check(p, in);
        return c.layerOp(p, in);
    }

    /// `NET AREA RATIO m g [d] > R [AREA(m) / AREA(g) [- N * AREA(d)]]`: an antenna check. Other
    /// formulas (FreePDK45's cumulative ones, `* !AREA(diode)`, ACCUMULATE) are deferred.
    fn netAreaRatio(c: *Ctx, tokens: []const Token) Allocator.Error!?NodeId {
        assert(tokens.len >= 3);
        const g = c.graph();
        var i: usize = 3;
        var names: [3]Token = undefined;
        var n: usize = 0;
        while (i < tokens.len and tokens[i].kind == .word and n < 3) : (i += 1) {
            names[n] = tokens[i];
            n += 1;
        }
        const head = n >= 2 and i + 1 < tokens.len and tokens[i].kind == .symbol and
            std.mem.eql(u8, tokens[i].text, ">") and tokens[i + 1].kind == .number;
        const ratio = if (head) std.fmt.parseInt(i64, tokens[i + 1].text, 10) catch null else null;
        var credit: i64 = 0;
        var ok = ratio != null and c.ratioFormula(tokens[i + 2 ..], names[0..n], &credit);
        if (ok and n == 2 and credit != 0) ok = false;
        if (!ok) {
            try c.row(.info, .deferred, tokens[0], "NET AREA RATIO: only the form `m g [d] > R " ++
                "[AREA(m) / AREA(g) [- N * AREA(d)]]` with whole numbers is read", .{});
            return null;
        }
        const metal = try c.named(names[0]);
        const gate = try c.named(names[1]);
        var opts: std.ArrayList(Opt) = .empty;
        try opts.append(c.arena, .{ .key = .value, .value = .{ .int = ratio.? } });
        if (n == 3) {
            const dn = try g.intern(c.arena, try c.lower(names[2].text));
            try opts.append(c.arena, .{ .key = .diode, .value = .{ .name = dn } });
            try opts.append(c.arena, .{ .key = .diode_credit, .value = .{ .int = credit } });
        }
        return try g.node(c.arena, .antenna, &.{ gate, metal }, opts.items);
    }

    /// Whether `t` is `[ AREA ( m ) / AREA ( g ) ]` or, with a diode `d`, `... - N * AREA ( d ) ]`;
    /// `credit` is N.
    fn ratioFormula(c: *Ctx, t: []const Token, names: []const Token, credit: *i64) bool {
        _ = c;
        assert(names.len >= 2);
        assert(names.len <= 3);
        const w = struct {
            fn is(tok: Token, text: []const u8) bool {
                return stmts.eqlWord(tok.text, text);
            }
        };
        const area = [_][]const u8{ "AREA", "(", "", ")" };
        var i: usize = 0;
        if (t.len < 11 or !w.is(t[0], "[")) return false;
        i = 1;
        for ([_]usize{ 0, 1 }) |k| {
            if (i + 4 > t.len) return false;
            for (area, 0..) |a, j| {
                const want = if (a.len == 0) names[k].text else a;
                if (!w.is(t[i + j], want)) return false;
            }
            i += 4;
            if (k == 0) {
                if (!w.is(t[i], "/")) return false;
                i += 1;
            }
        }
        if (i < t.len and w.is(t[i], "-")) {
            const shape = names.len == 3 and i + 7 <= t.len and t[i + 1].kind == .number;
            if (!shape or !w.is(t[i + 2], "*")) return false;
            credit.* = std.fmt.parseInt(i64, t[i + 1].text, 10) catch return false;
            i += 3;
            for (area, 0..) |a, j| {
                const want = if (a.len == 0) names[2].text else a;
                if (i + j >= t.len or !w.is(t[i + j], want)) return false;
            }
            i += 4;
        }
        return i + 1 == t.len and w.is(t[i], "]");
    }

    /// `DENSITY layer < v WINDOW w STEP s` (and `<=`, `>`, `>=`): windows of the layout extent.
    fn densityRule(c: *Ctx, tokens: []const Token) Allocator.Error!?NodeId {
        assert(tokens.len > 0);
        const t = tokens;
        const ok = t.len == 8 and t[1].kind == .word and t[2].kind == .symbol and
            t[3].kind == .number and stmts.eqlWord(t[4].text, "WINDOW") and t[5].kind == .number and
            stmts.eqlWord(t[6].text, "STEP") and t[7].kind == .number;
        const cmp: ?[]const u8 = if (!ok) null else if (std.mem.eql(u8, t[2].text, "<"))
            "lt"
        else if (std.mem.eql(u8, t[2].text, "<="))
            "le"
        else if (std.mem.eql(u8, t[2].text, ">"))
            "gt"
        else if (std.mem.eql(u8, t[2].text, ">="))
            "ge"
        else
            null;
        const frac = if (cmp != null) Decimal.parse(t[3].text) else null;
        const bp = if (frac) |f| f.shift(4).toInt() else null;
        const win = if (bp != null) Decimal.parse(t[5].text) else null;
        const step = if (win != null) Decimal.parse(t[7].text) else null;
        if (step == null) {
            try c.row(.info, .deferred, t[0], "DENSITY: only `layer cmp value WINDOW w STEP s` " ++
                "with a density of at most four decimals is read", .{});
            return null;
        }
        const g = c.graph();
        const layer_node = try c.named(t[1]);
        return try g.node(c.arena, .density, &.{layer_node}, &.{
            .{ .key = .value, .value = .{ .int = bp.? } },
            .{ .key = .cmp, .value = .{ .name = try g.intern(c.arena, cmp.?) } },
            .{ .key = .window, .value = .{ .len = .{ .um = win.? } } },
            .{ .key = .step, .value = .{ .len = .{ .um = step.? } } },
        });
    }

    /// `p`'s operands as nodes: a name, a layer number or a `( )` group.
    // tidy: allow-fn(recursion) depth bound: ir.Graph.depth_max, through `expr`
    fn operand(c: *Ctx, it: Item) Allocator.Error!?NodeId {
        if (it.kind == .group) {
            if (it.inner.len == 0) {
                try c.unknown(it.tok, "'()' is empty", .{});
                return null;
            }
            return c.lowerExpr(it.inner);
        }
        assert(it.kind == .name);
        return try c.named(it.tok);
    }

    /// Items of one operation. A second primary keyword at this level is
    /// an `unknown_construct` row.
    fn parse(c: *Ctx, tokens: []const Token) Allocator.Error!?Parsed {
        var items: std.ArrayList(Item) = .empty;
        var kw: []const u8 = "";
        var kw_tok = tokens[0];
        var i: usize = 0;
        while (i < tokens.len) {
            const t = tokens[i];
            if (t.kind == .word) {
                var buf: [64]u8 = undefined;
                if (phrase(tokens[i..], &buf)) |ph| {
                    const text = try c.arena.dupe(u8, ph.text);
                    i += ph.len;
                    if (ph.kind == .option) {
                        try items.append(c.arena, .{ .kind = .keyword, .text = text, .tok = t });
                    } else if (kw.len == 0) {
                        kw = text;
                        kw_tok = t;
                    } else {
                        try c.unknown(t, "{s} after {s}: one operation per statement " ++
                            "(nest it in parentheses)", .{ text, kw });
                        return null;
                    }
                    continue;
                }
            }
            const got = try c.item(tokens, i) orelse return null;
            try items.append(c.arena, got[0]);
            i = got[1];
        }
        assert(i >= tokens.len);
        return .{ .kw = kw, .kw_tok = kw_tok, .items = items.items };
    }

    /// The item at `tokens[i]` that is no keyword, and the index after it;
    /// null after a report row.
    fn item(c: *Ctx, tokens: []const Token, i: usize) Allocator.Error!?struct { Item, usize } {
        const t = tokens[i];
        const next: ?Token = if (i + 1 < tokens.len) tokens[i + 1] else null;
        switch (t.kind) {
            .word => {
                const v = c.vars.get(try c.lower(t.text));
                const num: Item = .{ .kind = .number, .text = t.text, .num = v, .tok = t };
                if (v != null) return .{ num, i + 1 };
                return .{ .{ .kind = .name, .text = t.text, .tok = t }, i + 1 };
            },
            .string => return .{ .{ .kind = .name, .text = t.text, .tok = t }, i + 1 },
            .number => {
                const v = try c.number(t) orelse return null;
                return .{ .{ .kind = .number, .text = t.text, .num = v, .tok = t }, i + 1 };
            },
            .message => {
                try c.unknown(t, "'@' message inside an operation", .{});
                return null;
            },
            .symbol => {},
        }
        if (t.text[0] == '(' or t.text[0] == '[') {
            const close = closing(tokens, i) orelse {
                try c.unknown(t, "'{s}' is not closed", .{t.text});
                return null;
            };
            const kind: @FieldType(Item, "kind") = if (t.text[0] == '(') .group else .bracket;
            const inner = tokens[i + 1 .. close];
            const it: Item = .{ .kind = kind, .text = t.text, .inner = inner, .tok = t };
            return .{ it, close + 1 };
        }
        if (cmpOf(t.text) != null) {
            const v = if (next) |n| try c.number(n) else null;
            const num = v orelse {
                try c.unsupported(t, "'{s}' must be followed by a number", .{t.text});
                return null;
            };
            return .{ .{ .kind = .cons, .text = t.text, .num = num, .tok = t }, i + 2 };
        }
        if (std.mem.eql(u8, t.text, "-") and next != null and next.?.kind == .number) {
            const v = try c.number(next.?) orelse return null;
            const it: Item = .{ .kind = .number, .text = next.?.text, .num = v.negate(), .tok = t };
            return .{ it, i + 2 };
        }
        try c.unknown(t, "'{s}' is not read here", .{t.text});
        return null;
    }

    /// The value of a number token or a numeric `VARIABLE`.
    fn number(c: *Ctx, t: Token) Allocator.Error!?Decimal {
        if (t.kind == .number) return Decimal.parse(t.text) orelse {
            try c.unsupported(t, "'{s}' is not an exact number", .{t.text});
            return null;
        };
        if (t.kind == .word) if (c.vars.get(try c.lower(t.text))) |v| return v;
        try c.unsupported(t, "'{s}' is not a number or a numeric VARIABLE", .{t.text});
        return null;
    }

    fn word(c: *Ctx, s: []const u8) Allocator.Error!ir.Value {
        return .{ .name = try c.graph().intern(c.arena, s) };
    }

    fn lenValue(um: Decimal) ir.Value {
        return .{ .len = .{ .um = um } };
    }

    /// The single constraint of `p` that follows no keyword, as (cmp, value).
    fn mainCons(c: *Ctx, p: Parsed) Allocator.Error!?struct { Cmp, Decimal } {
        var found: ?Item = null;
        for (p.items, 0..) |it, i| {
            if (it.kind != .cons) continue;
            const owned = i > 0 and p.items[i - 1].kind == .keyword and takesCons(
                p.items[i - 1].text,
            );
            const second = i > 0 and p.items[i - 1].kind == .cons;
            if (owned) continue;
            if (second or found != null) {
                try c.unsupported(it.tok, "{s}: a range or second constraint is not read", .{p.kw});
                return null;
            }
            found = it;
        }
        const f = found orelse {
            try c.unsupported(p.kw_tok, "{s}: a constraint (< value) is needed", .{p.kw});
            return null;
        };
        return .{ cmpOf(f.text).?, f.num.? };
    }

    /// Keywords of `p` other than `allowed`, each an `unsupported` row; true if none.
    fn onlyOptions(c: *Ctx, p: Parsed, allowed: []const []const u8) Allocator.Error!bool {
        var ok = true;
        for (p.items) |it| {
            if (it.kind != .keyword) continue;
            const known = for (allowed) |a| {
                if (std.mem.eql(u8, a, it.text)) break true;
            } else false;
            if (known) continue;
            try c.unsupported(it.tok, "{s} ... {s}: this option is not read", .{ p.kw, it.text });
            ok = false;
        }
        return ok;
    }

    fn arity(c: *Ctx, p: Parsed, n: usize, min: usize, max: usize) Allocator.Error!bool {
        if (n >= min and n <= max) return true;
        try c.unsupported(p.kw_tok, "{s} with {d} layers is not read", .{ p.kw, n });
        return false;
    }

    fn layerOp(c: *Ctx, p: Parsed, in: []const NodeId) Allocator.Error!?NodeId {
        const g = c.graph();
        const a = c.arena;
        const kw = p.kw;
        assert(keywords.get(kw).? == .op);
        if (bool_ops.get(kw)) |op| {
            if (!try c.onlyOptions(p, &.{})) return null;
            if (op == .@"or" and in.len == 1) return in[0];
            if (!try c.arity(p, in.len, 2, if (op == .@"or") 8 else 2)) return null;
            const same = (op == .not or op == .xor) and in[0] == in[1];
            if (same) return try g.node(a, .empty, &.{}, &.{});
            return try g.node(a, op, in, &.{});
        }
        if (select_ops.get(kw)) |sel| return c.select(p, in, sel[0], sel[1]);
        if (filter_ops.get(kw)) |f| return c.filter(p, in, f[0], f[1]);
        if (std.mem.eql(u8, kw, "SIZE")) return c.size(p, in);
        const simple = std.StaticStringMap(schema.Op).initComptime(.{
            .{ "COINCIDENT EDGE", .coincident }, .{ "EXTENT", .extent }, .{ "HOLES", .holes },
            .{ "COPY", .ref },                   .{ "MERGE", .ref },     .{ "FLATTEN", .ref },
            .{ "PUSH", .ref },
        });
        const op = simple.get(kw) orelse {
            try c.unsupported(p.kw_tok, "{s} has no canonical operation yet", .{kw});
            return null;
        };
        const n = schema.info(op).inputs_min;
        const want: usize = if (op == .ref) 1 else n;
        if (!try c.onlyOptions(p, &.{}) or !try c.arity(p, in.len, want, want)) return null;
        if (op == .ref) return in[0]; // a copy is the layer itself
        if (op == .extent) try c.row(.warning, .approximated, p.kw_tok, "EXTENT: the box " ++
            "round every layer the run reads, taken as the layout's extent", .{});
        return try g.node(a, op, in, &.{});
    }

    /// `[NOT] INTERACT`, `INSIDE`, `OUTSIDE`, `ENCLOSE`, without a count.
    fn select(
        c: *Ctx,
        p: Parsed,
        in: []const NodeId,
        op: schema.Op,
        negate: bool,
    ) Allocator.Error!?NodeId {
        if (!try c.onlyOptions(p, &.{}) or !try c.arity(p, in.len, 2, 2)) return null;
        for (p.items) |it| if (it.kind == .cons or it.kind == .number) {
            try c.unsupported(it.tok, "{s} with a count is not read", .{p.kw});
            return null;
        };
        assert(in.len == 2);
        const flag: []const Opt = &.{.{ .key = .negate, .value = .{ .flag = true } }};
        return try c.graph().node(c.arena, op, in, if (negate) flag else &.{});
    }

    /// `[NOT] LENGTH` and `[NOT] AREA` with one constraint.
    fn filter(
        c: *Ctx,
        p: Parsed,
        in: []const NodeId,
        op: schema.Op,
        negate: bool,
    ) Allocator.Error!?NodeId {
        const g = c.graph();
        if (!try c.onlyOptions(p, &.{}) or !try c.arity(p, in.len, 1, 1)) return null;
        const cons = try c.mainCons(p) orelse return null;
        const cmp = if (negate) invert(cons[0]) else cons[0];
        if (op == .edge_filter and cmp == .ge and cons[1].isZero()) {
            return try g.node(c.arena, .edges, in, &.{});
        }
        const v: ir.Value = if (op == .with_area) .{ .area = cons[1] } else lenValue(cons[1]);
        assert(in.len == 1);
        return try g.node(c.arena, op, in, &.{
            .{ .key = .value, .value = v },
            .{ .key = .cmp, .value = try c.word(@tagName(cmp)) },
        });
    }

    fn size(c: *Ctx, p: Parsed, in: []const NodeId) Allocator.Error!?NodeId {
        assert(std.mem.eql(u8, p.kw, "SIZE"));
        const g = c.graph();
        if (!try c.onlyOptions(p, &.{ "BY", "UNDEROVER", "OVERUNDER" })) return null;
        if (!try c.arity(p, in.len, 1, 1)) return null;
        const d = p.numAfter("BY") orelse {
            try c.unsupported(p.kw_tok, "SIZE: 'BY value' is needed", .{});
            return null;
        };
        if (!c.size_noted) {
            c.size_noted = true;
            try c.row(.warning, .approximated, p.kw_tok, "SIZE (here and below): corners are " ++
                "kept square; Calibre also cuts back spikes sharper than 45 degrees, which " ++
                "square corners do not say", .{});
        }
        if (p.has("UNDEROVER") or p.has("OVERUNDER")) {
            const op: schema.Op = if (p.has("UNDEROVER")) .open else .close;
            return try g.node(c.arena, op, in, &.{.{ .key = .value, .value = lenValue(d) }});
        }
        return try g.node(c.arena, .size, in, &.{
            .{ .key = .dx, .value = lenValue(d) },
            .{ .key = .dy, .value = lenValue(d) },
            .{ .key = .corner, .value = try c.word("square") },
        });
    }

    /// `INTERNAL`, `EXTERNAL`, `ENCLOSURE`, `RECTANGLE ENCLOSURE`, `OFFGRID`.
    fn check(c: *Ctx, p: Parsed, in: []const NodeId) Allocator.Error!?NodeId {
        assert(keywords.get(p.kw).? == .check);
        const kw = p.kw;
        if (std.mem.eql(u8, kw, "OFFGRID")) return c.offGrid(p, in);
        if (std.mem.eql(u8, kw, "RECTANGLE ENCLOSURE")) return c.rectEnclosure(p, in);
        const op: schema.Op = if (std.mem.eql(u8, kw, "INTERNAL"))
            .width
        else if (std.mem.eql(u8, kw, "EXTERNAL"))
            .space
        else if (std.mem.eql(u8, kw, "ENCLOSURE"))
            .enclose
        else {
            try c.unsupported(p.kw_tok, "{s} has no canonical check yet", .{kw});
            return null;
        };
        const max: usize = if (op == .width) 1 else 2;
        const min: usize = if (op == .enclose) 2 else 1;
        if (!try c.arity(p, in.len, min, max)) return null;
        for (p.items) |it| if (it.kind == .bracket) {
            try c.unsupported(it.tok, "{s}: edge output '[ ]' is not read", .{kw});
            return null;
        };
        const cons = try c.mainCons(p) orelse return null;
        if (cons[0] != .lt and cons[0] != .le) {
            try c.unsupported(p.kw_tok, "{s}: only '<' and '<=' constraints are read", .{kw});
            return null;
        }
        var opts: std.ArrayList(Opt) = .empty;
        try opts.append(c.arena, .{ .key = .value, .value = lenValue(cons[1]) });
        try opts.append(c.arena, .{ .key = .cmp, .value = try c.word(@tagName(cons[0])) });
        try c.checkOptions(p, op, in.len, &opts);
        return try c.graph().node(c.arena, op, in, opts.items);
    }

    /// Calibre's defaults, then what `p`'s keywords change. A keyword not
    /// read is an `unsupported` row; the check is kept without it.
    fn checkOptions(
        c: *Ctx,
        p: Parsed,
        op: schema.Op,
        n_in: usize,
        opts: *std.ArrayList(Opt),
    ) Allocator.Error!void {
        var metric: []const u8 = "euclidean";
        var shielded = false;
        var corner_touch: []const u8 = "ignored";
        var acute: []const u8 = "ignored";
        var zero: []const u8 = "ignored";
        var outside: []const u8 = "ignored";
        var scope: []const u8 = "both";
        var touching = false;
        for (p.items, 0..) |it, i| {
            if (it.kind != .keyword) continue;
            const k = it.text;
            if (std.mem.eql(u8, k, "SQUARE")) {
                metric = "square";
            } else if (std.mem.eql(u8, k, "OPPOSITE")) {
                metric = "projection";
            } else if (std.mem.eql(u8, k, "SINGULAR")) {
                corner_touch = "measured";
            } else if (std.mem.eql(u8, k, "ABUT")) {
                const r = abutRange(p.items[i + 1 ..]);
                if (r.lo < 90 and r.hi > 0) acute = "measured";
                if (r.zero()) {
                    if (op == .enclose) zero = "flagged";
                    if (op == .space and n_in == 2) touching = true;
                }
                if (r.hi > 90 or (r.lo > 0 and r.lo < 90) or (r.hi > 0 and r.hi < 90)) {
                    try c.row(.warning, .approximated, it.tok, "ABUT {s}{d} {s}{d}: read as " ++
                        "acute corners measured; the angles outside 0 to 90 are not kept", .{
                        if (r.lo_incl) ">=" else ">", r.lo, if (r.hi_incl) "<=" else "<", r.hi,
                    });
                }
            } else if (std.mem.eql(u8, k, "EXCLUDE SHIELDED")) {
                const lvl: i64 = if (p.numAfter(k)) |v| v.toInt() orelse 4 else 4;
                if (lvl == 2) try c.unsupported(it.tok, "EXCLUDE SHIELDED 2 is not read", .{});
                shielded = lvl >= 3;
            } else if (std.mem.eql(u8, k, "NOTCH") and op == .space and n_in == 1) {
                scope = "intra";
            } else if (std.mem.eql(u8, k, "SPACE") and op == .space and n_in == 1) {
                scope = "inter";
            } else if (std.mem.eql(u8, k, "OUTSIDE ALSO") and op == .enclose) {
                outside = "flagged";
            } else if (std.mem.eql(u8, k, "REGION")) {
                try c.row(.info, .approximated, it.tok, "REGION: markers are polygons " ++
                    "instead of edge pairs; the same places are flagged", .{});
            } else {
                try c.unsupported(it.tok, "{s} ... {s}: this option is not read; the check " ++
                    "is kept without it", .{ p.kw, k });
            }
        }
        const a = c.arena;
        try opts.append(a, .{ .key = .metric, .value = try c.word(metric) });
        try opts.append(a, .{ .key = .angled, .value = try c.word("normal") });
        try opts.append(a, .{ .key = .shielded, .value = .{ .flag = shielded } });
        try opts.append(a, .{ .key = .corner_touch, .value = try c.word(corner_touch) });
        try opts.append(a, .{ .key = .acute, .value = try c.word(acute) });
        if (op == .enclose) {
            try opts.append(a, .{ .key = .zero_enclosure, .value = try c.word(zero) });
            try opts.append(a, .{ .key = .outside, .value = try c.word(outside) });
        }
        if (op == .space and n_in == 1) try opts.append(
            a,
            .{ .key = .scope, .value = try c.word(scope) },
        );
        if (touching) try opts.append(a, .{ .key = .touching_illegal, .value = .{ .flag = true } });
        assert(opts.items.len >= 7);
    }

    /// `RECTANGLE ENCLOSURE a b GOOD 0 d 0 d` (each value optionally
    /// followed by a metric): b encloses a by d on two opposite sides.
    fn rectEnclosure(c: *Ctx, p: Parsed, in: []const NodeId) Allocator.Error!?NodeId {
        assert(std.mem.eql(u8, p.kw, "RECTANGLE ENCLOSURE"));
        if (!try c.arity(p, in.len, 2, 2)) return null;
        const good = p.index("GOOD") orelse return c.rectNo(p);
        var vals: [4]Decimal = undefined;
        var metrics: [4][]const u8 = @splat("euclidean");
        var n: usize = 0;
        for (p.items[good + 1 ..]) |it| {
            if (it.kind == .number and n < 4) {
                vals[n] = it.num.?;
                n += 1;
            } else if (it.kind == .keyword and n > 0 and std.mem.eql(u8, it.text, "OPPOSITE")) {
                metrics[n - 1] = "projection";
            } else if (it.kind == .keyword and n > 0 and std.mem.eql(u8, it.text, "SQUARE")) {
                metrics[n - 1] = "square";
            } else return c.rectNo(p);
        }
        if (n != 4 or !vals[0].eql(vals[2]) or !vals[1].eql(vals[3])) return c.rectNo(p);
        if (!std.mem.eql(u8, metrics[0], metrics[2]) or !std.mem.eql(u8, metrics[1], metrics[3])) {
            return c.rectNo(p);
        }
        if (!vals[0].isZero() and !vals[1].isZero()) return c.rectNo(p);
        const k: usize = if (vals[0].isZero()) 1 else 0;
        if (vals[k].isZero()) return c.rectNo(p);
        try c.row(.warning, .approximated, p.kw_tok, "RECTANGLE ENCLOSURE: read as an " ++
            "enclosure on two opposite sides; Calibre also flags every inner shape that is " ++
            "not a rectangle", .{});
        const a = c.arena;
        return try c.graph().node(a, .enclose, in, &.{
            .{ .key = .value, .value = lenValue(vals[k]) },
            .{ .key = .cmp, .value = try c.word("lt") },
            .{ .key = .directional, .value = .{ .flag = true } },
            .{ .key = .metric, .value = try c.word(metrics[k]) },
            .{ .key = .angled, .value = try c.word("normal") },
            .{ .key = .shielded, .value = .{ .flag = false } },
            .{ .key = .corner_touch, .value = try c.word("ignored") },
            .{ .key = .acute, .value = try c.word("ignored") },
            .{ .key = .zero_enclosure, .value = try c.word("flagged") },
            .{ .key = .outside, .value = try c.word("ignored") },
        });
    }

    fn rectNo(c: *Ctx, p: Parsed) Allocator.Error!?NodeId {
        try c.unsupported(p.kw_tok, "RECTANGLE ENCLOSURE: only 'GOOD 0 d 0 d' " ++
            "(or 'GOOD d 0 d 0'), " ++
            "each value with at most a metric, is read", .{});
        return null;
    }

    fn offGrid(c: *Ctx, p: Parsed, in: []const NodeId) Allocator.Error!?NodeId {
        assert(std.mem.eql(u8, p.kw, "OFFGRID"));
        if (!try c.onlyOptions(p, &.{}) or !try c.arity(p, in.len, 1, 1)) return null;
        var nums: [2]i64 = undefined;
        var n: usize = 0;
        for (p.items) |it| if (it.kind == .number) {
            if (n == 2) return c.offNo(p);
            nums[n] = it.num.?.toInt() orelse return c.offNo(p);
            n += 1;
        };
        if (n == 0) return c.offNo(p);
        if (n == 2 and nums[0] != nums[1]) return c.offNo(p);
        if (nums[0] <= 0 or nums[0] > std.math.maxInt(i32)) return c.offNo(p);
        const grid: Length = if (c.use_db_precision)
            .{ .um = Decimal.zero, .dbu = Decimal.fromInt(nums[0]) }
        else
            .{ .um = Decimal.fromInt(nums[0]).mul(c.rules.dbu_nm).?.shift(-3) };
        return try c.graph().node(
            c.arena,
            .off_grid,
            in,
            &.{.{ .key = .value, .value = .{ .len = grid } }},
        );
    }

    fn offNo(c: *Ctx, p: Parsed) Allocator.Error!?NodeId {
        try c.unsupported(p.kw_tok, "OFFGRID: only one grid (or two equal ones) in " ++
            "database units is read", .{});
        return null;
    }

    // ---- switches ----

    /// The switches `#IFDEF`/`#DEFINE` name, with their values and defaults.
    fn switches(c: *Ctx) Allocator.Error!void {
        assert(c.rules.switches.items.len <= c.doc.guards.len + c.doc.defines.len);
        for (c.doc.guards) |gd| _ = try c.switchOf(gd.name);
        for (c.doc.defines) |d| _ = try c.switchOf(d.name);
        for (c.rules.switches.items) |*s| {
            for (c.doc.defines) |d| {
                if (!stmts.eqlWord(c.graph().str(s.name), d.name)) continue;
                const v = if (d.undefine) "undefined" else d.value orelse "defined";
                s.default = try c.valueName(s.*, v);
                const before = for (c.doc.guards) |gd| {
                    if (stmts.eqlWord(gd.name, d.name) and gd.line < d.line) break true;
                } else false;
                if (before or d.guard != .none) try c.report.add(
                    .warning,
                    .assumed,
                    d.line,
                    "#DEFINE {s}: taken as the switch's value for the whole deck",
                    .{d.name},
                );
                break;
            }
        }
    }

    fn valueName(c: *Ctx, s: ir.Switch, v: []const u8) Allocator.Error!ir.Name {
        for (s.values) |x| if (stmts.eqlWord(c.graph().str(x), v)) return x;
        return c.graph().intern(c.arena, v);
    }

    /// The switch named `name` (case-insensitive), made with every value
    /// the deck tests or defines for it.
    fn switchOf(c: *Ctx, name: []const u8) Allocator.Error!*ir.Switch {
        assert(name.len > 0);
        for (c.rules.switches.items) |*s| if (stmts.eqlWord(c.graph().str(s.name), name)) return s;
        var values: std.ArrayList(ir.Name) = .empty;
        try values.append(c.arena, try c.graph().intern(c.arena, "undefined"));
        try values.append(c.arena, try c.graph().intern(c.arena, "defined"));
        const lists = [_][]const ?[]const u8{ try c.guardValues(name), try c.defineValues(name) };
        for (lists) |l| for (l) |v| {
            const text = v orelse continue;
            const have = for (values.items) |x| {
                if (stmts.eqlWord(c.graph().str(x), text)) break true;
            } else false;
            if (!have) try values.append(c.arena, try c.graph().intern(c.arena, text));
        };
        try c.rules.switches.append(c.arena, .{
            .name = try c.graph().intern(c.arena, name),
            .values = values.items,
            .default = values.items[0],
        });
        return &c.rules.switches.items[c.rules.switches.items.len - 1];
    }

    fn guardValues(c: *Ctx, name: []const u8) Allocator.Error![]const ?[]const u8 {
        var out: std.ArrayList(?[]const u8) = .empty;
        for (c.doc.guards) |gd| if (stmts.eqlWord(gd.name, name)) try out.append(c.arena, gd.value);
        return out.items;
    }

    fn defineValues(c: *Ctx, name: []const u8) Allocator.Error![]const ?[]const u8 {
        var out: std.ArrayList(?[]const u8) = .empty;
        for (c.doc.defines) |d| if (stmts.eqlWord(d.name, name)) try out.append(c.arena, d.value);
        return out.items;
    }

    /// The conditions of guard `id`: per switch, the values its chain of
    /// `#IFDEF` branches allows. A switch whose every value is allowed is left out.
    pub fn condsOf(c: *Ctx, id: stmts.GuardId) Allocator.Error![]const ir.Cond {
        var out: std.ArrayList(ir.Cond) = .empty;
        var masks: std.ArrayList(u64) = .empty;
        var cur = id;
        var steps: u32 = 0;
        while (cur != .none) : (steps += 1) {
            assert(steps < c.doc.guards.len + 1);
            const gd = c.doc.guards[@backingInt(cur)];
            const s = try c.switchOf(gd.name);
            const i = for (out.items, 0..) |cd, k| {
                if (cd.name == s.name) break k;
            } else blk: {
                try out.append(c.arena, .{ .name = s.name, .values = &.{} });
                try masks.append(c.arena, std.math.maxInt(u64));
                break :blk out.items.len - 1;
            };
            masks.items[i] &= c.guardMask(s.*, gd);
            cur = gd.parent;
        }
        var kept: std.ArrayList(ir.Cond) = .empty;
        for (out.items, masks.items) |cd, m| {
            const s = for (c.rules.switches.items) |x| {
                if (x.name == cd.name) break x;
            } else unreachable;
            const all = (@as(u64, 1) << @intCast(s.values.len)) - 1;
            if (m & all == all) continue;
            var vals: std.ArrayList(ir.Name) = .empty;
            for (s.values, 0..) |v, k| if (((m >> @intCast(k)) & 1) == 1)
                try vals.append(c.arena, v);
            try kept.append(c.arena, .{ .name = cd.name, .values = vals.items });
        }
        return kept.items;
    }

    /// The values of `s` for which branch `gd` is taken, as a bit mask.
    fn guardMask(c: *Ctx, s: ir.Switch, gd: stmts.Guard) u64 {
        assert(s.values.len <= 64);
        var m: u64 = 0;
        for (s.values, 0..) |v, k| {
            const text = c.graph().str(v);
            const hit = if (gd.value) |want|
                stmts.eqlWord(text, want)
            else
                !std.mem.eql(u8, text, "undefined");
            if (hit != gd.negate) m |= @as(u64, 1) << @intCast(k);
        }
        return m;
    }
};

const Range = struct {
    lo: i64,
    lo_incl: bool,
    hi: i64,
    hi_incl: bool,

    /// Abutting edges (angle 0) are in the range.
    fn zero(r: Range) bool {
        return r.lo == 0 and r.lo_incl;
    }
};

/// The angle range of `ABUT` from the constraints that follow it; with
/// none, every angle from 0 to 180. A single `< a` means `>= 0 < a`.
fn abutRange(after: []const Item) Range {
    var r: Range = .{ .lo = 0, .lo_incl = true, .hi = 180, .hi_incl = false };
    for (after[0..@min(2, after.len)]) |it| {
        if (it.kind != .cons) break;
        const v = it.num.?.toInt() orelse 0;
        switch (cmpOf(it.text).?) {
            .lt, .le => |k| r = .{ .lo = r.lo, .lo_incl = r.lo_incl, .hi = v, .hi_incl = k == .le },
            .gt, .ge => |k| r = .{ .lo = v, .lo_incl = k == .ge, .hi = r.hi, .hi_incl = r.hi_incl },
            .eq => return .{ .lo = v, .lo_incl = true, .hi = v, .hi_incl = true },
            .ne => {},
        }
    }
    assert(r.hi <= 180 or after.len > 0);
    return r;
}

/// Keywords whose constraint follows them (not the operation's).
fn takesCons(kw: []const u8) bool {
    const owners = [_][]const u8{
        "ABUT",          "PROJECTING", "ACUTE ALSO",  "ACUTE ONLY", "OBTUSE ALSO",
        "OBTUSE ONLY",   "ANGLED",     "WITH LENGTH", "ASPECT",     "CORNER TO CORNER",
        "SINGULAR ONLY",
    };
    for (owners) |o| if (std.mem.eql(u8, o, kw)) return true;
    return false;
}

/// The index of the bracket closing `tokens[open]`.
fn closing(tokens: []const Token, open: usize) ?usize {
    const o = tokens[open].text;
    const cl: []const u8 = if (o[0] == '(') ")" else "]";
    var depth: u32 = 0;
    for (tokens[open..], open..) |t, i| {
        if (t.kind != .symbol) continue;
        if (std.mem.eql(u8, t.text, o)) depth += 1;
        if (std.mem.eql(u8, t.text, cl)) {
            depth -= 1;
            if (depth == 0) return i;
        }
    }
    return null;
}

// ---- tests ----

const test_deck =
    \\LAYOUT USE DATABASE PRECISION YES
    \\layer nwell 3
    \\layer metal1 11
    \\LAYER MAP 68 DATATYPE 20 1000
    \\LAYER met1 1000
    \\gate = poly AND active
    \\layer poly 9
    \\layer active 1
    \\L111 = SIZE metal1 BY 0.045 UNDEROVER
    \\L113 = COINCIDENT EDGE metal1 (L111 AND metal1)
    \\L114 = LENGTH L113 >= 0.3
    \\Metal1.5 {
    \\@Minimum spacing = 0.09
    \\EXTERNAL L114 < 0.09
    \\}
    \\Poly.3 { @ext
    \\ ENC active poly < 0.05 ABUT < 90 SINGULAR }
    \\Metal1.3 {
    \\RECTANGLE ENCLOSURE poly metal1
    \\GOOD 0.00 0.035 OPPOSITE 0.00 0.035 OPPOSITE
    \\}
    \\Grid.1 { OFFGRID nwell 5 5 }
    \\#IFDEF FULL
    \\Well.1 { AND nwell met1 }
    \\#ENDIF
    \\CONNECT metal1 poly BY gate
;

test "FreePDK45-style deck: layers, derivations, checks, defaults" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var report: ir.Report = .init(arena);
    const src = test_deck;
    const rules = try read(arena, src, .{}, &report);
    const g = &rules.graph;
    try std.testing.expectEqual(@as(usize, 5), rules.checks.items.len);
    const sp = rules.checks.items[0];
    try std.testing.expectEqualStrings("Metal1.5", sp.id);
    try std.testing.expectEqual(schema.Op.space, g.opOf(sp.expr));
    try std.testing.expectEqualStrings("both", g.str(g.opt(sp.expr, .scope).?.name));
    try std.testing.expectEqual(false, g.opt(sp.expr, .shielded).?.flag);
    const enc = rules.checks.items[1].expr;
    try std.testing.expectEqualStrings("measured", g.str(g.opt(enc, .acute).?.name));
    try std.testing.expectEqualStrings("flagged", g.str(g.opt(enc, .zero_enclosure).?.name));
    try std.testing.expectEqualStrings("measured", g.str(g.opt(enc, .corner_touch).?.name));
    const dir = rules.checks.items[2].expr;
    try std.testing.expect(g.opt(dir, .directional).?.flag);
    try std.testing.expectEqualStrings("projection", g.str(g.opt(dir, .metric).?.name));
    const grid = g.opt(rules.checks.items[3].expr, .value).?.len;
    try std.testing.expect(grid.dbu.eql(Decimal.fromInt(5)));
    const well = rules.checks.items[4];
    try std.testing.expectEqual(@as(usize, 1), well.condition.len);
    try std.testing.expectEqualStrings("FULL", g.str(well.condition[0].name));
    try std.testing.expectEqual(@as(usize, 1), rules.connects.items.len);
    const met1 = for (rules.layers.items) |l| {
        if (std.mem.eql(u8, g.str(l.name), "met1")) break l;
    } else return error.TestUnexpectedResult;
    try std.testing.expectEqual(schema.Op.gds, g.opOf(met1.expr));
    for (report.entries.items) |e| try std.testing.expect(e.severity != .@"error");
    try std.testing.expectEqual(@as(usize, 1), rules.switches.items.len);
    try std.testing.expectEqualStrings("undefined", g.str(rules.switches.items[0].default));
}

fn writeText(arena: Allocator, rules: *const ir.Rules, report: *ir.Report) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    try write(arena, rules, .{}, &out.writer, report);
    return out.written();
}

fn jsonText(arena: Allocator, rules: *const ir.Rules) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    try @import("../rules_json.zig").write(&out.writer, rules);
    return out.written();
}

test "written back, the deck reads as the same rules, and writes the same bytes" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var report: ir.Report = .init(arena);
    const first = try read(arena, test_deck, .{}, &report);
    const text = try writeText(arena, &first, &report);
    const again = try read(arena, text, .{}, &report);
    for ([_]ir.Rules{ first, again }) |r| for (r.checks.items) |*c| {
        c.file = "";
        c.line = 0;
    };
    try std.testing.expectEqualStrings(try jsonText(arena, &first), try jsonText(arena, &again));
    try std.testing.expectEqualStrings(text, try writeText(arena, &again, &report));
    try std.testing.expect(std.mem.indexOf(u8, text, "#IFDEF FULL\nWell.1 {") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "ABUT < 90 SINGULAR") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "LAYER MAP 68 DATATYPE 20 1000") != null);
    for (report.entries.items) |e| try std.testing.expect(e.severity != .@"error");
}

test "an unset option is written to flag at least as much, with one row per rule and key" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var report: ir.Report = .init(arena);
    const doc =
        \\{"format":"layoutrack-rules","version":1,"dbu_nm":1,
        \\"layers":[{"name":"met1","expr":["gds",68,20],"purpose":"","aliases":[]}],
        \\"checks":[{"id":"m1.2","stage":"drc","message":"",
        \\"expr":["space","met1",{"value":"0.14","cmp":"lt"}],"condition":[]}]}
    ;
    const rules = (try @import("../rules_json.zig").parse(arena, doc, &report)).?;
    const text = try writeText(arena, &rules, &report);
    const want = "EXTERNAL met1 < 0.14 ABUT < 90 SINGULAR";
    try std.testing.expect(std.mem.indexOf(u8, text, want) != null);
    var assumed: usize = 0;
    for (report.entries.items) |e| if (e.code == .assumed) {
        assumed += 1;
    };
    try std.testing.expectEqual(@as(usize, 4), assumed); // metric, shielded, corner, acute
}

test "a check of each kind with only its required options gives rows, not a panic" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var report: ir.Report = .init(arena);
    const doc =
        \\{"format":"layoutrack-rules","version":1,"dbu_nm":1,"layers":[
        \\{"name":"a","expr":["gds",1,0],"purpose":"","aliases":[]},
        \\{"name":"b","expr":["gds_any",2],"purpose":"","aliases":[]},
        \\{"name":"s","expr":["size","a"],"purpose":"","aliases":[]},
        \\{"name":"f","expr":["with_area","a",{"value":"1"}],"purpose":"","aliases":[]}],
        \\"checks":[
        \\{"id":"w","stage":"drc","message":"","expr":["width","a",{"value":"0.1"}]},
        \\{"id":"s1","stage":"drc","message":"","expr":["space","a",{"value":"0.1"}]},
        \\{"id":"s2","stage":"drc","message":"","expr":["space","a","b",{"value":"0.1"}]},
        \\{"id":"e","stage":"drc","message":"","expr":["enclose","a","b",{"value":"0.1"}]},
        \\{"id":"d","stage":"drc","message":"",
        \\"expr":["enclose","a","b",{"value":"0.1","directional":true}]},
        \\{"id":"ar","stage":"drc","message":"","expr":["area","a",{"value":"1"}]},
        \\{"id":"g","stage":"drc","message":"","expr":["off_grid","a",{"value":"0.005"}]},
        \\{"id":"an","stage":"drc","message":"","expr":["angle","a",{"value":45}]},
        \\{"id":"r","stage":"drc","message":"","expr":["rect_only","a"]},
        \\{"id":"m","stage":"drc","message":"","expr":["max_width","a",{"value":"0"}]},
        \\{"id":"nov","stage":"drc","message":"","expr":["width","a"]},
        \\{"id":"sz","stage":"drc","message":"","expr":["width","s",{"value":"0.1"}]},
        \\{"id":"fl","stage":"drc","message":"","expr":["width","f",{"value":"0.1"}]},
        \\{"id":"x","stage":"drc","message":"","expr":["extend","a","b",{"value":"0.1"}]}]}
    ;
    const rules = (try @import("../rules_json.zig").parse(arena, doc, &report)).?;
    // `nov` (a width with no value, a REQUIRED option) is refused when the rules are read.
    try std.testing.expectEqual(@as(usize, 13), rules.checks.items.len);
    const text = try writeText(arena, &rules, &report);
    try std.testing.expect(std.mem.indexOf(u8, text, "INTERNAL a < 0.1") != null);
    var invalid: usize = 0;
    var assumed: usize = 0;
    for (report.entries.items) |e| {
        if (e.code == .invalid) invalid += 1;
        const cmp_row = std.mem.indexOf(u8, e.message, "cmp unset") != null;
        if (e.code == .assumed and cmp_row) assumed += 1;
    }
    // nov: no value, refused on reading; sz: size without dx, refused by the writer. The checks
    // with no `cmp` (an OPTIONAL option) reach the writer, which says what it assumed.
    try std.testing.expectEqual(@as(usize, 2), invalid);
    try std.testing.expect(assumed >= 4);
}

test "a TVF file is left for phase 5b" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var report: ir.Report = .init(arena_state.allocator());
    const rules = try read(arena_state.allocator(), "#!tvf\ntvf::VERBATIM {x}\n", .{}, &report);
    try std.testing.expectEqual(@as(usize, 0), rules.checks.items.len);
    try std.testing.expectEqual(schema.Code.deferred, report.entries.items[0].code);
    try std.testing.expect(std.mem.indexOf(u8, report.entries.items[0].message, "5b") != null);
}

// ---- writer ----

/// What this dialect reads and writes, and why it leaves out the rest.
pub const caps: caps_mod.Caps = .{
    .read = .{
        .checks = &.{ .width, .space, .enclose, .area, .off_grid, .antenna, .density },
        .ops = &.{
            .ref,    .gds,     .gds_any,  .extent, .empty,      .unsupported, .@"and",
            .@"or",  .not,     .xor,      .size,   .open,       .close,       .interacting,
            .inside, .outside, .covering, .edges,  .coincident, .edge_filter, .with_area,
            .holes,
        },
        .options = &.{
            .value,  .cmp,          .metric,         .angled,  .shielded,         .corner_touch,
            .acute,  .scope,        .zero_enclosure, .outside, .touching_illegal, .directional,
            .negate, .dx,           .dy,             .corner,  .layer,            .datatype,
            .diode,  .diode_credit, .window,         .step,
        },
        .stages = &.{ .drc, .lvs, .antenna, .density },
    },
    .write = .{
        .checks = &.{
            .width,     .space,     .enclose,   .area,    .off_grid, .angle,
            .rect_only, .max_width, .edge_rule, .antenna, .density,  .tap_distance,
        },
        .ops = &.{
            .ref,      .gds,      .gds_any, .extent,     .empty,       .@"and",      .@"or",
            .not,      .xor,      .size,    .open,       .close,       .interacting, .inside,
            .outside,  .covering, .edges,   .coincident, .edge_filter, .with_area,   .holes,
            .extended, .boundary,
        },
        .options = &.{
            .inward,          .outward,         .at_start,     .at_end,
            .value,           .cmp,             .metric,       .angled,
            .shielded,        .corner_touch,    .acute,        .scope,
            .zero_enclosure,  .outside,         .touching_ok,  .touching_illegal,
            .absence_ok,      .absence_illegal, .directional,  .negate,
            .dx,              .dy,              .corner,       .bend_illegal,
            .horizon,         .four_way,        .ok_types,     .corner_types,
            .corner_distance, .diode,           .diode_credit, .window,
            .step,
        },
        .stages = &.{ .drc, .lvs, .antenna, .density },
    },
    .reasons = &.{
        .{ .construct = "squares_grid", .why = "contact cuts a tool generates itself are not " ++
            "in the layout Calibre checks" },
        .{ .construct = "unsupported", .why = "the source step has no canonical form" },
        .{ .construct = "extend", .why = "extension rules have no SVRF form measured yet" },
        .{ .construct = "overlap", .why = "exact overlap per cell instance has no SVRF form" },
        .{ .construct = "surround_ok", .why = "not measured on Calibre yet" },
        .{ .construct = "corner_ok", .why = "not measured on Calibre yet" },
        .{ .construct = "wide_width", .why = "not measured on Calibre yet" },
        .{ .construct = "grow_min", .why = "Magic's grow-min is a tile algorithm; SVRF has no " ++
            "operation that sizes each tile of a shape to a minimum" },
        .{ .construct = "bridge", .why = "Magic's bridge is a tile algorithm; SVRF has no " ++
            "operation that fills the box between two corners" },
        .{ .construct = "plane", .why = "a plane-limited edge rule has no SVRF form measured" },
    },
};

/// `rules` as an SVRF deck on `w`. A rule it cannot say is a comment and an
/// `unsupported` row; the rest is still written. The same rules and options
/// give the same bytes.
pub fn write(
    arena: Allocator,
    rules: *const ir.Rules,
    opts: write_mod.Options,
    w: *std.Io.Writer,
    report: *ir.Report,
) write_mod.Error!void {
    var c = try W.init(arena, rules, opts, w, report);
    try c.header();
    try c.layers();
    try c.connects();
    if (c.lvsOnly()) try lvs.body(&c) else {
        try c.checks();
        const lvs_rows = rules.devices.items.len + rules.compare.items.len;
        if (lvs_rows > 0) try write_mod.row(report, .info, .skipped, "", "{d} devices and " ++
            "compare settings belong to the LVS stage: write with stages=(\"lvs\",)", .{lvs_rows});
    }
    assert(c.names.count() >= rules.layers.items.len);
}

/// Why a rule is not written: `invalid` when the rules themselves lack a
/// required option, else `unsupported`.
const Why = struct { construct: []const u8, reason: []const u8, code: schema.Code = .unsupported };

/// Option keys the writer fills when the source left them unset: the value
/// written and why it is the closest to the canonical intent.
const unset_keys = [_]struct { Key, []const u8, []const u8 }{
    .{ .cmp, "lt", "`<`, the strict form every measured tool uses" },
    .{ .metric, "euclidean", "Euclidean, the metric every measured tool defaults to" },
    .{ .shielded, "false", "unshielded, which flags at least as much" },
    .{ .corner_touch, "measured", "flagged, which flags at least as much" },
    .{ .acute, "measured", "measured, which flags at least as much" },
    .{ .zero_enclosure, "flagged", "flagged, which flags at least as much" },
};

pub const W = struct {
    arena: Allocator,
    rules: *const ir.Rules,
    g: *const ir.Graph,
    opts: write_mod.Options,
    w: *std.Io.Writer,
    report: *ir.Report,
    /// SVRF name of each canonical layer.
    names: std.AutoArrayHashMapUnmanaged(ir.Name, []const u8) = .empty,
    /// Expression of each canonical layer.
    layer_expr: std.AutoHashMapUnmanaged(ir.Name, NodeId) = .empty,
    /// SVRF names taken, lower case.
    taken: std.StringHashMapUnmanaged(void) = .empty,
    /// Original layers: a `gds`/`gds_any` node → its SVRF name and layer number.
    originals: std.AutoArrayHashMapUnmanaged(NodeId, Original) = .empty,
    next_target: i64 = 1000,
    /// `<rule id> <key>` of each unset option already reported.
    unset: std.StringHashMapUnmanaged(void) = .empty,
    memo: std.AutoHashMapUnmanaged(NodeId, ?Why) = .empty,

    const Original = struct { name: []const u8, number: i64, declared: bool = false };

    fn init(
        arena: Allocator,
        rules: *const ir.Rules,
        opts: write_mod.Options,
        w: *std.Io.Writer,
        report: *ir.Report,
    ) Allocator.Error!W {
        var c: W = .{
            .arena = arena,
            .rules = rules,
            .g = &rules.graph,
            .opts = opts,
            .w = w,
            .report = report,
        };
        for (rules.layers.items) |l| {
            try c.layer_expr.put(arena, l.name, l.expr);
            try c.names.put(arena, l.name, try c.fresh(c.g.str(l.name)));
        }
        for (rules.layers.items) |l| try c.claimOriginal(l.expr, c.names.get(l.name).?);
        assert(
            c.names.count() == rules.layers.items.len or rules.layers.items.len > c.names.count(),
        );
        return c;
    }

    /// A name SVRF reads back as `want`'s own when it can: only letters,
    /// digits, `_` and `.`, a letter first, no keyword, unique ignoring case.
    fn fresh(c: *W, want: []const u8) Allocator.Error![]const u8 {
        var b: std.ArrayList(u8) = .empty;
        for (want) |ch| try b.append(
            c.arena,
            if (std.ascii.isAlphanumeric(ch) or ch == '_' or ch == '.') ch else '_',
        );
        if (b.items.len == 0 or !std.ascii.isAlphabetic(
            b.items[0],
        )) try b.insertSlice(c.arena, 0, "L_");
        if (isReserved(b.items)) try b.appendSlice(c.arena, "_");
        const base = b.items;
        var name = base;
        var n: u32 = 2;
        while (c.taken.contains(try c.lowerStr(name))) : (n += 1) {
            assert(n < 1 << 20);
            name = try c.arena.print("{s}_{d}", .{ base, n });
        }
        try c.taken.put(c.arena, try c.lowerStr(name), {});
        return name;
    }

    fn lowerStr(c: *W, s: []const u8) Allocator.Error![]const u8 {
        return std.ascii.allocLowerString(c.arena, s);
    }

    /// A layer whose expression is an original layer names it.
    fn claimOriginal(c: *W, e: NodeId, name: []const u8) Allocator.Error!void {
        const op = c.g.opOf(e);
        if (op != .gds and op != .gds_any) return;
        if (c.originals.contains(e)) return;
        try c.originals.put(c.arena, e, .{ .name = name, .number = try c.numberOf(e) });
    }

    /// The SVRF layer number of an original layer: its GDS layer for
    /// `gds_any`, else a `LAYER MAP` target above every GDS layer used.
    pub fn numberOf(c: *W, e: NodeId) Allocator.Error!i64 {
        const n = c.g.opt(e, .layer).?.int;
        if (c.g.opOf(e) == .gds_any) return n;
        if (c.next_target == 1000) {
            var max: i64 = 999;
            for (c.g.ops.items, 0..) |op, i| {
                if (op != .gds and op != .gds_any) continue;
                max = @max(max, c.g.opt(@fromBackingInt(@as(u32, @intCast(i))), .layer).?.int);
            }
            c.next_target = max + 1;
        }
        c.next_target += 1;
        return c.next_target - 1;
    }

    /// The SVRF name of original layer `e`, made the first time it is met.
    fn original(c: *W, e: NodeId) Allocator.Error!Original {
        if (c.originals.get(e)) |o| return o;
        const l = c.g.opt(e, .layer).?.int;
        const want = if (c.g.opOf(e) == .gds)
            try c.arena.print("gds{d}_{d}", .{ l, c.g.opt(e, .datatype).?.int })
        else
            try c.arena.print("gds{d}", .{l});
        const o: Original = .{ .name = try c.fresh(want), .number = try c.numberOf(e) };
        try c.originals.put(c.arena, e, o);
        return o;
    }

    fn header(c: *W) write_mod.Error!void {
        try c.w.writeAll(
            \\// SVRF rule deck written by LayoutRack from canonical rules.
            \\// Include it from a rule file that names the layout (LAYOUT PATH, LAYOUT PRIMARY,
            \\// LAYOUT SYSTEM) and the results database. Every check states its options;
            \\// rules that could not be written are comments marked "unsupported", and the
            \\// translation report says why.
            \\LAYOUT USE DATABASE PRECISION YES
            \\
        );
        if (precisionOf(c.rules.dbu_nm)) |p| {
            try c.w.print("PRECISION {d}\n", .{p});
        } else try write_mod.row(c.report, .warning, .unsupported, "", "dbu {f} nm is not a " ++
            "whole number of database units per micron; PRECISION is left to the layout", .{
            c.rules.dbu_nm,
        });
        for (c.rules.switches.items) |s| {
            if (!c.switchUsed(s.name)) continue;
            var value = c.g.str(s.default);
            for (c.opts.switches) |o| if (std.mem.eql(u8, o.name, c.g.str(s.name))) {
                value = o.value;
            };
            if (std.mem.eql(u8, value, "undefined")) continue;
            if (std.mem.eql(u8, value, "defined")) {
                try c.w.print("#DEFINE {s}\n", .{c.g.str(s.name)});
            } else try c.w.print("#DEFINE {s} {f}\n", .{ c.g.str(s.name), Quoted{ .s = value } });
        }
        assert(c.w.buffered().len > 0 or c.w.end >= 0);
    }

    /// True when the deck is the LVS stage alone: connections of every kind, devices and
    /// compare settings, no checks.
    fn lvsOnly(c: *const W) bool {
        const s = c.opts.stages orelse return false;
        return s.len == 1 and s[0] == .lvs;
    }

    fn switchUsed(c: *W, name: ir.Name) bool {
        for (c.rules.checks.items) |chk| for (chk.condition) |cd| if (cd.name == name) return true;
        return false;
    }

    /// Every layer that can be written; one that cannot is a comment.
    fn layers(c: *W) write_mod.Error!void {
        var skipped: u32 = 0;
        var first: []const u8 = "";
        for (c.rules.layers.items) |l| {
            const name = c.names.get(l.name).?;
            if (try c.nodeWhy(l.expr, 0)) |why| {
                try c.w.print(
                    "// {s}: not written: {s}: {s}\n",
                    .{ name, why.construct, why.reason },
                );
                if (skipped == 0) first = name;
                skipped += 1;
                continue;
            }
            if (try c.layerStatement(l.expr, name)) continue;
            try c.w.print("{s} = ", .{name});
            // A derivation is an operation: another layer's name alone is a COPY.
            if (c.g.opOf(l.expr) == .ref) try c.w.writeAll("COPY ");
            try c.expr(l.expr, 0, .top);
            try c.w.writeByte('\n');
        }
        if (skipped > 0) try write_mod.row(c.report, .info, .skipped, "", "{d} layers (first " ++
            "'{s}') could not be written; the rules that use them say so", .{ skipped, first });
        // Originals met only inside expressions.
        for (c.originals.keys(), c.originals.values()) |e, *o| {
            if (o.declared) continue;
            try c.declare(e, o);
        }
        assert(c.originals.count() >= 0);
    }

    /// `LAYER name n...` (after its `LAYER MAP` rows) for a layer that is
    /// one original layer or a union of them. False for any other layer.
    fn layerStatement(c: *W, e: NodeId, name: []const u8) write_mod.Error!bool {
        const op = c.g.opOf(e);
        const parts: []const NodeId = switch (op) {
            .gds, .gds_any => &.{e},
            .@"or" => c.g.inputsOf(e),
            else => return false,
        };
        for (parts) |p| {
            const pop = c.g.opOf(p);
            if (pop != .gds and pop != .gds_any) return false;
        }
        var nums: std.ArrayList(i64) = .empty;
        for (parts) |p| {
            const o = try c.original(p);
            try c.mapRow(p, o.number);
            try nums.append(c.arena, o.number);
        }
        try c.w.print("LAYER {s}", .{name});
        for (nums.items) |n| try c.w.print(" {d}", .{n});
        try c.w.writeByte('\n');
        if (parts.len == 1) c.originals.getPtr(e).?.declared = std.mem.eql(
            u8,
            c.originals.get(e).?.name,
            name,
        ) or c.originals.get(e).?.declared;
        assert(nums.items.len == parts.len);
        return true;
    }

    fn mapRow(c: *W, e: NodeId, number: i64) write_mod.Error!void {
        if (c.g.opOf(e) != .gds) return;
        const o = c.originals.getPtr(e).?;
        if (o.declared) return;
        try c.w.print("LAYER MAP {d} DATATYPE {d} {d}\n", .{
            c.g.opt(e, .layer).?.int, c.g.opt(e, .datatype).?.int, number,
        });
        o.declared = true;
        if (!std.mem.eql(u8, o.name, (c.names.get(c.firstOwner(e) orelse return) orelse return))) {
            try c.w.print("LAYER {s} {d}\n", .{ o.name, number });
        }
    }

    fn firstOwner(c: *W, e: NodeId) ?ir.Name {
        for (c.rules.layers.items) |l| if (l.expr == e) return l.name;
        return null;
    }

    fn declare(c: *W, e: NodeId, o: *Original) write_mod.Error!void {
        if (c.g.opOf(e) == .gds) try c.w.print("LAYER MAP {d} DATATYPE {d} {d}\n", .{
            c.g.opt(e, .layer).?.int, c.g.opt(e, .datatype).?.int, o.number,
        });
        try c.w.print("LAYER {s} {d}\n", .{ o.name, o.number });
        o.declared = true;
    }

    const Pos = enum { top, operand };

    /// One layer operation, nested ones in parentheses.
    // tidy: allow-fn(recursion) depth bound: Graph.depth_max, asserted on entry
    fn expr(c: *W, id: NodeId, depth: u32, pos: Pos) write_mod.Error!void {
        assert(depth < ir.Graph.depth_max);
        const g = c.g;
        const ins = g.inputsOf(id);
        const w = c.w;
        const op = g.opOf(id);
        switch (op) {
            .ref => return w.writeAll(c.names.get(g.opt(id, .what).?.name).?),
            .gds, .gds_any => return w.writeAll((try c.original(id)).name),
            // The abutment box is the one rectangle of the boundary layer: its own shapes.
            .boundary => return c.expr(ins[0], depth + 1, pos),
            else => {},
        }
        if (pos == .operand) try w.writeByte('(');
        switch (op) {
            .extent => try w.writeAll("EXTENT"),
            .empty => try w.writeAll("(EXTENT) NOT (EXTENT)"),
            .@"and", .@"or" => {
                // SVRF takes two layers; nest left: ((a AND b) AND c).
                const kw = if (op == .@"and") " AND " else " OR ";
                assert(ins.len >= 2);
                for (2..ins.len) |_| try w.writeByte('(');
                try c.expr(ins[0], depth + 1, .operand);
                for (ins[1..], 1..) |i, k| {
                    if (k >= 2) try w.writeByte(')');
                    try w.writeAll(kw);
                    try c.expr(i, depth + 1, .operand);
                }
            },
            .not, .xor, .interacting, .inside, .outside, .covering, .coincident => {
                try c.expr(ins[0], depth + 1, .operand);
                try w.print(" {s} ", .{binaryKw(op, flagOf(g, id, .negate))});
                try c.expr(ins[1], depth + 1, .operand);
            },
            .size, .open, .close => {
                try w.writeAll("SIZE ");
                try c.expr(ins[0], depth + 1, .operand);
                const d = g.opt(id, if (op == .size) .dx else .value).?.len.um;
                try w.print(" BY {f}{s}", .{ d, switch (op) {
                    .open => " UNDEROVER",
                    .close => " OVERUNDER",
                    else => "",
                } });
            },
            .edges => {
                try w.writeAll("LENGTH ");
                try c.expr(ins[0], depth + 1, .operand);
                try w.writeAll(" >= 0");
            },
            .edge_filter, .with_area => {
                try w.writeAll(if (op == .edge_filter) "LENGTH " else "AREA ");
                try c.expr(ins[0], depth + 1, .operand);
                const cmp = g.opt(id, .cmp) orelse unreachable; // nodeWhy refused it unset
                try w.print(" {s} ", .{cmpSym(g.str(cmp.name))});
                switch (g.opt(id, .value).?) {
                    .len => |l| try l.um.format(w),
                    .area => |a| try a.format(w),
                    else => unreachable,
                }
            },
            .holes => {
                try w.writeAll("HOLES ");
                try c.expr(ins[0], depth + 1, .operand);
            },
            .extended => try c.extendedExpr(id, depth),
            else => unreachable, // nodeWhy refused it
        }
        if (pos == .operand) try w.writeByte(')');
    }

    /// `EXPAND EDGE edges INSIDE BY d OUTSIDE BY d EXTEND BY d`: the area along edges.
    fn extendedExpr(c: *W, id: NodeId, depth: u32) write_mod.Error!void {
        assert(c.g.opOf(id) == .extended);
        try c.w.writeAll("EXPAND EDGE ");
        try c.expr(c.g.inputsOf(id)[0], depth + 1, .operand);
        const sides = [_]struct { Key, []const u8 }{
            .{ .inward, " INSIDE BY " },
            .{ .outward, " OUTSIDE BY " },
            .{ .at_start, " EXTEND BY " },
        };
        for (sides) |s| if (c.g.opt(id, s[0])) |v| {
            if (!v.len.um.isZero()) try c.w.print("{s}{f}", .{ s[1], v.len.um });
        };
    }

    /// Why `id`'s layer cannot be written, or null. Made once per node.
    // tidy: allow-fn(recursion) depth bound: Graph.depth_max, asserted on entry
    fn nodeWhy(c: *W, id: NodeId, depth: u32) Allocator.Error!?Why {
        assert(depth < ir.Graph.depth_max);
        if (c.memo.get(id)) |m| return m;
        const g = c.g;
        const op = g.opOf(id);
        const why: ?Why = switch (op) {
            .ref => if (c.layer_expr.get(g.opt(id, .what).?.name)) |l|
                try c.nodeWhy(l, depth + 1)
            else
                .{ .construct = "ref", .reason = "names no layer" },
            .gds, .gds_any, .extent, .empty => null,
            .size => blk: {
                const dx = (g.opt(id, .dx) orelse break :blk missing("dx")).len;
                const dy = (g.opt(id, .dy) orelse break :blk missing("dy")).len;
                const corner = g.opt(id, .corner) == null or wordIsW(g, id, .corner, "square");
                const unset = "size: corner unset; written with SVRF's own corners (square)";
                if (g.opt(id, .corner) == null) {
                    try write_mod.row(c.report, .warning, .assumed, "", unset, .{});
                }
                const ok = dx.eql(dy) and dx.plain() and corner;
                if (!ok) break :blk .{ .construct = "size", .reason = "SVRF sizes by one " ++
                    "distance in µm with square corners" };
                break :blk try c.inputsWhy(id, depth);
            },
            .open, .close, .edge_filter, .with_area => blk: {
                const v = g.opt(id, .value) orelse break :blk missing("value");
                if (v == .len and !v.len.plain()) break :blk no(@tagName(op), "a dbu term");
                const filter = op == .edge_filter or op == .with_area;
                const cmp = g.opt(id, .cmp);
                if (filter and cmp != null and cmp.? == .name and
                    cmpWord(g.str(cmp.?.name)) == null) break :blk no(@tagName(op), "unknown cmp");
                if (filter and g.opt(id, .cmp) == null) break :blk no(
                    @tagName(op),
                    "cmp unset: a filter has no safe default comparison",
                );
                break :blk try c.inputsWhy(id, depth);
            },
            .@"and", .@"or", .not, .xor => try c.inputsWhy(id, depth),
            .interacting, .inside, .outside, .covering => try c.inputsWhy(id, depth),
            .coincident, .edges, .holes, .boundary => try c.inputsWhy(id, depth),
            .extended => blk: {
                const a = g.opt(id, .at_start);
                const b = g.opt(id, .at_end);
                const both = a != null and b != null;
                const same = if (both) a.?.len.um.eql(b.?.len.um) else a == null and b == null;
                if (!same) break :blk no("extended", "SVRF extends both ends of an edge alike");
                break :blk try c.inputsWhy(id, depth);
            },
            .unsupported => .{
                .construct = g.str(g.opt(id, .what).?.name),
                .reason = "a layer it needs uses a source step with no canonical form",
            },
            else => reasonOf(@tagName(op)) orelse .{
                .construct = @tagName(op),
                .reason = "not written to SVRF yet",
            },
        };
        try c.memo.put(c.arena, id, why);
        return why;
    }

    // tidy: allow-fn(recursion) depth bound: Graph.depth_max, through nodeWhy
    fn inputsWhy(c: *W, id: NodeId, depth: u32) Allocator.Error!?Why {
        for (c.g.inputsOf(id)) |i| if (try c.nodeWhy(i, depth + 1)) |y| return y;
        return null;
    }

    /// `CONNECT a b [BY via]`. One that joins a layer with itself, or names
    /// an empty or unwritten layer, joins nothing SVRF can say: left out, counted in one row.
    fn connects(c: *W) write_mod.Error!void {
        assert(c.names.count() == c.rules.layers.items.len);
        var skipped: u32 = 0;
        const lvs_deck = c.lvsOnly();
        var other_kinds: u32 = 0;
        for (c.rules.connects.items) |k| {
            if (k.kind != .hard) {
                if (lvs_deck) try lvs.connect(c, k) else other_kinds += 1;
                continue;
            }
            const ra = try c.connectNode(k.a) orelse {
                skipped += 1;
                continue;
            };
            const rb = try c.connectNode(k.b) orelse {
                skipped += 1;
                continue;
            };
            if (ra == rb) {
                // Alone, a layer joins its own touching shapes (Magic's `connect a a`).
                const alone = c.names.get(k.a).?;
                if (lvs_deck) try c.w.print("CONNECT {s}\n", .{alone}) else skipped += 1;
                continue;
            }
            try c.w.print("CONNECT {s} {s}", .{ c.names.get(k.a).?, c.names.get(k.b).? });
            if (k.via) |v| {
                // A contact that is one of the layers it joins joins them by overlap.
                const rv = try c.connectNode(v);
                if (rv != null and rv.? != ra and rv.? != rb) {
                    try c.w.print(" BY {s}", .{c.names.get(v).?});
                }
            }
            try c.w.writeByte('\n');
        }
        if (other_kinds > 0) try write_mod.row(c.report, .info, .skipped, "", "{d} connections " ++
            "of other kinds (soft, label, global, supply) belong to the LVS stage", .{other_kinds});
        if (skipped > 0) try write_mod.row(c.report, .info, .skipped, "", "{d} connections " ++
            "join a layer with itself or an empty or unwritten layer: left out", .{skipped});
    }

    pub fn connectNode(c: *W, name: ir.Name) Allocator.Error!?NodeId {
        const e = c.layer_expr.get(name) orelse return null;
        if (try c.nodeWhy(e, 0) != null) return null;
        const r = c.resolve(e);
        if (c.g.opOf(r) == .empty) return null;
        return r;
    }

    /// The rule checks: consecutive checks with one id and condition share a block.
    fn checks(c: *W) write_mod.Error!void {
        const all = c.rules.checks.items;
        var seen: std.StringHashMapUnmanaged(u32) = .empty;
        var i: usize = 0;
        while (i < all.len) {
            if (!wanted(c.opts, all[i])) {
                i += 1;
                continue;
            }
            var j = i + 1;
            while (j < all.len and std.mem.eql(u8, all[j].id, all[i].id) and
                condEql(all[j].condition, all[i].condition)) j += 1;
            const group = all[i..j];
            i = j;
            const got = try seen.getOrPut(c.arena, group[0].id);
            const n: u32 = if (got.found_existing) got.value_ptr.* + 1 else 1;
            got.value_ptr.* = n;
            try c.ruleBlock(group, n);
        }
        assert(i >= all.len);
    }

    /// One rule check, inside the guards of its condition.
    fn ruleBlock(c: *W, group: []const ir.Check, n: u32) write_mod.Error!void {
        assert(group.len > 0);
        const id = group[0].id;
        var ok: std.ArrayList(ir.Check) = .empty;
        for (group) |chk| {
            if (try c.checkWhy(chk)) |why| {
                try c.w.print(
                    "// {s}: unsupported: {s}: {s}\n",
                    .{ id, why.construct, why.reason },
                );
                if (why.code == .invalid) {
                    try write_mod.row(c.report, .@"error", .invalid, id, "{s}: {s}: {s}", .{
                        id, why.construct, why.reason,
                    });
                } else if (why.code == .skipped) {
                    try write_mod.row(c.report, .info, .skipped, id, "{s}: {s}: {s}", .{
                        id, why.construct, why.reason,
                    });
                } else try write_mod.unsupported(c.report, id, why.construct, "svrf", why.reason);
            } else try ok.append(c.arena, chk);
        }
        if (ok.items.len == 0) return;
        const conds = group[0].condition;
        const copies = try c.guards(conds) orelse {
            const why = "a switch value SVRF's #IFDEF cannot test on its own";
            try c.w.print("// {s}: unsupported: condition: {s}\n", .{ id, why });
            return write_mod.unsupported(c.report, id, "condition", "svrf", why);
        };
        const name = if (n > 1) try c.arena.print("{s}__{d}", .{ id, n }) else id;
        if (n > 1) try write_mod.row(c.report, .warning, .approximated, id, "{s}: another rule " ++
            "has this id (under another condition, or not next to it): written as '{s}', " ++
            "since SVRF rule names are unique", .{ id, name });
        for (copies) |open| {
            try c.w.writeAll(open);
            try c.w.print("{f} {{\n", .{Quoted{ .s = name }});
            var lines = std.mem.splitScalar(u8, group[0].message, '\n');
            while (lines.next()) |l| {
                if (l.len == 0) continue;
                try c.w.writeAll("@ ");
                for (l) |ch| if (ch == '^') try c.w.writeAll("\\^") else try c.w.writeByte(ch);
                try c.w.writeByte('\n');
            }
            for (ok.items) |chk| try c.output(chk);
            try c.w.writeAll("}\n");
            for (conds) |_| try c.w.writeAll("#ENDIF\n");
        }
    }

    /// The `#IFDEF`/`#IFNDEF` lines before each copy of a rule under
    /// `conds`; several copies when a condition holds for several values
    /// that SVRF tests one by one (they exclude each other). Null when a
    /// value cannot be tested.
    fn guards(c: *W, conds: []const ir.Cond) Allocator.Error!?[]const []const u8 {
        var copies: std.ArrayList([]const u8) = .empty;
        try copies.append(c.arena, "");
        for (conds) |cd| {
            const alts = try c.tests(cd) orelse return null;
            var next: std.ArrayList([]const u8) = .empty;
            for (copies.items) |p| for (alts) |a| {
                try next.append(c.arena, try c.arena.print("{s}{s}", .{ p, a }));
            };
            copies = next;
        }
        assert(copies.items.len >= 1);
        return copies.items;
    }

    fn tests(c: *W, cd: ir.Cond) Allocator.Error!?[]const []const u8 {
        const name = c.g.str(cd.name);
        const all: []const ir.Name = for (c.rules.switches.items) |s| {
            if (s.name == cd.name) break s.values;
        } else cd.values;
        var out: std.ArrayList([]const u8) = .empty;
        if (cd.values.len > 1 and all.len == cd.values.len + 1) {
            const left_out = for (all) |v| {
                if (std.mem.indexOfScalar(ir.Name, cd.values, v) == null) break v;
            } else unreachable;
            const m = c.g.str(left_out);
            if (std.mem.eql(u8, m, "defined")) return null;
            try out.append(c.arena, if (std.mem.eql(u8, m, "undefined"))
                try c.arena.print("#IFDEF {s}\n", .{name})
            else
                try c.arena.print("#IFNDEF {s} {f}\n", .{ name, Quoted{ .s = m } }));
            return out.items;
        }
        for (cd.values) |v| {
            const t = c.g.str(v);
            if (std.mem.eql(u8, t, "undefined")) {
                try out.append(c.arena, try c.arena.print("#IFNDEF {s}\n", .{name}));
            } else if (std.mem.eql(u8, t, "defined")) {
                if (all.len != 2) return null;
                try out.append(c.arena, try c.arena.print("#IFDEF {s}\n", .{name}));
            } else try out.append(
                c.arena,
                try c.arena.print("#IFDEF {s} {f}\n", .{ name, Quoted{ .s = t } }),
            );
        }
        assert(out.items.len == cd.values.len);
        return out.items;
    }

    /// Why `chk` cannot be written, or null: its form, then its layers.
    fn checkWhy(c: *W, chk: ir.Check) Allocator.Error!?Why {
        const g = c.g;
        const e = chk.expr;
        const op = g.opOf(e);
        if (!schema.info(op).check) return c.nodeWhy(e, 0);
        if (op != .rect_only and g.opt(e, .value) == null) return missing("value");
        // `ENCLOSURE a b < 0` is an error in Calibre (a size must be positive), and flags nothing.
        if (op == .width or op == .space or op == .enclose) {
            if (g.opt(e, .value)) |v| if (v == .len and v.len.um.isZero() and v.len.plain()) {
                return .{
                    .construct = "value",
                    .reason = "a minimum of 0 flags nothing",
                    .code = .skipped,
                };
            };
        }
        if (op != .density) {
            if (g.opt(e, .cmp)) |v| {
                const m = g.str(v.name);
                const lt = std.mem.eql(u8, m, "lt") or std.mem.eql(u8, m, "le");
                if (!lt) return no("cmp", "only `<` and `<=` are written");
            }
        }
        if (try c.formWhy(e)) |why| return why;
        if (g.opt(e, .value)) |v| if (v == .len and !v.len.plain() and op != .off_grid) {
            return no("value", "a database-unit term in a check value");
        };
        for (g.inputsOf(e)) |i| if (try c.nodeWhy(i, 0)) |why| return why;
        assert(schema.info(op).check);
        return null;
    }

    /// Why this check's op and options have no SVRF form here, or null.
    fn formWhy(c: *W, e: NodeId) Allocator.Error!?Why {
        const g = c.g;
        const op = g.opOf(e);
        const v = g.opt(e, .value);
        assert(schema.info(op).check);
        switch (op) {
            .width, .area, .rect_only, .enclose => {},
            .tap_distance => if (g.inputsOf(e).len != 2) return missing("tap layer"),
            .antenna => return c.antennaWhy(e),
            .density => return c.densityWhy(e),
            .edge_rule => {
                if (!flagOf(g, e, .four_way)) return no("edge_rule", "only the four-way form " ++
                    "(edge4way) is measured; Magic's two-way `edge` rules are not");
                if (g.opt(e, .plane) != null) return reasonOf("plane");
                for ([_]Key{ .ok_types, .corner_types }) |k| {
                    const l = c.optNode(e, k) orelse continue;
                    if (try c.nodeWhy(l, 0)) |why| return why;
                }
            },
            .space => {
                if (g.opt(e, .surround_ok) != null) return reasonOf("surround_ok");
                if (g.opt(e, .wide_width)) |ww| {
                    const nm = ww.len.um.shift(3).toInt();
                    if (!ww.len.plain() or nm == null) {
                        return no("wide_width", "the wide threshold is not a whole number of nm");
                    }
                }
                if (g.opt(e, .corner_ok)) |ok| {
                    const l = c.layer_expr.get(ok.name) orelse {
                        return no("corner_ok", "names no layer");
                    };
                    if (try c.nodeWhy(l, 0)) |why| return why;
                }
                const ins = g.inputsOf(e);
                const pair = ins.len == 2 and flagOf(g, e, .touching_ok);
                if (pair and try c.relation(ins[0], ins[1]) == .partial) return no(
                    "touching_ok",
                    "spacing between type lists that share some types but not all is not measured",
                );
            },
            .off_grid => {
                const l = v.?.len;
                if (!l.plain() and !l.um.isZero()) return no("off_grid", "a grid in µm and dbu");
                if (l.dbu.toInt() == null) {
                    return no("off_grid", "a grid of a fraction of a database unit");
                }
                if (l.plain() and gridDbu(l.um, c.rules.dbu_nm) == null) {
                    return no("off_grid", "the grid is not a whole number of database units");
                }
            },
            .angle => if (v.?.int != 90 and v.?.int != 45) {
                return no("angle", "only 90 and 45 degrees are written");
            },
            .max_width => if (!v.?.len.um.isZero() or flagOf(g, e, .bend_ok)) {
                return no("max_width", "only width 0 (any material is an error) is written");
            },
            else => return reasonOf(@tagName(op)) orelse no(@tagName(op), "not written yet"),
        }
        return null;
    }

    fn resolve(c: *W, at: NodeId) NodeId {
        var id = at;
        var n: u32 = 0;
        while (c.g.opOf(id) == .ref) : (n += 1) {
            assert(n < ir.Graph.depth_max);
            id = c.layer_expr.get(c.g.opt(id, .what).?.name) orelse return id;
        }
        return id;
    }

    // tidy: allow-fn(recursion) depth bound: Graph.depth_max, asserted on entry
    fn leaves(c: *W, at: NodeId, acc: *std.ArrayList(NodeId), depth: u32) Allocator.Error!void {
        assert(depth < ir.Graph.depth_max);
        const id = c.resolve(at);
        if (c.g.opOf(id) == .@"or" and c.g.opOf(c.g.inputsOf(id)[0]) == .ref) {
            for (c.g.inputsOf(id)) |i| try c.leaves(i, acc, depth + 1);
            return;
        }
        if (std.mem.indexOfScalar(NodeId, acc.items, id) == null) try acc.append(c.arena, id);
    }

    /// The standalone operations of one check, inside its rule block.
    fn output(c: *W, chk: ir.Check) write_mod.Error!void {
        assert(@backingInt(chk.expr) < c.g.ops.items.len);
        const g = c.g;
        const e = chk.expr;
        const op = g.opOf(e);
        const w = c.w;
        if (!schema.info(op).check) {
            try c.expr(e, 0, .top);
            return w.writeByte('\n');
        }
        const a: Op = .{ .c = c, .id = g.inputsOf(e)[0] };
        switch (op) {
            .width, .space, .enclose => try c.dimensional(chk),
            .area => try w.print("AREA {f} {s} {f}\n", .{
                a, cmpSym(try c.word(chk, .cmp)), g.opt(e, .value).?.area,
            }),
            .off_grid => {
                const l = g.opt(e, .value).?.len;
                const n: i64 = if (!l.plain()) l.dbu.toInt().? else gridDbu(l.um, c.rules.dbu_nm).?;
                try w.print("OFFGRID {f} {d} {d}\n", .{ a, n, n });
            },
            .angle => {
                const v = g.opt(e, .value).?.int;
                try w.print("ANGLE {f} > 0 < {d}\n", .{ a, v });
                if (v == 45) try w.print("ANGLE {f} > 45 < 90\n", .{a});
            },
            .rect_only => try w.print("NOT RECTANGLE {f} ORTHOGONAL ONLY\n", .{a}),
            .edge_rule => try c.edgeRule(chk),
            // Latch-up: the diffusion outside every tap grown by the distance (square corners).
            .antenna => try c.antenna(chk),
            .density => try c.density(chk),
            .tap_distance => try w.print("{f} NOT (SIZE {f} BY {f})\n", .{
                a, Op{ .c = c, .id = g.inputsOf(e)[1] }, g.opt(e, .value).?.len.um,
            }),
            .max_width => try w.print("COPY {f}\n", .{a}),
            else => unreachable, // checkWhy refused it
        }
        try c.formRows(chk);
    }

    /// Why an antenna check has no SVRF form here: `AREA()` names layers, so the gate, the metal
    /// and the diode must each be a named layer.
    fn antennaWhy(c: *W, e: NodeId) Allocator.Error!?Why {
        const g = c.g;
        for (g.inputsOf(e)) |i| switch (g.opOf(c.resolve(i))) {
            .gds, .gds_any => {},
            else => return no("antenna", "the gate and metal must be drawn layers: SVRF " ++
                "AREA() takes layer names, and a derived layer has none here"),
        };
        if (c.optNode(e, .diode)) |d| switch (g.opOf(c.resolve(d))) {
            .gds, .gds_any => {},
            else => return no("antenna", "the diode must be a drawn layer"),
        };
        return null;
    }

    /// Calibre's DENSITY needs a named layer, a STEP that divides the WINDOW, and a comparison.
    fn densityWhy(c: *W, e: NodeId) Allocator.Error!?Why {
        const g = c.g;
        assert(g.inputsOf(e).len == 1);
        switch (g.opOf(c.resolve(g.inputsOf(e)[0]))) {
            .gds, .gds_any => {},
            else => return no("density", "the layer must be a drawn layer: DENSITY names layers"),
        }
        const cmp = g.opt(e, .cmp) orelse return no("density", "a density with no comparison");
        if (cmpWord(g.str(cmp.name)) == null) return no("density", "unknown cmp");
        const w = g.opt(e, .window).?.len.um.shift(3).toInt() orelse {
            return no("density", "the window is not a whole number of nm");
        };
        const st = g.opt(e, .step).?.len.um.shift(3).toInt() orelse {
            return no("density", "the step is not a whole number of nm");
        };
        if (st <= 0 or @mod(w, st) != 0) {
            return no("density", "Calibre's STEP must divide the WINDOW");
        }
        return null;
    }

    /// `DENSITY layer cmp value WINDOW w STEP s`: the windows of the layout's extent, anchored at
    /// its lower left and wholly inside it (measured, docs/verification.md 19).
    fn density(c: *W, chk: ir.Check) write_mod.Error!void {
        const g = c.g;
        const e = chk.expr;
        const v = g.opt(e, .value).?.int;
        const cmp = cmpSym(g.str(g.opt(e, .cmp).?.name));
        try c.w.print("DENSITY {f} {s} {d}.{d:0>4} WINDOW {f} STEP {f}\n", .{
            Op{ .c = c, .id = g.inputsOf(e)[0] },    cmp,
            @as(u64, @intCast(@divTrunc(v, 10000))), @as(u64, @intCast(@mod(v, 10000))),
            g.opt(e, .window).?.len.um,              g.opt(e, .step).?.len.um,
        });
    }

    /// `NET AREA RATIO metal gate [diode] > ratio [AREA(metal) / AREA(gate) - credit *
    /// AREA(diode)]`
    /// (measured on Calibre against KLayout's antenna_check, docs/verification.md 19).
    fn antenna(c: *W, chk: ir.Check) write_mod.Error!void {
        const g = c.g;
        const e = chk.expr;
        const ins = g.inputsOf(e);
        assert(ins.len == 2);
        const gate: Op = .{ .c = c, .id = ins[0] };
        const metal: Op = .{ .c = c, .id = ins[1] };
        const ratio = g.opt(e, .value).?.int;
        const diode = c.optNode(e, .diode);
        const w = c.w;
        try w.print("NET AREA RATIO {f} {f}", .{ metal, gate });
        if (diode) |d| try w.print(" {f}", .{Op{ .c = c, .id = d }});
        try w.print(" > {d}\n[AREA({f}) / AREA({f})", .{ ratio, metal, gate });
        if (diode) |d| {
            const credit = if (g.opt(e, .diode_credit)) |v| v.int else 0;
            try w.print(" - {d} * AREA({f})", .{ credit, Op{ .c = c, .id = d } });
        }
        try w.writeAll("]\n");
    }

    /// The layer an option names (`ok_types`, `corner_types`), or null when unset or `0`.
    fn optNode(c: *W, e: NodeId, k: Key) ?NodeId {
        const v = c.g.opt(e, k) orelse return null;
        if (std.mem.eql(u8, c.g.str(v.name), "0")) return null;
        return c.layer_expr.get(v.name);
    }

    /// Magic's `edge4way` (klayout-recipes.md edge4way, measured on Calibre in
    /// docs/verification.md 8): the area `value` deep beyond the edges where the first input
    /// meets the second may hold only `ok_types`; with corner types, also the `value` long
    /// stretch past each end of the first input's edges against them, `corner_distance` deep.
    fn edgeRule(c: *W, chk: ir.Check) write_mod.Error!void {
        const g = c.g;
        const e = chk.expr;
        const ins = g.inputsOf(e);
        const w = c.w;
        assert(flagOf(g, e, .four_way));
        assert(ins.len == 2);
        const t1: Op = .{ .c = c, .id = ins[0] };
        const t2: Op = .{ .c = c, .id = ins[1] };
        const d = g.opt(e, .value).?.len.um;
        // The types that are not allowed: the complement of `ok_types` (`~(x)` is `extent - x`).
        const ok = c.optNode(e, .ok_types);
        const lone = ok != null and g.opOf(c.resolve(ok.?)) == .not and
            g.opOf(g.inputsOf(c.resolve(ok.?))[0]) == .extent;
        // As an operand: a layer name, or one group (SVRF reads no redundant parentheses).
        const not_ok: []const u8 = if (lone) try c.arena.print("{f}", .{Op{
            .c = c,
            .id = g.inputsOf(c.resolve(ok.?))[1],
        }}) else if (ok) |o|
            try c.arena.print("((EXTENT) NOT {f})", .{Op{ .c = c, .id = o }})
        else
            "(EXTENT)";
        if (ok == null) try write_mod.row(c.report, .warning, .assumed, chk.id, "{s}: ok_types " ++
            "unset: every type beside the edge is an error", .{chk.id});
        // The statement is one operation (SVRF reads no statement that is a bare group): the AND
        // of the area and the types, or an OR of two such groups when corner types extend it.
        const first = try c.arena.print(
            "(EXPAND EDGE ({f} COINCIDENT EDGE {f}) OUTSIDE BY {f}) AND {s}",
            .{ t1, t2, d, not_ok },
        );
        var second: ?[]const u8 = null;
        const corner = c.optNode(e, .corner_types);
        const cd = g.opt(e, .corner_distance);
        if (corner != null and cd == null) {
            try write_mod.row(c.report, .warning, .assumed, chk.id, "{s}: corner_distance " ++
                "unset: no corner extension", .{chk.id});
        }
        if (corner != null and cd != null and !cd.?.len.um.isZero()) {
            if (c.resolve(corner.?) == c.resolve(ins[0])) {
                try write_mod.row(c.report, .warning, .approximated, chk.id, "{s}: corner " ++
                    "extension not written: its corner types are the first types themselves " ++
                    "(an edge of a layer against itself is not an SVRF operation), not measured", .{
                    chk.id,
                });
            } else if (c.resolve(corner.?) == c.resolve(ins[1])) {
                try write_mod.row(c.report, .warning, .approximated, chk.id, "{s}: corner " ++
                    "extension not written: its corner types are the far side, as in Magic's " ++
                    "overhang, measured without it", .{chk.id});
            } else {
                const k: Op = .{ .c = c, .id = corner.? };
                const edge = try c.arena.print(
                    "EXPAND EDGE ({f} COINCIDENT EDGE {f}) OUTSIDE BY {f}",
                    .{ t1, k, cd.?.len.um },
                );
                second = try c.arena.print("(({s} EXTEND BY {f}) NOT ({s})) AND {s}", .{
                    edge, d, edge, not_ok,
                });
                if (try c.relation(corner.?, ins[0]) != .disjoint) {
                    try write_mod.row(c.report, .warning, .approximated, chk.id, "{s}: corner " ++
                        "extension written as for corner types across a butted edge (measured " ++
                        "on psd.5b); here the corner types overlap the first types, which is " ++
                        "not measured", .{chk.id});
                }
            }
        }
        if (second) |sec| try w.print("({s}) OR ({s})", .{ first, sec }) else try w.writeAll(first);
        try w.writeByte('\n');
        try c.axisRow(chk, .approximated, "");
    }

    /// The rows that say how a written form differs from the source's rule.
    fn formRows(c: *W, chk: ir.Check) Allocator.Error!void {
        const g = c.g;
        const e = chk.expr;
        const id = chk.id;
        const r = c.report;
        assert(schema.info(g.opOf(e)).check);
        switch (g.opOf(e)) {
            .width => if (wordIsW(g, e, .angled, "axis") and wordIsW(g, e, .acute, "ignored")) {
                try write_mod.row(r, .warning, .approximated, id, "{s}: on a tip sharper than " ++
                    "45 degrees the source's width check fires or not depending on other " ++
                    "shapes in the cell; Calibre (acute tips ignored) does not", .{id});
            },
            .off_grid => {
                const l = g.opt(e, .value).?.len;
                if (l.plain()) try write_mod.row(r, .info, .assumed, id, "{s}: the grid {f} " ++
                    "um is written in database units of {f} nm; it holds for a layout with " ++
                    "that database unit", .{ id, l.um, c.rules.dbu_nm });
            },
            .angle => try c.axisRow(chk, .approximated, ""),
            .rect_only => try write_mod.row(r, .warning, .conservative, id, "{s}: written as " ++
                "NOT RECTANGLE ORTHOGONAL ONLY, which flags every shape that is not an " ++
                "upright rectangle; Magic accepts a rectangle with a 45-degree chamfer " ++
                "(no concave corner)", .{id}),
            .max_width => if (c.hasOp(g.inputsOf(e)[0], .holes, 0)) {
                try write_mod.row(r, .warning, .conservative, id, "{s}: written as its layer, " ++
                    "which fills holes by area; Magic's `close` was measured to fill none, so " ++
                    "Magic never flags this rule and Calibre may", .{id});
            },
            else => {},
        }
        for (g.inputsOf(e)) |i| if (c.hasOp(i, .boundary, 0)) {
            try write_mod.row(r, .@"error", .permissive, id, "{s}: the abutment box is each " ++
                "cell's own and one rectangle: written as the boundary layer's own shapes in " ++
                "the flat layout, so a shape in a cell with no box is not flagged when a cell " ++
                "above it has one, and a boundary layer that is not one rectangle per cell is " ++
                "not its bounding box", .{id});
            break;
        };
    }

    /// `INTERNAL`, `EXTERNAL`, `ENCLOSURE` or `RECTANGLE ENCLOSURE`, every
    /// option stated; plus the operations a Magic source's flags add.
    fn dimensional(c: *W, chk: ir.Check) write_mod.Error!void {
        const g = c.g;
        const e = chk.expr;
        const op = g.opOf(e);
        const ins = g.inputsOf(e);
        const w = c.w;
        const value = g.opt(e, .value).?.len.um;
        const metric = try c.word(chk, .metric);
        const two = ins.len == 2 and c.resolve(ins[0]) != c.resolve(ins[1]);
        assert(ins.len >= 1);
        if (op == .enclose and flagOf(g, e, .directional)) {
            const m: []const u8 = if (std.mem.eql(
                u8,
                metric,
                "projection",
            )) " OPPOSITE" else if (std.mem.eql(u8, metric, "square")) " SQUARE" else "";
            try w.writeAll("RECTANGLE ENCLOSURE ");
            try c.expr(ins[0], 0, .operand);
            try w.writeByte(' ');
            try c.expr(ins[1], 0, .operand);
            try w.print("\nGOOD 0 {f}{s} 0 {f}{s}\n", .{ value, m, value, m });
            try write_mod.row(c.report, .warning, .conservative, chk.id, "{s}: written as " ++
                "RECTANGLE ENCLOSURE, which also flags every inner shape that is not a " ++
                "rectangle", .{chk.id});
            return c.axisRow(chk, .approximated, "");
        }
        if (op == .space and two and try c.space2(chk)) return c.axisRow(chk, .conservative, "");
        try w.writeAll(switch (op) {
            .width => "INTERNAL ",
            .space => "EXTERNAL ",
            else => "ENCLOSURE ",
        });
        try c.expr(ins[0], 0, .operand);
        if (two or op == .enclose) {
            try w.writeByte(' ');
            try c.expr(ins[1], 0, .operand);
        }
        try c.suffix(chk, two, .full);
        const outside = g.opt(e, .outside);
        // Magic's flags, where the generic options are unset.
        if (op == .space and two and flagOf(g, e, .touching_illegal)) {
            try c.expr(ins[0], 0, .operand);
            try w.writeAll(" AND ");
            try c.expr(ins[1], 0, .operand);
            try w.writeByte('\n');
        }
        if (op == .enclose and outside == null) {
            // Inner parts outside the outer: all of them, or those of inner
            // shapes that meet the outer.
            if (flagOf(g, e, .absence_illegal)) {
                try c.expr(ins[0], 0, .operand);
            } else {
                try w.writeAll("(");
                try c.expr(ins[0], 0, .operand);
                try w.writeAll(" INTERACT ");
                try c.expr(ins[1], 0, .operand);
                try w.writeAll(")");
            }
            try w.writeAll(" NOT ");
            try c.expr(ins[1], 0, .operand);
            try w.writeByte('\n');
        }
        try c.axisRow(chk, .conservative, "");
    }

    const Form = enum { full, plain };

    /// ` < value` and every option: `plain` states only the metric and
    /// shielding (a two-layer check between pieces that abut by construction).
    fn suffix(c: *W, chk: ir.Check, two: bool, form: Form) write_mod.Error!void {
        assert(schema.info(c.g.opOf(chk.expr)).check);
        const g = c.g;
        const e = chk.expr;
        const op = g.opOf(e);
        const w = c.w;
        try w.print(
            " {s} {f}",
            .{ cmpSym(try c.word(chk, .cmp)), g.opt(e, .value).?.len.um },
        );
        const metric = try c.word(chk, .metric);
        if (std.mem.eql(u8, metric, "square")) try w.writeAll(" SQUARE");
        if (std.mem.eql(u8, metric, "projection")) try w.writeAll(" OPPOSITE");
        if (std.mem.eql(
            u8,
            try c.word(chk, .shielded),
            "true",
        )) try w.writeAll(" EXCLUDE SHIELDED 4");
        if (form == .plain) return w.writeByte('\n');
        const acute = std.mem.eql(u8, try c.word(chk, .acute), "measured");
        const zero = switch (op) {
            .enclose => std.mem.eql(u8, try c.word(chk, .zero_enclosure), "flagged"),
            .space => two and flagOf(g, e, .touching_illegal),
            else => false,
        };
        const one_layer = op == .width or (op == .space and !two);
        if (acute and zero) try w.writeAll(" ABUT < 90");
        if (acute and !zero) try w.writeAll(if (one_layer) " ABUT < 90" else " ABUT > 0 < 90");
        if (!acute and zero) try w.writeAll(" ABUT == 0");
        if (std.mem.eql(
            u8,
            try c.word(chk, .corner_touch),
            "measured",
        )) try w.writeAll(" SINGULAR");
        if (op == .space and !two) if (g.opt(e, .scope)) |v| {
            if (std.mem.eql(u8, g.str(v.name), "intra")) try w.writeAll(" NOTCH");
            if (std.mem.eql(u8, g.str(v.name), "inter")) try w.writeAll(" SPACE");
        };
        const outside = g.opt(e, .outside);
        if (op == .enclose and outside != null and std.mem.eql(
            u8,
            g.str(outside.?.name),
            "flagged",
        )) {
            try w.writeAll(" OUTSIDE ALSO");
        }
        try w.writeByte('\n');
    }

    /// Spacing between two Magic type lists (`wide_width`, `corner_ok`,
    /// `touching_ok`), in the forms the KLayout recipes measured, said in
    /// SVRF. False when the check carries none of those flags.
    fn space2(c: *W, chk: ir.Check) write_mod.Error!bool {
        assert(c.g.inputsOf(chk.expr).len == 2);
        const g = c.g;
        const e = chk.expr;
        const ins = g.inputsOf(e);
        const w = c.w;
        const a = ins[0];
        const b = ins[1];
        if (g.opt(e, .wide_width)) |ww| {
            // Opening by floor(w/2) nm keeps the parts at least w wide on a grid of 2 nm or more.
            const h = Decimal.fromInt(@divFloor(ww.len.um.shift(3).toInt().?, 2)).shift(-3);
            const wide = try c.arena.print("((SIZE {f} BY {f} UNDEROVER) AND {f})", .{
                Op{ .c = c, .id = a }, h, Op{ .c = c, .id = a },
            });
            try w.print("EXTERNAL {s} ({f} NOT {s})", .{ wide, Op{ .c = c, .id = b }, wide });
            try c.suffix(chk, true, .plain);
            return true;
        }
        if (g.opt(e, .corner_ok)) |v| {
            const ok = c.layer_expr.get(v.name).?;
            try w.print("(EXTERNAL {f} {f}", .{ Op{ .c = c, .id = a }, Op{ .c = c, .id = b } });
            try w.print(
                " {s} {f}",
                .{ cmpSym(try c.word(chk, .cmp)), g.opt(e, .value).?.len.um },
            );
            // Touching shapes are flagged too, as Magic does (fixture cok.touch).
            const okv: Op = .{ .c = c, .id = ok };
            try w.print(" ABUT == 0 SINGULAR REGION) NOT INTERACT {f}\n", .{okv});
            try write_mod.row(c.report, .warning, .conservative, chk.id, "{s}: corner_ok " ++
                "written as the spacing region, touching shapes included, that does not touch " ++
                "the corner types; it also flags shapes that cross or end on the other " ++
                "list, which Magic accepts", .{chk.id});
            return true;
        }
        if (!flagOf(g, e, .touching_ok)) return false;
        const rel = try c.relation(a, b);
        const inner, const outer = switch (rel) {
            .same, .disjoint => return false,
            .a_in_b => .{ a, b },
            .b_in_a => .{ b, a },
            .partial => unreachable, // checkWhy refused it
        };
        // The inner list's own spacing, then its spacing to the rest of the outer one.
        try w.print("EXTERNAL {f}", .{Op{ .c = c, .id = inner }});
        try c.suffix(chk, false, .full);
        try w.print("EXTERNAL {f} ({f} NOT {f})", .{
            Op{ .c = c, .id = inner }, Op{ .c = c, .id = outer }, Op{ .c = c, .id = inner },
        });
        try c.suffix(chk, true, .plain);
        return true;
    }

    const Relation = enum { same, a_in_b, b_in_a, disjoint, partial };

    /// Does `id`'s tree contain `op`?
    // tidy: allow-fn(recursion) depth bound: Graph.depth_max, asserted on entry
    fn hasOp(c: *W, id: NodeId, op: schema.Op, depth: u32) bool {
        assert(depth < ir.Graph.depth_max);
        const r = c.resolve(id);
        if (c.g.opOf(r) == op) return true;
        for (c.g.inputsOf(r)) |i| if (c.hasOp(i, op, depth + 1)) return true;
        return false;
    }

    /// How two unions of named layers relate, by the layers they are made of.
    fn relation(c: *W, a: NodeId, b: NodeId) Allocator.Error!Relation {
        if (c.resolve(a) == c.resolve(b)) return .same;
        var la: std.ArrayList(NodeId) = .empty;
        var lb: std.ArrayList(NodeId) = .empty;
        try c.leaves(a, &la, 0);
        try c.leaves(b, &lb, 0);
        const a_in_b = subset(la.items, lb.items);
        const b_in_a = subset(lb.items, la.items);
        if (a_in_b and b_in_a) return .same;
        if (a_in_b) return .a_in_b;
        if (b_in_a) return .b_in_a;
        for (la.items) |x| if (std.mem.indexOfScalar(NodeId, lb.items, x) != null) return .partial;
        return .disjoint;
    }

    /// The option's word (`true`/`false` for a flag). An unset one is
    /// written as `unset_keys` says, with one `assumed` row per rule and key.
    fn word(c: *W, chk: ir.Check, k: Key) Allocator.Error![]const u8 {
        if (c.g.opt(chk.expr, k)) |v| switch (v) {
            .name => |n| return c.g.str(n),
            .flag => |f| return if (f) "true" else "false",
            else => {},
        };
        const u = for (unset_keys) |u| {
            if (u[0] == k) break u;
        } else unreachable; // only keys of `unset_keys` are read through here
        const got = try c.unset.getOrPut(c.arena, try c.arena.print("{s} {t}", .{ chk.id, k }));
        if (!got.found_existing) try write_mod.row(c.report, .warning, .assumed, chk.id, "{s}: " ++
            "{t} unset; written as {s}", .{ chk.id, k, u[2] });
        return u[1];
    }

    /// The row for a source that measures along x and y (`angled = axis`).
    fn axisRow(
        c: *W,
        chk: ir.Check,
        code: schema.Code,
        comptime more: []const u8,
    ) Allocator.Error!void {
        if (!wordIsW(c.g, chk.expr, .angled, "axis")) return;
        const why = if (code == .conservative)
            "Calibre measures normal to the edges, so it flags more on 45-degree geometry" ++ more
        else
            "this form was not measured on 45-degree geometry";
        try write_mod.row(c.report, .warning, code, chk.id, "{s}: the source measures along " ++
            "x and y (angled = axis); {s}", .{ chk.id, why });
    }
};

/// One operand, written in place (in parentheses when it is an operation).
const Op = struct {
    c: *W,
    id: NodeId,
    pub fn format(x: Op, w: *std.Io.Writer) std.Io.Writer.Error!void {
        assert(x.c.w == w or true);
        const saved = x.c.w;
        x.c.w = w;
        defer x.c.w = saved;
        x.c.expr(x.id, 0, .operand) catch return error.WriteFailed;
    }
};

fn subset(a: []const NodeId, b: []const NodeId) bool {
    for (a) |x| if (std.mem.indexOfScalar(NodeId, b, x) == null) return false;
    return true;
}

/// A rule or switch-value name: bare when SVRF reads it back as itself,
/// else quoted.
pub const Quoted = struct {
    s: []const u8,
    pub fn format(x: Quoted, w: *std.Io.Writer) std.Io.Writer.Error!void {
        const bare = x.s.len > 0 and std.ascii.isAlphabetic(x.s[0]) and !isReserved(x.s) and
            for (x.s) |ch| {
                if (!std.ascii.isAlphanumeric(ch) and ch != '_' and ch != '.') break false;
            } else true;
        if (bare) return w.writeAll(x.s);
        const q: u8 = if (std.mem.indexOfScalar(u8, x.s, '"') == null) '"' else '\'';
        try w.print("{c}{s}{c}", .{ q, x.s, q });
    }
};

/// A word SVRF would read as a keyword, or as an `INCLUDE`.
fn isReserved(s: []const u8) bool {
    if (s.len >= 7 and std.ascii.eqlIgnoreCase(s[0..7], "include")) return true;
    var up: [32]u8 = undefined;
    if (s.len > up.len) return false;
    const u = std.ascii.upperString(up[0..s.len], s);
    if (keywords.get(u) != null or abbreviations.get(u) != null) return true;
    const more = [_][]const u8{
        "ALSO",    "ONLY", "OF",    "IN",   "OUT", "TO", "BY", "WITH", "ALL", "YES", "NO",
        "INCLUDE", "PROJ", "LABEL", "PORT", "VIA",
    };
    for (more) |m| if (std.mem.eql(u8, m, u)) return true;
    return false;
}

/// Database units per micron for a dbu of `dbu_nm` nm, when whole.
fn precisionOf(dbu_nm: Decimal) ?i64 {
    if (dbu_nm.coef <= 0) return null;
    const p = Decimal.fromInt(1000).shift(-dbu_nm.exp).divInt(dbu_nm.coef) orelse return null;
    return p.toInt();
}

/// A grid of `um` µm in database units of `dbu_nm` nm, when whole.
fn gridDbu(um: Decimal, dbu_nm: Decimal) ?i64 {
    const p = precisionOf(dbu_nm) orelse return null;
    const n = um.mul(Decimal.fromInt(p)) orelse return null;
    return n.toInt();
}

fn binaryKw(op: schema.Op, negate: bool) []const u8 {
    return switch (op) {
        .not => "NOT",
        .xor => "XOR",
        .interacting => if (negate) "NOT INTERACT" else "INTERACT",
        .inside => if (negate) "NOT INSIDE" else "INSIDE",
        .outside => if (negate) "NOT OUTSIDE" else "OUTSIDE",
        .covering => if (negate) "NOT ENCLOSE" else "ENCLOSE",
        .coincident => "COINCIDENT EDGE",
        else => unreachable,
    };
}

fn cmpWord(cmp: []const u8) ?[]const u8 {
    const table = std.StaticStringMap([]const u8).initComptime(.{
        .{ "lt", "<" },  .{ "le", "<=" }, .{ "gt", ">" },
        .{ "ge", ">=" }, .{ "eq", "==" }, .{ "ne", "!=" },
    });
    return table.get(cmp);
}

/// The symbol of a cmp word the writer has checked (`checkWhy`, `nodeWhy`).
fn cmpSym(cmp: []const u8) []const u8 {
    return cmpWord(cmp) orelse unreachable;
}

fn flagOf(g: *const ir.Graph, e: NodeId, k: Key) bool {
    const v = g.opt(e, k) orelse return false;
    return v.flag;
}

fn wordIsW(g: *const ir.Graph, e: NodeId, k: Key, w: []const u8) bool {
    const v = g.opt(e, k) orelse return false;
    return std.mem.eql(u8, g.str(v.name), w);
}

fn no(construct: []const u8, reason: []const u8) Why {
    return .{ .construct = construct, .reason = reason };
}

fn missing(key: []const u8) Why {
    return .{ .construct = key, .reason = "a required option is missing", .code = .invalid };
}

fn reasonOf(construct: []const u8) ?Why {
    for (caps.reasons) |r| if (std.mem.eql(u8, r.construct, construct)) return .{
        .construct = r.construct,
        .reason = r.why,
    };
    return null;
}

fn wanted(opts: write_mod.Options, chk: ir.Check) bool {
    const stages = opts.stages orelse return true;
    return std.mem.indexOfScalar(schema.Stage, stages, chk.stage) != null;
}

fn condEql(a: []const ir.Cond, b: []const ir.Cond) bool {
    if (a.len != b.len) return false;
    for (a, b) |x, y| {
        if (x.name != y.name or x.values.len != y.values.len) return false;
        for (x.values, y.values) |p, q| if (p != q) return false;
    }
    return true;
}
