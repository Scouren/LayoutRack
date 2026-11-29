//! Technology LEF → canonical rules: tokens → `Layer` rows (the LEF data
//! one `LAYER` block states) → canonical layers and checks. `lef_write.zig`
//! raises canonical rules back into the same `Layer` rows and prints them.
//!
//! A LEF layer is a canonical layer of the same name. LEF gives names, not
//! GDS numbers, so its expression is the GDS pair `layer_names` gives it,
//! else a `named` placeholder with an `assumed` row. Its `purpose` is the
//! LEF `TYPE` in lower case (`routing`, `cut`, ...), which is what the
//! writer reads back. Rule ids are made from the layer and the statement
//! (`met1.width`, `met1.prl.1.0`, `via.enclosure.below`); the message is the
//! statement's keyword and line.
//!
//! What each statement becomes (Si2 LEF/DEF 5.8 reference, "Layer
//! (Routing)" and "Layer (Cut)"):
//! - `MINWIDTH`, else `WIDTH` ("MINWIDTH defaults to WIDTH"): `width`, `cmp lt`.
//! - `MAXWIDTH`: `max_width`. `AREA`: `area`. `MINENCLOSEDAREA`: `area` of `holes`.
//! - `SPACING s`: `space`; `RANGE a b`: `wide_width a`, `wide_width_max b`
//!   (inclusive both); `ENDOFLINE w WITHIN d`: `eol_width`, `eol_within`;
//!   `SAMENET`: `same_net`; on a cut, `LAYER other`: `space` of the two.
//! - `SPACINGTABLE PARALLELRUNLENGTH`: one `space` per cell. "If the maximum
//!   width of the two objects is greater than width, and the parallel run
//!   length is greater than length", so a row past the first gets
//!   `wide_width = width + 1dbu` and a column past the first
//!   `min_projection = length + 1dbu` (both canonical bounds are inclusive);
//!   the first row and column always apply. As independent checks the cells
//!   equal the table's lookup when the table does not decrease along a row
//!   or a column; a table that does is `conservative`. A cell equal to a
//!   `SPACING` already read is the same check, kept once.
//! - `ENCLOSURE [ABOVE|BELOW] o1 o2` on a cut ("o1 on two opposite sides,
//!   o2 on the other two"; neither side: both adjacent routing layers):
//!   `enclose(cut, metal, min)` and, when they differ,
//!   `enclose(cut, metal, max, directional)`. The routing layers adjacent to a
//!   cut are the nearest before and after it ("define layers in process
//!   order from bottom to top").
//! - `MANUFACTURINGGRID g`: `off_grid(extent, g)`. `UNITS DATABASE MICRONS
//!   n`: `dbu_nm = 1000 / n`.
//! - `VIA`, `VIARULE`, `SITE`, `PROPERTYDEFINITIONS`, `PROPERTY`, `ANTENNA*`,
//!   density, current and electrical data: `deferred`; router data
//!   (`DIRECTION`, `PITCH`, ...): `skipped`. One row per kind, at its first
//!   line, with the count. Anything else is `unknown_construct`, per line.
//!
//! Cites: Si2 LEF/DEF Language Reference 5.8, LEF Syntax
//! (coriolis.lip6.fr/doc/lefdef/lefdefref/LEFSyntax.html); docs/dev/PLAN.md 6
//! "Netgen, LEF, ...".
//!
//! Contents:
//! - `pub const Options = struct`, `pub const Kind = enum`
//! - `pub const Spacing = struct`, `pub const Table = struct`, `pub const Side = enum`
//! - `pub const Enclosure = struct`, `pub const Val = struct`, `pub const Layer = struct`
//! - `pub fn read(arena: Allocator, source: []const u8, opts: Options,
//!   report: *ir.Report) Allocator.Error!ir.Rules`
//! - `pub fn order(a: Decimal, b: Decimal) std.math.Order`
//! - `pub fn add(a: Decimal, b: Decimal) ?Decimal`

// tidy: allow-file(member-accumulator) the parser's cursor `p.i` is its state: nothing aliases it

const std = @import("std");
const ir = @import("../core/ir.zig");
const schema = @import("../core/schema.zig");
const decimal = @import("../core/decimal.zig");
const GdsName = @import("magic.zig").GdsName;
const Allocator = std.mem.Allocator;
const assert = std.debug.assert;
const Decimal = decimal.Decimal;
const Length = decimal.Length;
const NodeId = ir.NodeId;
const Opt = ir.Opt;

pub const Options = struct {
    path: []const u8 = "",
    /// GDS numbers for LEF layer names (`{"met1": [68, 20]}`).
    layer_names: []const GdsName = &.{},
};

/// A LEF layer's `TYPE`; the canonical layer's `purpose` is its tag name.
pub const Kind = enum { routing, cut, masterslice, overlap, implant };

/// One lowered `SPACING` statement.
pub const Spacing = struct {
    line: u32,
    value: Decimal,
    form: union(enum) {
        plain,
        range: [2]Decimal,
        eol: [2]Decimal,
        same_net,
        /// A cut's spacing to another layer, by name.
        layer: []const u8,
    },
};

/// `SPACINGTABLE PARALLELRUNLENGTH`: `cells[i * prl.len + j]` is the spacing
/// for row `widths[i]` and column `prl[j]`.
pub const Table = struct {
    line: u32,
    prl: []const Decimal,
    widths: []const Decimal,
    cells: []const Decimal,
};

pub const Side = enum { below, above, both };

/// `ENCLOSURE`: `lo` on every side, `hi` on two opposite sides (`hi >= lo`).
pub const Enclosure = struct { line: u32, side: Side, lo: Decimal, hi: Decimal };

pub const Val = struct { value: Decimal, line: u32 };

/// What one `LAYER` block says that is lowered.
pub const Layer = struct {
    name: []const u8,
    line: u32,
    kind: ?Kind = null,
    width: ?Val = null,
    min_width: ?Val = null,
    max_width: ?Val = null,
    area: ?Val = null,
    enclosed_area: ?Val = null,
    spacings: std.ArrayList(Spacing) = .empty,
    table: ?Table = null,
    enclosures: std.ArrayList(Enclosure) = .empty,
};

/// The canonical rules of a technology LEF. Every statement not lowered has
/// a row in `report`, sorted by line.
pub fn read(
    arena: Allocator,
    source: []const u8,
    opts: Options,
    report: *ir.Report,
) Allocator.Error!ir.Rules {
    var p: Parser = .{ .arena = arena, .report = report, .toks = try lex(arena, source) };
    try p.file();
    var rules: ir.Rules = .init(p.dbu_nm orelse Decimal.fromInt(1));
    if (p.dbu_nm == null) try report.add(.warning, .assumed, 0, "no UNITS DATABASE MICRONS: " ++
        "1 nm database units assumed", .{});
    const lt: Opt = .{ .key = .cmp, .value = .{ .name = try rules.graph.intern(arena, "lt") } };
    var l: Lower = .{
        .path = opts.path,
        .arena = arena,
        .report = report,
        .rules = &rules,
        .layers = p.layers.items,
        .lt = lt,
    };
    try l.layerRows(opts.layer_names);
    for (p.layers.items, 0..) |*lay, i| try l.checks(lay, i);
    if (p.grid) |g| {
        const ext = try rules.graph.node(arena, .extent, &.{}, &.{});
        const at: At = .{ "", "manufacturinggrid", "MANUFACTURINGGRID", g.line };
        try l.check(at, .off_grid, &.{ext}, &.{len(.value, g.value, 0)});
    }
    if (p.grid) |g| rules.grid_nm = g.value.mul(Decimal.fromInt(1000));
    try p.flushTally();
    report.sortByLine();
    assert(rules.layers.items.len == p.layers.items.len);
    return rules;
}

/// `a` against `b`, exactly.
pub fn order(a: Decimal, b: Decimal) std.math.Order {
    if ((a.coef < 0) != (b.coef < 0)) return if (a.coef < 0) .lt else .gt;
    if (a.coef == 0 or b.coef == 0) return std.math.order(a.coef, b.coef);
    const flip = a.coef < 0;
    const ma = magnitude(a);
    const mb = magnitude(b);
    const o = if (ma != mb) std.math.order(ma, mb) else blk: {
        // Same order of magnitude, so the exponents differ by at most 18
        // digits and the aligned coefficients fit an i128.
        const e = @min(a.exp, b.exp);
        assert(a.exp - e <= 19);
        assert(b.exp - e <= 19);
        const x = @as(i128, @abs(a.coef)) * pow10(@intCast(a.exp - e));
        const y = @as(i128, @abs(b.coef)) * pow10(@intCast(b.exp - e));
        break :blk std.math.order(x, y);
    };
    return if (flip) o.invert() else o;
}

/// `a + b`, or null when it needs more than 18 digits.
pub fn add(a: Decimal, b: Decimal) ?Decimal {
    if (a.isZero()) return b;
    if (b.isZero()) return a;
    const e = @min(a.exp, b.exp);
    if (a.exp - e > 30 or b.exp - e > 30) return null;
    const sum = @as(i128, a.coef) * pow10(@intCast(a.exp - e)) +
        @as(i128, b.coef) * pow10(@intCast(b.exp - e));
    var s = sum;
    var exp: i32 = e;
    while (s != 0 and @rem(s, 10) == 0) : (exp += 1) s = @divExact(s, 10);
    if (s > std.math.maxInt(i64) or s < std.math.minInt(i64)) return null;
    if (exp > decimal.exp_max or exp < -decimal.exp_max) return null;
    const out = Decimal.fromInt(@intCast(s)).shift(@intCast(exp));
    assert(out.coef == s);
    return out;
}

// ---- private ----

/// The longest keyword looked up; longer words are unknown.
const keyword_len_max = 40;

const Tok = struct { text: []const u8, line: u32 };

const Error = Allocator.Error;

/// Words, `;`, `(` and `)`, and quoted strings (with their quotes). `#`
/// starts a comment to the end of the line.
fn lex(arena: Allocator, source: []const u8) Allocator.Error![]const Tok {
    var out: std.ArrayList(Tok) = .empty;
    var line: u32 = 1;
    var i: usize = 0;
    while (i < source.len) {
        const ch = source[i];
        if (ch == '\n') line += 1;
        if (std.ascii.isWhitespace(ch)) {
            i += 1;
            continue;
        }
        if (ch == '#') {
            i = std.mem.indexOfScalarPos(u8, source, i, '\n') orelse source.len;
            continue;
        }
        const start = i;
        if (ch == '"') {
            const close = std.mem.indexOfScalarPos(u8, source, i + 1, '"') orelse (source.len - 1);
            i = close + 1;
        } else if (ch == ';' or ch == '(' or ch == ')') {
            i += 1;
        } else {
            while (i < source.len and !std.ascii.isWhitespace(source[i]) and
                source[i] != ';' and source[i] != '#') i += 1;
        }
        try out.append(arena, .{ .text = source[start..i], .line = line });
        line += @intCast(std.mem.count(u8, source[start..i], "\n"));
    }
    assert(i >= source.len);
    return out.items;
}

/// What a statement keyword becomes.
const Action = enum { lower, deferred, skipped };

/// Statements inside a `LAYER` block that are not lowered, and why.
const layer_rows = std.StaticStringMap(struct { Action, []const u8 }).initComptime(.{
    .{ "DIRECTION", .{ .skipped, "router data" } },
    .{ "PITCH", .{ .skipped, "router data" } },
    .{ "DIAGPITCH", .{ .skipped, "router data" } },
    .{ "OFFSET", .{ .skipped, "router data" } },
    .{ "DIAGWIDTH", .{ .skipped, "router data" } },
    .{ "DIAGSPACING", .{ .skipped, "router data" } },
    .{ "WIREEXTENSION", .{ .skipped, "router data" } },
    .{ "MASK", .{ .skipped, "router data" } },
    .{ "RESISTANCE", .{ .deferred, "electrical data: the PEX stack (phase 9)" } },
    .{ "CAPACITANCE", .{ .deferred, "electrical data: the PEX stack (phase 9)" } },
    .{ "EDGECAPACITANCE", .{ .deferred, "electrical data: the PEX stack (phase 9)" } },
    .{ "THICKNESS", .{ .deferred, "electrical data: the PEX stack (phase 9)" } },
    .{ "HEIGHT", .{ .deferred, "electrical data: the PEX stack (phase 9)" } },
    .{ "SHRINKAGE", .{ .deferred, "electrical data: the PEX stack (phase 9)" } },
    .{ "CAPMULTIPLIER", .{ .deferred, "electrical data: the PEX stack (phase 9)" } },
    .{ "DCCURRENTDENSITY", .{ .deferred, "current-density limits have no canonical form yet" } },
    .{ "ACCURRENTDENSITY", .{ .deferred, "current-density limits have no canonical form yet" } },
    .{ "MINIMUMDENSITY", .{ .deferred, "density limits: no canonical density op yet" } },
    .{ "MAXIMUMDENSITY", .{ .deferred, "density limits: no canonical density op yet" } },
    .{ "DENSITYCHECKWINDOW", .{ .deferred, "density limits: no canonical density op yet" } },
    .{ "DENSITYCHECKSTEP", .{ .deferred, "density limits: no canonical density op yet" } },
    .{ "FILLACTIVESPACING", .{ .deferred, "density limits: no canonical density op yet" } },
    .{ "PROPERTY", .{ .deferred, "LEF58 properties: rules in a nested syntax, read later" } },
    .{ "MINIMUMCUT", .{ .deferred, "not lowered yet" } },
    .{ "MINSTEP", .{ .deferred, "not lowered yet" } },
    .{ "MINSIZE", .{ .deferred, "not lowered yet" } },
    .{ "PROTRUSIONWIDTH", .{ .deferred, "not lowered yet" } },
    .{ "PREFERENCLOSURE", .{ .deferred, "a preference for routers, not a rule" } },
    .{ "ARRAYSPACING", .{ .deferred, "not lowered yet" } },
    .{ "MAXFLOATINGAREA", .{ .deferred, "not lowered yet" } },
    .{ "ANTENNAMODEL", .{ .deferred, antenna_why } },
});

const antenna_why = "antenna ratios: the canonical vocabulary has no antenna op yet";

/// Top-level statements that are not lowered, and why.
const top_rows = std.StaticStringMap(struct { Action, []const u8 }).initComptime(.{
    .{ "VERSION", .{ .skipped, "format version" } },
    .{ "BUSBITCHARS", .{ .skipped, "name syntax" } },
    .{ "DIVIDERCHAR", .{ .skipped, "name syntax" } },
    .{ "NAMESCASESENSITIVE", .{ .skipped, "name syntax" } },
    .{ "USEMINSPACING", .{ .skipped, "router data" } },
    .{ "CLEARANCEMEASURE", .{ .skipped, "router data" } },
    .{ "NOWIREEXTENSIONATPIN", .{ .skipped, "router data" } },
    .{ "FIXEDMASK", .{ .skipped, "router data" } },
    .{ "MAXVIASTACK", .{ .deferred, "not lowered yet" } },
    .{ "PROPERTY", .{ .deferred, "LEF58 properties: rules in a nested syntax, read later" } },
});

/// Blocks skipped whole, to `END <name>`, and why.
const blocks = std.StaticStringMap([]const u8).initComptime(.{
    .{ "VIA", "fixed via definitions: cells, not rules; read later" },
    .{ "VIARULE", "via rules: their enclosures repeat the cut layers'; read later" },
    .{ "SITE", "placement sites, not rules" },
    .{ "MACRO", "a cell, not technology" },
    .{ "NONDEFAULTRULE", "non-default routing rules; read later" },
});

const Tally = struct { action: Action, line: u32, count: u32, why: []const u8 };

const Parser = struct {
    arena: Allocator,
    report: *ir.Report,
    toks: []const Tok,
    i: usize = 0,
    layers: std.ArrayList(Layer) = .empty,
    dbu_nm: ?Decimal = null,
    grid: ?Val = null,
    tally: std.StringArrayHashMapUnmanaged(Tally) = .empty,

    fn file(p: *Parser) Allocator.Error!void {
        var guard: usize = 0;
        while (p.i < p.toks.len) : (guard += 1) {
            assert(guard <= p.toks.len); // each pass consumes a token
            const t = p.toks[p.i];
            var buf: [keyword_len_max]u8 = undefined;
            const kw = upper(&buf, t.text);
            if (eql(kw, "LAYER")) {
                try p.layer();
            } else if (eql(kw, "UNITS")) {
                try p.units();
            } else if (blocks.get(kw)) |why| {
                const kind = if (eql(kw, "VIARULE") and p.generate()) "VIARULE GENERATE" else kw;
                try p.note(.deferred, kind, t.line, why);
                try p.skipBlock(if (p.i + 1 < p.toks.len) p.toks[p.i + 1].text else "");
            } else if (eql(kw, "PROPERTYDEFINITIONS") or eql(kw, "BEGINEXT")) {
                try p.note(.deferred, kw, t.line, "property and extension definitions; read later");
                try p.skipBlock(if (eql(kw, "BEGINEXT")) "" else "PROPERTYDEFINITIONS");
            } else if (eql(kw, "SPACING")) {
                try p.note(.deferred, "SPACING block", t.line, "same-net spacings; read later");
                try p.skipBlock("SPACING");
            } else if (eql(kw, "END")) {
                p.i += 2; // END LIBRARY
            } else {
                try p.topStatement(kw);
            }
        }
        assert(p.i >= p.toks.len);
    }

    fn topStatement(p: *Parser, kw: []const u8) Allocator.Error!void {
        const st = try p.statement();
        if (st.len == 0) return;
        const line = st[0].line;
        if (eql(kw, "MANUFACTURINGGRID")) {
            p.grid = try p.single(st) orelse return;
        } else if (top_rows.get(kw)) |row| {
            try p.note(row[0], kw, line, row[1]);
        } else if (std.mem.startsWith(u8, kw, "ANTENNA")) {
            try p.note(.deferred, kw, line, antenna_why);
        } else {
            try p.unknown(line, "unknown statement '{s}'", .{st[0].text});
        }
    }

    /// The tokens up to the next `;`, which is consumed; empty for `;` alone.
    fn statement(p: *Parser) Allocator.Error![]const Tok {
        assert(p.i < p.toks.len);
        const start = p.i;
        while (p.i < p.toks.len and !eql(p.toks[p.i].text, ";")) p.i += 1;
        const st = p.toks[start..p.i];
        if (p.i >= p.toks.len) {
            try p.unknown(p.toks[start].line, "'{s}' has no ';'", .{p.toks[start].text});
        } else p.i += 1;
        assert(p.i > start);
        return st;
    }

    /// `VIARULE name GENERATE`: the third token of the block.
    fn generate(p: *const Parser) bool {
        return p.i + 2 < p.toks.len and eqlUpper(p.toks[p.i + 2].text, "GENERATE");
    }

    /// Past the `END <name>` that closes the block at `p.i` (`ENDEXT` when
    /// `name` is empty).
    fn skipBlock(p: *Parser, name: []const u8) Allocator.Error!void {
        const line = p.toks[p.i].line;
        var j = p.i + 1;
        while (j < p.toks.len) : (j += 1) {
            const t = p.toks[j].text;
            if (name.len == 0 and eqlUpper(t, "ENDEXT")) break;
            if (name.len > 0 and eqlUpper(t, "END") and j + 1 < p.toks.len and
                std.mem.eql(u8, p.toks[j + 1].text, name)) break;
        }
        if (j >= p.toks.len) {
            try p.unknown(line, "block '{s}' has no END", .{name});
            p.i = p.toks.len;
            return;
        }
        p.i = j + @as(usize, if (name.len == 0) 1 else 2);
        assert(p.i <= p.toks.len);
    }

    fn units(p: *Parser) Allocator.Error!void {
        p.i += 1;
        while (p.i < p.toks.len and !eqlUpper(p.toks[p.i].text, "END")) {
            const st = try p.statement();
            if (st.len == 0) continue;
            if (st.len == 3 and eqlUpper(st[0].text, "DATABASE")) {
                const n = std.fmt.parseInt(i64, st[2].text, 10) catch 0;
                const ok = n > 0 and eqlUpper(st[1].text, "MICRONS");
                p.dbu_nm = if (ok) Decimal.fromInt(1000).divInt(n) else null;
                if (p.dbu_nm == null) try p.unknown(st[0].line, "DATABASE MICRONS '{s}'", .{
                    st[2].text,
                });
            } else try p.note(.skipped, "UNITS (other than DATABASE)", st[0].line, "tool units");
        }
        p.i += 2; // END UNITS
    }

    fn layer(p: *Parser) Allocator.Error!void {
        const line = p.toks[p.i].line;
        if (p.i + 1 >= p.toks.len) return p.unknown(line, "LAYER without a name", .{});
        var lay: Layer = .{ .name = p.toks[p.i + 1].text, .line = line };
        p.i += 2;
        var guard: usize = 0;
        const closed = while (p.i < p.toks.len) : (guard += 1) {
            assert(guard <= p.toks.len);
            if (eqlUpper(p.toks[p.i].text, "END")) {
                const closes = p.i + 1 < p.toks.len and eql(p.toks[p.i + 1].text, lay.name);
                const at = p.toks[p.i].line;
                if (!closes) try p.unknown(at, "END does not name '{s}'", .{lay.name});
                p.i += 2;
                break true;
            }
            const st = try p.statement();
            if (st.len > 0) try p.layerStatement(&lay, st);
        } else false;
        if (!closed) try p.unknown(line, "LAYER '{s}' has no END", .{lay.name});
        try p.layers.append(p.arena, lay);
    }

    fn layerStatement(p: *Parser, lay: *Layer, st: []const Tok) Allocator.Error!void {
        assert(st.len >= 1);
        var buf: [keyword_len_max]u8 = undefined;
        const kw = upper(&buf, st[0].text);
        const line = st[0].line;
        if (eql(kw, "TYPE")) {
            var b2: [keyword_len_max]u8 = undefined;
            const word = if (st.len == 2 and st[1].text.len <= b2.len) st[1].text else "";
            lay.kind = std.meta.stringToEnum(Kind, std.ascii.lowerString(&b2, word));
            if (lay.kind == null) try p.unknown(line, "TYPE of '{s}'", .{lay.name});
        } else if (eql(kw, "WIDTH")) {
            lay.width = try p.single(st);
        } else if (eql(kw, "MINWIDTH")) {
            lay.min_width = try p.single(st);
        } else if (eql(kw, "MAXWIDTH")) {
            lay.max_width = try p.single(st);
        } else if (eql(kw, "AREA")) {
            lay.area = try p.single(st);
        } else if (eql(kw, "MINENCLOSEDAREA")) {
            lay.enclosed_area = try p.single(st);
        } else if (eql(kw, "SPACING")) {
            try p.spacing(lay, st);
        } else if (eql(kw, "SPACINGTABLE")) {
            try p.spacingTable(lay, st);
        } else if (eql(kw, "ENCLOSURE")) {
            try p.enclosure(lay, st);
        } else if (std.mem.startsWith(u8, kw, "ANTENNA")) {
            try p.note(.deferred, kw, line, antenna_why);
        } else if (layer_rows.get(kw)) |row| {
            try p.note(row[0], kw, line, row[1]);
            if (eql(kw, "DCCURRENTDENSITY") or eql(kw, "ACCURRENTDENSITY")) try p.currentTable(st);
        } else {
            try p.unknown(line, "unknown statement '{s}' in '{s}'", .{ st[0].text, lay.name });
        }
    }

    /// A current-density table (`... FREQUENCY ...; WIDTH ...; TABLEENTRIES
    /// ...;`) holds more `;` than one statement: consume it to `TABLEENTRIES`.
    fn currentTable(p: *Parser, st: []const Tok) Allocator.Error!void {
        if (st.len < 3 or Decimal.parse(st[2].text) != null) return;
        if (eqlUpper(st[2].text, "TABLEENTRIES")) return;
        var guard: usize = 0;
        while (p.i < p.toks.len) : (guard += 1) {
            assert(guard <= p.toks.len);
            const next = try p.statement();
            if (eqlUpper(next[0].text, "TABLEENTRIES")) break;
        }
    }

    fn spacing(p: *Parser, lay: *Layer, st: []const Tok) Allocator.Error!void {
        if (st.len < 2) return p.unknown(st[0].line, "SPACING lacks its value", .{});
        const s: Val = .{ .value = try p.dec(st[1]) orelse return, .line = st[0].line };
        const rest = st[2..];
        assert(rest.len + 2 == st.len);
        var buf: [keyword_len_max]u8 = undefined;
        const opt = if (rest.len > 0) upper(&buf, rest[0].text) else "";
        const form: @FieldType(Spacing, "form") = if (rest.len == 0)
            .plain
        else if (eql(opt, "RANGE") and rest.len == 3)
            .{ .range = .{ try p.dec(rest[1]) orelse return, try p.dec(rest[2]) orelse return } }
        else if (eql(opt, "ENDOFLINE") and rest.len == 4 and eqlUpper(rest[2].text, "WITHIN"))
            .{ .eol = .{ try p.dec(rest[1]) orelse return, try p.dec(rest[3]) orelse return } }
        else if (eql(opt, "SAMENET") and rest.len == 1)
            .same_net
        else if (eql(opt, "LAYER") and rest.len == 2 and lay.kind == .cut)
            .{ .layer = rest[1].text }
        else {
            const kind = try p.arena.print("SPACING {s}", .{opt});
            return p.note(.deferred, kind, s.line, "a spacing form not lowered yet");
        };
        try lay.spacings.append(p.arena, .{ .line = s.line, .value = s.value, .form = form });
    }

    fn spacingTable(p: *Parser, lay: *Layer, st: []const Tok) Allocator.Error!void {
        const line = st[0].line;
        if (st.len < 2 or !eqlUpper(st[1].text, "PARALLELRUNLENGTH")) {
            const form = if (st.len > 1) st[1].text else "";
            const kind = try p.arena.print("SPACINGTABLE {s}", .{form});
            return p.note(.deferred, kind, line, "a spacing table form not lowered yet");
        }
        var prl: std.ArrayList(Decimal) = .empty;
        var widths: std.ArrayList(Decimal) = .empty;
        var cells: std.ArrayList(Decimal) = .empty;
        var i: usize = 2;
        while (i < st.len and !eqlUpper(st[i].text, "WIDTH")) : (i += 1) {
            try prl.append(p.arena, try p.dec(st[i]) orelse return);
        }
        const n = prl.items.len;
        while (i < st.len) : (i += 2 + n) {
            if (!eqlUpper(st[i].text, "WIDTH") or i + 2 + n > st.len) {
                return p.unknown(st[i].line, "a SPACINGTABLE row is WIDTH and {d} spacings", .{n});
            }
            try widths.append(p.arena, try p.dec(st[i + 1]) orelse return);
            for (st[i + 2 ..][0..n]) |t| try cells.append(p.arena, try p.dec(t) orelse return);
        }
        if (n == 0 or widths.items.len == 0) return p.unknown(line, "SPACINGTABLE is empty", .{});
        if (lay.table != null) return p.note(.deferred, "second SPACINGTABLE", line, "not read");
        assert(cells.items.len == n * widths.items.len);
        lay.table = .{
            .line = line,
            .prl = prl.items,
            .widths = widths.items,
            .cells = cells.items,
        };
    }

    fn enclosure(p: *Parser, lay: *Layer, st: []const Tok) Allocator.Error!void {
        var side: Side = .both;
        var at: usize = 1;
        if (st.len > 1) {
            if (eqlUpper(st[1].text, "BELOW")) side = .below;
            if (eqlUpper(st[1].text, "ABOVE")) side = .above;
            if (side != .both) at = 2;
        }
        if (st.len != at + 2) {
            const kind = "ENCLOSURE with WIDTH, LENGTH or EOL";
            return p.note(.deferred, kind, st[0].line, "not lowered yet");
        }
        const a = try p.dec(st[at]) orelse return;
        const b = try p.dec(st[at + 1]) orelse return;
        const lo, const hi = if (order(a, b) == .gt) .{ b, a } else .{ a, b };
        assert(order(lo, hi) != .gt);
        const e: Enclosure = .{ .line = st[0].line, .side = side, .lo = lo, .hi = hi };
        try lay.enclosures.append(p.arena, e);
    }

    /// The value of `KEYWORD number`; with more after it, a `deferred` row.
    fn single(p: *Parser, st: []const Tok) Allocator.Error!?Val {
        if (st.len < 2) {
            try p.unknown(st[0].line, "'{s}' lacks its value", .{st[0].text});
            return null;
        }
        if (st.len > 2) {
            const kind = try p.arena.print("{s} with options", .{st[0].text});
            try p.note(.deferred, kind, st[0].line, "not lowered yet");
            return null;
        }
        return .{ .value = try p.dec(st[1]) orelse return null, .line = st[0].line };
    }

    fn dec(p: *Parser, t: Tok) Allocator.Error!?Decimal {
        if (Decimal.parse(t.text)) |d| return d;
        try p.unknown(t.line, "'{s}' is not a number", .{t.text});
        return null;
    }

    fn unknown(p: *Parser, line: u32, comptime fmt: []const u8, args: anytype) Error!void {
        try p.report.add(.@"error", .unknown_construct, line, fmt, args);
    }

    fn note(
        p: *Parser,
        action: Action,
        kind: []const u8,
        line: u32,
        why: []const u8,
    ) Allocator.Error!void {
        assert(action != .lower);
        const got = try p.tally.getOrPut(p.arena, kind);
        if (got.found_existing) {
            got.value_ptr.count += 1;
            return;
        }
        got.key_ptr.* = try p.arena.dupe(u8, kind);
        got.value_ptr.* = .{ .action = action, .line = line, .count = 1, .why = why };
    }

    /// One row per statement kind not lowered: its first line and its count.
    fn flushTally(p: *Parser) Allocator.Error!void {
        for (p.tally.keys(), p.tally.values()) |kind, t| {
            const code: schema.Code = if (t.action == .deferred) .deferred else .skipped;
            try p.report.add(.info, code, t.line, "{s}: {d} statement(s), not lowered: {s}", .{
                kind, t.count, t.why,
            });
        }
    }
};

/// Canonical layers and checks from the parsed `Layer` rows.
const Lower = struct {
    path: []const u8,
    arena: Allocator,
    report: *ir.Report,
    rules: *ir.Rules,
    layers: []const Layer,
    /// `cmp lt`: LEF's minimums are "greater than or equal to" the value.
    lt: Opt,

    fn layerRows(l: *Lower, names: []const GdsName) Allocator.Error!void {
        const g = &l.rules.graph;
        for (l.layers) |lay| {
            const gds = for (names) |n| {
                if (std.mem.eql(u8, n.name, lay.name)) break n;
            } else null;
            const n = try g.intern(l.arena, lay.name);
            const expr = if (gds) |x| try g.node(l.arena, .gds, &.{}, &.{
                .{ .key = .layer, .value = .{ .int = x.layer } },
                .{ .key = .datatype, .value = .{ .int = x.datatype } },
            }) else try g.node(l.arena, .named, &.{}, &.{
                .{ .key = .what, .value = .{ .name = n } },
            });
            if (gds == null) try l.report.add(.warning, .assumed, lay.line, "layer '{s}' has no " ++
                "GDS number (give layer_names): a named placeholder", .{lay.name});
            if (lay.kind == null) try l.report.add(
                .@"error",
                .unknown_construct,
                lay.line,
                "'{s}' has no TYPE",
                .{lay.name},
            );
            const purpose = if (lay.kind) |k| @tagName(k) else "";
            try l.rules.layers.append(l.arena, .{ .name = n, .expr = expr, .purpose = purpose });
        }
        assert(l.rules.layers.items.len == l.layers.len);
    }

    /// The checks of layer `i`, in the order the writer prints them.
    fn checks(l: *Lower, lay: *const Layer, i: usize) Allocator.Error!void {
        assert(i < l.layers.len);
        const g = &l.rules.graph;
        const me = try g.ref(l.arena, try g.intern(l.arena, lay.name));
        const name = lay.name;
        if (lay.min_width orelse lay.width) |v| {
            const kw: []const u8 = if (lay.min_width != null) "MINWIDTH" else "WIDTH";
            try l.check(.{ name, "width", kw, v.line }, .width, &.{me}, &.{ value(v), l.lt });
        }
        if (lay.min_width != null) if (lay.width) |v| try l.report.add(
            .info,
            .skipped,
            v.line,
            "WIDTH of '{s}': the default routing width; MINWIDTH is the check",
            .{name},
        );
        if (lay.max_width) |v| {
            const at: At = .{ name, "maxwidth", "MAXWIDTH", v.line };
            try l.check(at, .max_width, &.{me}, &.{value(v)});
        }
        for (lay.spacings.items) |s| try l.spacing(lay, me, s);
        if (lay.table) |t| try l.table(name, me, t);
        if (lay.area) |v| {
            try l.check(.{ name, "area", "AREA", v.line }, .area, &.{me}, &.{ area(v), l.lt });
        }
        if (lay.enclosed_area) |v| {
            const holes = try g.node(l.arena, .holes, &.{me}, &.{});
            const at: At = .{ name, "minenclosedarea", "MINENCLOSEDAREA", v.line };
            try l.check(at, .area, &.{holes}, &.{ area(v), l.lt });
        }
        for ([_]Side{ .below, .above }) |side| for (lay.enclosures.items) |e| {
            if (e.side == side or e.side == .both) try l.enclosure(lay, me, i, side, e);
        };
        if (lay.kind != .cut and lay.enclosures.items.len > 0) try l.report.add(
            .@"error",
            .unknown_construct,
            lay.enclosures.items[0].line,
            "ENCLOSURE on '{s}', not a cut layer",
            .{name},
        );
    }

    fn spacing(l: *Lower, lay: *const Layer, me: NodeId, s: Spacing) Allocator.Error!void {
        const g = &l.rules.graph;
        var opts: std.ArrayList(Opt) = .empty;
        try opts.appendSlice(l.arena, &.{ len(.value, s.value, 0), l.lt });
        var inputs: [2]NodeId = .{ me, me };
        var n: usize = 1;
        switch (s.form) {
            .plain => {},
            .range => |r| try opts.appendSlice(l.arena, &.{
                len(.wide_width, r[0], 0), len(.wide_width_max, r[1], 0),
            }),
            .eol => |e| try opts.appendSlice(l.arena, &.{
                len(.eol_width, e[0], 0), len(.eol_within, e[1], 0),
            }),
            .same_net => try opts.append(l.arena, flag(.same_net)),
            .layer => |other| {
                const known = for (l.layers) |x| {
                    if (std.mem.eql(u8, x.name, other)) break true;
                } else false;
                if (!known) return l.report.add(.@"error", .unknown_construct, s.line, "SPACING " ++
                    "LAYER '{s}' of '{s}' names no layer", .{ other, lay.name });
                inputs[1] = try g.ref(l.arena, try g.intern(l.arena, other));
                n = 2;
            },
        }
        assert(opts.items.len >= 2);
        try l.check(.{ lay.name, "spacing", "SPACING", s.line }, .space, inputs[0..n], opts.items);
    }

    fn table(l: *Lower, name: []const u8, me: NodeId, t: Table) Allocator.Error!void {
        const cols = t.prl.len;
        assert(t.cells.len == cols * t.widths.len);
        var monotone = true;
        for (t.widths, 0..) |w, i| for (t.prl, 0..) |p, j| {
            const s = t.cells[i * cols + j];
            if (i > 0 and order(s, t.cells[(i - 1) * cols + j]) == .lt) monotone = false;
            if (j > 0 and order(s, t.cells[i * cols + j - 1]) == .lt) monotone = false;
            var opts: [4]Opt = undefined;
            var n: usize = 0;
            for ([_]Opt{ len(.value, s, 0), l.lt }) |o| {
                opts[n] = o;
                n += 1;
            }
            if (i > 0) opts[n] = len(.wide_width, w, 1);
            n += @intFromBool(i > 0);
            if (j > 0) opts[n] = len(.min_projection, p, 1);
            n += @intFromBool(j > 0);
            const what = if (i == 0 and j == 0) "spacing" else try l.arena.print("prl.{d}.{d}", .{
                i, j,
            });
            const kw = "SPACINGTABLE PARALLELRUNLENGTH";
            try l.check(.{ name, what, kw, t.line }, .space, &.{me}, opts[0..n]);
        };
        if (!monotone) try l.report.add(.warning, .conservative, t.line, "SPACINGTABLE of '{s}' " ++
            "decreases along a row or column: its cells as separate checks flag more", .{name});
    }

    fn enclosure(
        l: *Lower,
        lay: *const Layer,
        me: NodeId,
        i: usize,
        side: Side,
        e: Enclosure,
    ) Allocator.Error!void {
        assert(side != .both);
        const g = &l.rules.graph;
        const metal = neighbour(l.layers, i, side) orelse {
            if (e.side == .both) return;
            return l.report.add(.@"error", .unknown_construct, e.line, "ENCLOSURE {t} of '{s}': " ++
                "no routing layer {t} it", .{ side, lay.name, side });
        };
        const outer = try g.ref(l.arena, try g.intern(l.arena, metal));
        const base = try l.arena.print("enclosure.{t}", .{side});
        const at: At = .{ lay.name, base, "ENCLOSURE", e.line };
        try l.check(at, .enclose, &.{ me, outer }, &.{ len(.value, e.lo, 0), l.lt });
        if (order(e.lo, e.hi) == .eq) return;
        const what = try l.arena.print("{s}.opposite", .{base});
        const opposite: At = .{ lay.name, what, "ENCLOSURE", e.line };
        try l.check(opposite, .enclose, &.{ me, outer }, &.{
            len(.value, e.hi, 0), l.lt, flag(.directional),
        });
    }

    /// A check, unless the same rule is already one (`SPACING 2` and a
    /// table's first cell 2). Its id is `<layer>.<what>` (`what` alone for no
    /// layer), with `.2`, `.3`, ... when that is taken.
    fn check(
        l: *Lower,
        at: At,
        op: schema.Op,
        inputs: []const NodeId,
        opts: []const Opt,
    ) Allocator.Error!void {
        assert(schema.info(op).check);
        const expr = try l.rules.graph.node(l.arena, op, inputs, opts);
        for (l.rules.checks.items) |c| if (c.expr == expr) return;
        const layer, const what, const keyword, const line = at;
        const base = if (layer.len == 0) what else try l.arena.print("{s}.{s}", .{ layer, what });
        var id = base;
        var n: u32 = 1;
        while (l.taken(id)) : (n += 1) {
            assert(n <= l.rules.checks.items.len + 1);
            id = try l.arena.print("{s}.{d}", .{ base, n + 1 });
        }
        const msg = try l.arena.print("{s} (line {d})", .{ keyword, line });
        try l.rules.checks.append(l.arena, .{
            .id = id,
            .stage = .drc,
            .message = msg,
            .expr = expr,
            .file = l.path,
            .line = line,
        });
    }

    fn taken(l: *const Lower, s: []const u8) bool {
        for (l.rules.checks.items) |c| if (std.mem.eql(u8, c.id, s)) return true;
        return false;
    }
};

/// Where a check comes from: its layer (or ""), what it is, the statement keyword, the line.
const At = struct { []const u8, []const u8, []const u8, u32 };

/// The nearest routing layer below or above layer `i`, by file order.
fn neighbour(layers: []const Layer, i: usize, side: Side) ?[]const u8 {
    assert(side != .both);
    assert(i < layers.len);
    if (side == .below) {
        var j = i;
        while (j > 0) {
            j -= 1;
            if (layers[j].kind == .routing) return layers[j].name;
        }
        return null;
    }
    for (layers[i + 1 ..]) |x| if (x.kind == .routing) return x.name;
    return null;
}

fn value(v: Val) Opt {
    return len(.value, v.value, 0);
}

fn area(v: Val) Opt {
    return .{ .key = .value, .value = .{ .area = v.value } };
}

fn flag(key: schema.Key) Opt {
    return .{ .key = key, .value = .{ .flag = true } };
}

fn len(key: schema.Key, um: Decimal, dbu: i32) Opt {
    return .{ .key = key, .value = .{ .len = .{ .um = um, .dbu = Decimal.fromInt(dbu) } } };
}

fn upper(buf: *[keyword_len_max]u8, s: []const u8) []const u8 {
    if (s.len > buf.len) return "";
    return std.ascii.upperString(buf, s);
}

fn eql(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

fn eqlUpper(a: []const u8, b: []const u8) bool {
    return std.ascii.eqlIgnoreCase(a, b);
}

/// Digits before the point, plus the exponent: the order of magnitude.
fn magnitude(d: Decimal) i32 {
    assert(d.coef != 0);
    var digits: i32 = 0;
    var c: u64 = @abs(d.coef);
    while (c > 0) : (c /= 10) digits += 1;
    return digits + d.exp;
}

fn pow10(k: u8) i128 {
    assert(k <= 38);
    var v: i128 = 1;
    for (0..k) |_| v *= 10;
    return v;
}

const test_lef =
    \\VERSION 5.7 ;
    \\UNITS
    \\  DATABASE MICRONS 1000 ;
    \\END UNITS
    \\MANUFACTURINGGRID 0.005 ;
    \\LAYER poly
    \\  TYPE MASTERSLICE ;
    \\END poly
    \\LAYER m1
    \\  TYPE ROUTING ;
    \\  DIRECTION HORIZONTAL ;
    \\  WIDTH 0.14 ; # default and minimum
    \\  SPACINGTABLE
    \\     PARALLELRUNLENGTH 0 1.0
    \\     WIDTH 0 0.14 0.14
    \\     WIDTH 3 0.28 0.3 ;
    \\  AREA 0.083 ;
    \\  MINENCLOSEDAREA 0.14 ;
    \\  ANTENNAAREARATIO 400 ;
    \\END m1
    \\LAYER v1
    \\  TYPE CUT ;
    \\  WIDTH 0.15 ;
    \\  SPACING 0.17 ;
    \\  SPACING 0.29 ADJACENTCUTS 3 WITHIN 0.311 ;
    \\  ENCLOSURE BELOW 0.055 0.085 ;
    \\  ENCLOSURE ABOVE 0.055 0.055 ;
    \\END v1
    \\LAYER m2
    \\  TYPE ROUTING ;
    \\  MINWIDTH 0.23 ;
    \\  WIDTH 0.28 ;
    \\  MAXWIDTH 30 ;
    \\  SPACING 0.23 ;
    \\  SPACING 0.3 RANGE 10.005 999 ;
    \\  FROB 1 ;
    \\END m2
    \\VIA v12 DEFAULT
    \\  LAYER v1 ;
    \\  RECT -0.075 -0.075 0.075 0.075 ;
    \\END v12
    \\END LIBRARY
    \\
;

fn findCheck(rules: *const ir.Rules, id: []const u8) ?ir.Check {
    for (rules.checks.items) |c| if (std.mem.eql(u8, c.id, id)) return c;
    return null;
}

fn hasRow(report: *const ir.Report, code: schema.Code, line: u32) bool {
    for (report.entries.items) |e| if (e.code == code and e.line == line) return true;
    return false;
}

test "a technology LEF lowers to checks, and the rest is rows with lines" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var report: ir.Report = .init(arena);
    const names = [_]GdsName{.{ .name = "m1", .layer = 68, .datatype = 20 }};
    const rules = try read(arena, test_lef, .{ .layer_names = &names }, &report);
    const g = &rules.graph;
    try std.testing.expectEqual(@as(usize, 4), rules.layers.items.len);
    try std.testing.expectEqual(schema.Op.gds, g.opOf(rules.layers.items[1].expr));
    try std.testing.expectEqual(schema.Op.named, g.opOf(rules.layers.items[0].expr));
    try std.testing.expectEqualStrings("cut", rules.layers.items[2].purpose);
    const w = findCheck(&rules, "m1.width").?;
    try std.testing.expect(g.opt(w.expr, .value).?.len.um.eql(Decimal.parse("0.14").?));
    try std.testing.expectEqualStrings("WIDTH (line 12)", w.message);
    // m2: MINWIDTH is the check, WIDTH a skipped row.
    try std.testing.expect(g.opt(findCheck(&rules, "m2.width").?.expr, .value).?.len.um.eql(
        Decimal.parse("0.23").?,
    ));
    try std.testing.expect(hasRow(&report, .skipped, 32));
    // The run-length table: cell (1, 1) is 0.3 from width 3+1dbu and run 1+1dbu.
    const cell = findCheck(&rules, "m1.prl.1.1").?;
    const ww = g.opt(cell.expr, .wide_width).?.len;
    try std.testing.expect(ww.eql(.{ .um = Decimal.fromInt(3), .dbu = Decimal.fromInt(1) }));
    const run = g.opt(cell.expr, .min_projection).?.len;
    try std.testing.expect(run.eql(.{ .um = Decimal.fromInt(1), .dbu = Decimal.fromInt(1) }));
    try std.testing.expect(g.opt(findCheck(&rules, "m1.spacing").?.expr, .wide_width) == null);
    const hole = findCheck(&rules, "m1.minenclosedarea").?.expr;
    try std.testing.expectEqual(schema.Op.holes, g.opOf(g.inputsOf(hole)[0]));
    // v1 below is m1 (0.055 all round, 0.085 on two opposite sides); above m2.
    const below = findCheck(&rules, "v1.enclosure.below.opposite").?;
    try std.testing.expect(g.opt(below.expr, .directional).?.flag);
    try std.testing.expectEqualStrings("m1", g.str(g.opt(g.inputsOf(below.expr)[1], .what).?.name));
    try std.testing.expect(findCheck(&rules, "v1.enclosure.above") != null);
    try std.testing.expect(findCheck(&rules, "v1.enclosure.above.opposite") == null);
    const range = findCheck(&rules, "m2.spacing.2").?;
    try std.testing.expect(g.opt(range.expr, .wide_width_max).?.len.um.eql(Decimal.fromInt(999)));
    try std.testing.expect(findCheck(&rules, "manufacturinggrid") != null);
    try std.testing.expect(rules.dbu_nm.eql(Decimal.fromInt(1)));
    try std.testing.expect(hasRow(&report, .deferred, 19)); // ANTENNAAREARATIO
    try std.testing.expect(hasRow(&report, .deferred, 25)); // SPACING ADJACENTCUTS
    try std.testing.expect(hasRow(&report, .unknown_construct, 36)); // FROB
    try std.testing.expect(hasRow(&report, .deferred, 38)); // VIA
    try std.testing.expect(hasRow(&report, .skipped, 11)); // DIRECTION
    try std.testing.expect(hasRow(&report, .assumed, 6)); // poly has no GDS number
    for (report.entries.items) |e| try std.testing.expect(e.line > 0);
}

test "order and add are exact" {
    const d = Decimal.parse;
    try std.testing.expectEqual(std.math.Order.lt, order(d("0.14").?, d("0.2").?));
    try std.testing.expectEqual(std.math.Order.gt, order(d("10").?, d("9.99").?));
    try std.testing.expectEqual(std.math.Order.lt, order(d("-1").?, d("0").?));
    try std.testing.expectEqual(std.math.Order.eq, order(d("0.50").?, d("0.5").?));
    try std.testing.expect(add(d("3.005").?, d("-0.001").?).?.eql(d("3.004").?));
    try std.testing.expect(add(d("0.1").?, d("0.2").?).?.eql(d("0.3").?));
}

test "sky130 nom tech LEF: met1, its table and the mcon enclosure" {
    const home = std.testing.environ.getPosix("HOME") orelse return error.SkipZigTest;
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const path = try std.fs.path.join(arena, &.{
        home, ".volare/sky130A/libs.ref/sky130_fd_sc_hd/techlef/sky130_fd_sc_hd__nom.tlef",
    });
    const cwd = std.Io.Dir.cwd();
    const text = cwd.readFileAlloc(std.testing.io, path, arena, .limited(1 << 24)) catch
        return error.SkipZigTest;
    var report: ir.Report = .init(arena);
    const rules = try read(arena, text, .{}, &report);
    const g = &rules.graph;
    try std.testing.expect(g.opt(findCheck(&rules, "met1.width").?.expr, .value).?.len.um.eql(
        Decimal.parse("0.14").?,
    ));
    const wide = findCheck(&rules, "met1.prl.1.0").?;
    try std.testing.expect(g.opt(wide.expr, .value).?.len.um.eql(Decimal.parse("0.28").?));
    const m = findCheck(&rules, "mcon.enclosure.above.opposite").?;
    try std.testing.expect(g.opt(m.expr, .value).?.len.um.eql(Decimal.parse("0.06").?));
    try std.testing.expect(findCheck(&rules, "mcon.enclosure.below") != null);
    for (report.entries.items) |e| try std.testing.expect(e.code != .unknown_construct);
}
