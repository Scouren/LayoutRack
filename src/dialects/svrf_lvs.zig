//! SVRF LVS statements ↔ canonical connects, devices and compare settings.
//! LayoutRack's own specification of what each statement means, as measured on
//! Calibre 2026.1 (docs/verification.md section 14):
//!
//! | SVRF | canonical |
//! |---|---|
//! | `TEXT LAYER t`, `PORT LAYER TEXT t` | `label(t, t)`: its texts name its nets, once |
//! | `ATTACH t r` | `label(r, t)` |
//! | `SCONNECT up low` | `soft(up, low)` |
//! | `LVS POWER NAME p`, `LVS GROUND NAME p` | `supply(p, power or ground)`, `?` is `*` |
//! | `DEVICE MP (m) seed l (G) l (S) l (D) l` | device `m`, class `mos4`, option `element` = `MP` |
//! | `[ PROPERTY W ...  W = (perim_co(seed,S) + ...) * 0.5 ]` | `W` = `gate_width`, ... |
//! | `CMACRO m args` | the `DMACRO m` body with its formals replaced, read in place |
//! | `TRACE PROPERTY e(m) p p t [ABSOLUTE]` | `tolerance(m, P, t / 100)` or `(m, P, 0, t)` |
//! | `LVS REDUCE PARALLEL\|SERIES t YES\|NO` | `parallel`/`series` of a class |
//! | `LVS REDUCE SEMI SERIES MOS YES` | `series` of `mos`, args `enable semi` |
//! | `LVS IGNORE PORTS NO` | `require_pins` |
//!
//! Report only (no canonical form): `LVS FILTER`, `RECOGNIZE`, `COMPONENT`, `UNIT`, and the
//! run settings (`LVS REPORT`, `SOURCE PATH`, ...), which the run's wrapper deck states.
//!
//! Contents:
//! - `pub const State = struct`, `pub fn collectMacros(c: *Ctx) Allocator.Error!void`
//! - `pub fn spec(c: *Ctx, kw: []const u8, st: Stmt) Allocator.Error!bool`
//! - `pub fn family(c: *Ctx, st: Stmt) Allocator.Error!bool`
//! - `pub fn connect(c: *W, k: ir.Connect) write_mod.Error!void`
//! - `pub fn body(c: *W) write_mod.Error!void`

const std = @import("std");
const ir = @import("../core/ir.zig");
const schema = @import("../core/schema.zig");
const decimal = @import("../core/decimal.zig");
const stmts = @import("../syntax/stmts.zig");
const svrf = @import("svrf.zig");
const write_mod = @import("../write.zig");
const Allocator = std.mem.Allocator;
const assert = std.debug.assert;
const Decimal = decimal.Decimal;
const Token = stmts.Token;
const Stmt = stmts.Stmt;
const Ctx = svrf.Ctx;
const W = svrf.W;
const eqlWord = stmts.eqlWord;

/// The deepest `CMACRO` inside a `CMACRO` read.
const macro_depth_max = 8;

/// What the LVS statements of one deck read so far.
pub const State = struct {
    /// `DMACRO` bodies by lower-case name.
    macros: std.StringHashMapUnmanaged(Macro) = .empty,
    /// `a`, NUL, `b` of each label lowered.
    labels: std.StringHashMapUnmanaged(void) = .empty,
    depth: u8 = 0,
};

const Macro = struct { formals: []const Token, body: []const Token };

fn isSym(t: Token, s: []const u8) bool {
    return t.kind == .symbol and std.mem.eql(u8, t.text, s);
}

fn at(t: []const Token, i: usize, word: []const u8) bool {
    return i < t.len and t[i].kind == .word and eqlWord(t[i].text, word);
}

/// Every `DMACRO name formals { body }` of the deck, before any statement is read, since a
/// `DEVICE` may call a macro the deck defines after it.
pub fn collectMacros(c: *Ctx) Allocator.Error!void {
    assert(c.lvs.macros.count() == 0);
    const toks = c.doc.tokens;
    var i: usize = 0;
    while (i < toks.len) : (i += 1) {
        if (!toks[i].bol or !at(toks, i, "DMACRO")) continue;
        var open = i + 1;
        while (open < toks.len and !isSym(toks[open], "{")) open += 1;
        if (open >= toks.len or open < i + 2) continue; // statement() reports it
        var depth: u32 = 0;
        var close = open;
        while (close < toks.len) : (close += 1) {
            if (isSym(toks[close], "{")) depth += 1;
            if (isSym(toks[close], "}")) {
                depth -= 1;
                if (depth == 0) break;
            }
        }
        const name = try c.lower(toks[i + 1].text);
        try c.lvs.macros.put(c.arena, name, .{
            .formals = toks[i + 2 .. open],
            .body = toks[open + 1 .. @min(close, toks.len)],
        });
        i = close;
    }
}

/// The LVS statement `kw` (a `spec` head) when it is one; false for any other.
pub fn spec(c: *Ctx, kw: []const u8, st: Stmt) Allocator.Error!bool {
    assert(st.tokens.len > 0);
    const t = st.tokens;
    const eq = std.mem.eql;
    if (eq(u8, kw, "TEXT LAYER")) {
        try labels(c, t, 2, false);
    } else if (eq(u8, kw, "PORT LAYER TEXT")) {
        try labels(c, t, 3, true);
    } else if (eq(u8, kw, "ATTACH")) {
        try attach(c, t);
    } else if (eq(u8, kw, "SCONNECT")) {
        try sconnect(c, t);
    } else if (eq(u8, kw, "DEVICE")) {
        try device(c, t);
    } else if (eq(u8, kw, "CMACRO")) {
        try cmacro(c, t);
    } else if (eq(u8, kw, "TEXT") or eq(u8, kw, "TEXT DEPTH") or eq(u8, kw, "PORT LAYER POLYGON")) {
        try c.unsupported(t[0], "{s} has no canonical form (a label is a text layer)", .{kw});
    } else return false;
    return true;
}

fn labelOnce(c: *Ctx, a: ir.Name, b: ir.Name, line: u32) Allocator.Error!bool {
    var key: [8]u8 = undefined;
    std.mem.writeInt(u32, key[0..4], @backingInt(a), .little);
    std.mem.writeInt(u32, key[4..8], @backingInt(b), .little);
    const got = try c.lvs.labels.getOrPut(c.arena, try c.arena.dupe(u8, &key));
    if (got.found_existing) return false;
    try c.rules.connects.append(c.arena, .{
        .a = a,
        .b = b,
        .via = null,
        .kind = .label,
        .line = line,
    });
    return true;
}

/// `TEXT LAYER l...` (`first` = 2) or `PORT LAYER TEXT l...` (3): each layer is a label of
/// itself. A port layer no `TEXT LAYER` named is a label too, and says so.
fn labels(c: *Ctx, t: []const Token, first: usize, port: bool) Allocator.Error!void {
    assert(first == 2 or first == 3);
    for (t[@min(first, t.len)..]) |x| {
        if (x.kind != .word and x.kind != .string) {
            try c.unsupported(x, "'{s}' is not a layer name", .{x.text});
            continue;
        }
        const n = try c.connName(x);
        if (!try labelOnce(c, n, n, c.lineOf(x)) or !port) continue;
        try c.row(.info, .approximated, x, "PORT LAYER TEXT {s}: kept as a label, which " ++
            "names the net as well as making the port", .{x.text});
    }
}

fn attach(c: *Ctx, t: []const Token) Allocator.Error!void {
    if (t.len < 3) return c.unsupported(t[0], "ATTACH: a text layer and a layer", .{});
    const src = try c.connName(t[1]);
    for (t[2..]) |x| {
        if (x.kind != .word) {
            try c.unsupported(x, "ATTACH: '{s}' is not a layer", .{x.text});
            continue;
        }
        _ = try labelOnce(c, try c.connName(x), src, c.lineOf(x));
    }
}

fn sconnect(c: *Ctx, t: []const Token) Allocator.Error!void {
    if (t.len < 3 or t[1].kind != .word or t[2].kind != .word) {
        return c.unsupported(t[0], "SCONNECT: an upper and a lower layer", .{});
    }
    if (t.len > 3) try c.unsupported(t[3], "SCONNECT {s}: only 'SCONNECT upper lower' is read", .{
        t[3].text,
    });
    try c.rules.connects.append(c.arena, .{
        .a = try c.connName(t[1]),
        .b = try c.connName(t[2]),
        .via = null,
        .kind = .soft,
        .line = c.lineOf(t[0]),
    });
}

// ---- macros ----

/// Replaces `m`'s formals by `actuals`; every token takes `from`'s place in the deck.
fn expand(c: *Ctx, m: Macro, actuals: []const Token, from: Token) Allocator.Error![]const Token {
    assert(m.formals.len == actuals.len);
    var out: std.ArrayList(Token) = .empty;
    for (m.body) |t| {
        var x = t;
        if (t.kind == .word) for (m.formals, actuals) |f, a| {
            if (!std.mem.eql(u8, f.text, t.text)) continue;
            x = a;
            x.bol = t.bol;
            break;
        };
        x.line = from.line;
        x.file = from.file;
        x.guard = from.guard;
        try out.append(c.arena, x);
    }
    return out.items;
}

/// The expansion of the macro call `name actuals...` (`call[0]` is the name), or null after
/// a row.
fn call(c: *Ctx, call_tokens: []const Token, from: Token) Allocator.Error!?[]const Token {
    assert(call_tokens.len > 0);
    const name = call_tokens[0];
    const m = c.lvs.macros.get(try c.lower(name.text)) orelse {
        try c.unknown(name, "macro '{s}' is not defined by a DMACRO", .{name.text});
        return null;
    };
    const actuals = call_tokens[1..];
    if (actuals.len != m.formals.len) {
        try c.unsupported(name, "macro '{s}' takes {d} arguments, not {d}", .{
            name.text, m.formals.len, actuals.len,
        });
        return null;
    }
    return try expand(c, m, actuals, from);
}

/// `CMACRO name args...` as a statement: the macro's statements, read in place.
// tidy: allow-fn(recursion) depth bound: macro_depth_max
fn cmacro(c: *Ctx, t: []const Token) Allocator.Error!void {
    assert(t.len > 0);
    assert(at(t, 0, "CMACRO"));
    if (t.len < 2) return c.unsupported(t[0], "CMACRO: a macro name", .{});
    if (c.lvs.depth >= macro_depth_max) {
        return c.unsupported(t[0], "CMACRO: nested deeper than {d}", .{macro_depth_max});
    }
    const expansion = try call(c, t[1..], t[0]) orelse return;
    c.lvs.depth += 1;
    defer c.lvs.depth -= 1;
    var start: usize = 0;
    for (expansion, 0..) |_, i| {
        const next = i + 1 == expansion.len or
            (expansion[i + 1].bol and svrf.match(expansion[i + 1 ..]).primary);
        if (!next) continue;
        for (try stmts.split(c.arena, expansion[start .. i + 1], svrf.match, c.report)) |s| {
            try c.statement(s);
        }
        start = i + 1;
    }
}

// ---- devices ----

const Pin = struct { layer: Token, name: ?Token };

fn isTail(t: Token) bool {
    const tails = [_][]const u8{ "CMACRO", "BY", "NETLIST", "TEXT", "SIGNATURE", "TEMPLATE" };
    if (t.kind != .word) return true;
    for (tails) |w| if (eqlWord(t.text, w)) return true;
    return false;
}

fn classOf(letter: u8, pins: usize) ?schema.DeviceClass {
    return switch (std.ascii.toUpper(letter)) {
        'M' => switch (pins) {
            3 => .mos3,
            4 => .mos4,
            else => null,
        },
        'R' => if (pins == 2) .res else if (pins == 3) .res3 else null,
        'C' => if (pins == 2) .cap else if (pins == 3) .cap3 else null,
        'D' => if (pins == 2) .diode else null,
        'Q' => if (pins == 3) .bjt3 else if (pins == 4) .bjt4 else null,
        else => null,
    };
}

/// The index in `schema.deviceTerminals(class)` of pin `p`, the `n`-th of its device.
fn terminalIndex(class: schema.DeviceClass, p: Pin, n: usize) ?usize {
    if (class != .mos3 and class != .mos4) return n;
    const names = [_][]const u8{ "S", "G", "D", "B" }; // the terminal order
    const alias = [_][]const u8{ "SOURCE", "GATE", "DRAIN", "BULK" };
    if (p.name) |nm| {
        for (names, alias, 0..) |a, b, i| {
            if (eqlWord(nm.text, a) or eqlWord(nm.text, b)) return i;
        }
        return null;
    }
    const positional = [_]usize{ 1, 0, 2, 3 }; // G S D B
    return positional[n];
}

/// `DEVICE elem (model) seed layer (pin) ... [property program]`.
fn device(c: *Ctx, t: []const Token) Allocator.Error!void {
    assert(t.len > 0);
    assert(at(t, 0, "DEVICE"));
    var i: usize = 2;
    if (t.len < 4 or t[1].kind != .word) {
        return c.unsupported(t[0], "DEVICE: an element, a seed layer and pins", .{});
    }
    const elem = t[1];
    var model: ?Token = null;
    if (i + 2 < t.len and isSym(t[i], "(") and isSym(t[i + 2], ")")) {
        model = t[i + 1];
        i += 3;
    }
    const seed = t[i];
    i += 1;
    var pins: std.ArrayList(Pin) = .empty;
    while (i < t.len and !isTail(t[i])) {
        var p: Pin = .{ .layer = t[i], .name = null };
        i += 1;
        if (i + 2 < t.len and isSym(t[i], "(") and isSym(t[i + 2], ")")) {
            p.name = t[i + 1];
            i += 3;
        }
        try pins.append(c.arena, p);
    }
    const class = classOf(elem.text[0], pins.items.len) orelse
        return c.unsupported(elem, "DEVICE {s} with {d} pins: no device class (MOS, R, C, D " ++
            "and Q with their pins are read)", .{ elem.text, pins.items.len });
    const terms = schema.deviceTerminals(class);
    var layers: [4]?Token = @splat(null);
    for (pins.items, 0..) |p, n| {
        const k = terminalIndex(class, p, n) orelse
            return c.unsupported(p.layer, "DEVICE {s}: pin '{s}' is none of S, G, D, B", .{
                elem.text, p.name.?.text,
            });
        if (layers[k] != null) {
            return c.unsupported(p.layer, "DEVICE {s}: a pin is given twice", .{elem.text});
        }
        layers[k] = p.layer;
    }
    var terminals: std.ArrayList(ir.Pair) = .empty;
    for (terms, 0..) |name, k| try terminals.append(c.arena, .{
        .key = name,
        .value = c.graph().str(try c.connName(layers[k].?)),
    });
    const name = (model orelse elem).text;
    const params = try deviceParams(c, t[i..], seed, class, name);
    const options = try c.arena.dupe(ir.Pair, &.{.{ .key = "element", .value = elem.text }});
    try c.rules.devices.append(c.arena, .{
        .name = name,
        .seed = try c.connName(seed),
        .terminals = terminals.items,
        .params = params,
        .class = class,
        .options = options,
    });
}

/// The property pairs of a device whose statement ends in `rest`: a program inline, a
/// `CMACRO` call, or nothing (the deck's built-in properties).
fn deviceParams(
    c: *Ctx,
    rest: []const Token,
    seed: Token,
    class: schema.DeviceClass,
    name: []const u8,
) Allocator.Error![]const ir.Pair {
    assert(rest.len > 0 or class != .res);
    if (rest.len == 0) {
        if (class != .mos3 and class != .mos4) return &.{};
        return c.arena.dupe(ir.Pair, &.{
            .{ .key = "W", .value = "gate_width" },
            .{ .key = "L", .value = "gate_length" },
        });
    }
    var prog: []const Token = rest;
    if (at(rest, 0, "CMACRO")) {
        if (rest.len < 2) return &.{};
        prog = try call(c, rest[1..], rest[0]) orelse return &.{};
    }
    if (prog.len < 2 or !isSym(prog[0], "[") or !isSym(prog[prog.len - 1], "]")) {
        try c.unsupported(rest[0], "DEVICE {s}: '{s}' is not read (a property program in " ++
            "[ ] or a CMACRO is)", .{ name, rest[0].text });
        return &.{};
    }
    return properties(c, prog[1 .. prog.len - 1], seed, class);
}

const Assign = struct { name: []const u8, expr: []const Token, conditional: bool };

fn assignments(
    c: *Ctx,
    toks: []const Token,
    declared: *std.ArrayList([]const u8),
) Allocator.Error![]const Assign {
    assert(declared.items.len == 0);
    var out: std.ArrayList(Assign) = .empty;
    var depth: u32 = 0;
    var i: usize = 0;
    while (i < toks.len) {
        const x = toks[i];
        i += 1;
        if (isSym(x, "{")) depth += 1;
        if (isSym(x, "}")) depth -|= 1;
        if (at(toks, i - 1, "PROPERTY")) {
            while (i < toks.len and toks[i].kind == .word) {
                try declared.append(c.arena, toks[i].text);
                i += 1;
                if (i < toks.len and isSym(toks[i], ",")) i += 1 else break;
            }
        } else if (x.kind == .word and i < toks.len and isSym(toks[i], "=")) {
            var j = i + 1;
            while (j < toks.len and !toks[j].bol and !isSym(toks[j], "}")) j += 1;
            const expr = toks[i + 1 .. j];
            try out.append(c.arena, .{ .name = x.text, .expr = expr, .conditional = depth > 0 });
            i = j;
        }
    }
    return out.items;
}

/// The measure templates; `@` stands for the device's seed layer.
const templates = [_]struct { []const u8, schema.Measure }{
    .{ "(perim_co(@,s)+perim_co(@,d))*0.5", .gate_width },
    .{ "(perim(@)-perim_co(@,s)-perim_in(@,s)-perim_co(@,d)-perim_in(@,d))*0.5", .gate_length },
    .{ "area(s)", .source_area },
    .{ "area(d)", .drain_area },
    .{ "perimeter(s)", .source_perimeter },
    .{ "perimeter(d)", .drain_perimeter },
};

fn measureOf(c: *Ctx, expr: []const Token, seed: []const u8) Allocator.Error!?schema.Measure {
    var norm: std.ArrayList(u8) = .empty;
    for (expr) |x| for (x.text) |ch| try norm.append(c.arena, std.ascii.toLower(ch));
    for (templates) |tp| {
        var want: std.ArrayList(u8) = .empty;
        for (tp[0]) |ch| {
            if (ch != '@') {
                try want.append(c.arena, ch);
                continue;
            }
            for (seed) |s| try want.append(c.arena, std.ascii.toLower(s));
        }
        if (std.mem.eql(u8, want.items, norm.items)) return tp[1];
    }
    return null;
}

/// A property program as pairs: each declared property's first unconditional assignment.
fn properties(
    c: *Ctx,
    toks: []const Token,
    seed: Token,
    class: schema.DeviceClass,
) Allocator.Error![]const ir.Pair {
    assert(toks.len > 0);
    if (toks.len == 1 and toks[0].kind == .number and (class == .res or class == .res3)) {
        const v = try c.arena.print("squares * {s}", .{toks[0].text});
        return c.arena.dupe(ir.Pair, &.{.{ .key = "R", .value = v }});
    }
    var declared: std.ArrayList([]const u8) = .empty;
    const all = try assignments(c, toks, &declared);
    if (declared.items.len == 0) for (all) |a| try declared.append(c.arena, a.name);
    var out: std.ArrayList(ir.Pair) = .empty;
    var fell: std.ArrayList(u8) = .empty;
    for (declared.items) |name| {
        var first: ?Assign = null;
        var fallback = false;
        for (all) |a| {
            if (!eqlWord(a.name, name)) continue;
            if (a.conditional) fallback = true else if (first == null) first = a;
        }
        const a = first orelse continue;
        const key = try std.ascii.allocUpperString(c.arena, name);
        if (try measureOf(c, a.expr, seed.text)) |m| {
            try out.append(c.arena, .{ .key = key, .value = @tagName(m) });
            if (fallback) try fell.print(c.arena, " {s}", .{key});
            continue;
        }
        var raw: std.ArrayList(u8) = .empty;
        for (a.expr, 0..) |x, i| {
            try raw.print(c.arena, "{s}{s}", .{ if (i == 0) "" else " ", x.text });
        }
        try c.row(.warning, .approximated, seed, "property {s} = {s}: no canonical measure; " ++
            "kept as written", .{ key, raw.items });
        try out.append(c.arena, .{ .key = key, .value = raw.items });
    }
    if (fell.items.len > 0) try c.row(.info, .approximated, seed, "properties{s}: the deck's " ++
        "fallback when the value is zero is not kept", .{fell.items});
    return out.items;
}

// ---- settings ----

/// The words of `family` statements that configure a run (the wrapper deck states them) or
/// that have no canonical form, in `LVS ...`, `SOURCE ...`, `MASK ...`, `UNIT ...` and
/// `TRACE ...`; false for any other statement.
pub fn family(c: *Ctx, st: Stmt) Allocator.Error!bool {
    assert(st.tokens.len > 0);
    const t = st.tokens;
    const t0 = t[0];
    if (at(t, 0, "SOURCE")) {
        for ([_][]const u8{ "PATH", "PRIMARY", "SYSTEM", "CASE" }) |w| if (at(t, 1, w)) {
            try c.row(.info, .skipped, t0, "SOURCE {s}: run configuration, no rule meaning", .{w});
            return true;
        };
        return false;
    }
    if (at(t, 0, "MASK") and at(t, 1, "RESULTS")) {
        try c.row(.info, .skipped, t0, "MASK RESULTS DATABASE: run configuration", .{});
        return true;
    }
    if (at(t, 0, "UNIT")) {
        try c.row(.info, .skipped, t0, "UNIT: property values are in micrometres here", .{});
        return true;
    }
    if (at(t, 0, "TRACE") and at(t, 1, "PROPERTY")) return trace(c, t);
    if (!at(t, 0, "LVS") or t.len < 2) return false;
    if (at(t, 1, "POWER") or at(t, 1, "GROUND")) return supply(c, t);
    if (at(t, 1, "REDUCE")) return reduce(c, t);
    if (at(t, 1, "IGNORE") and at(t, 2, "PORTS") and t.len == 4) return ignorePorts(c, t);
    const quiet = [_]struct { []const u8, []const u8 }{
        .{ "REPORT", "run configuration, no rule meaning" },
        .{ "FILTER", "which unused devices Calibre drops has no canonical form" },
        .{ "RECOGNIZE", "gate recognition is a Calibre netlist step with no canonical form" },
        .{ "COMPONENT", "the property names that carry a device's type have no canonical form" },
    };
    for (quiet) |q| if (at(t, 1, q[0])) {
        try c.row(.info, .skipped, t0, "LVS {s}: {s}", .{ q[0], q[1] });
        return true;
    };
    return false;
}

fn supply(c: *Ctx, t: []const Token) Allocator.Error!bool {
    assert(at(t, 1, "POWER") or at(t, 1, "GROUND"));
    if (!at(t, 2, "NAME")) return false;
    const kind = if (at(t, 1, "POWER")) "power" else "ground";
    var names: std.ArrayList(Token) = .empty;
    for (t[3..]) |x| {
        if (isSym(x, "?") and names.items.len > 0) { // `V?` lexes as `V` and `?`
            const last = &names.items[names.items.len - 1];
            last.text = try c.arena.print("{s}*", .{last.text});
        } else if (x.kind == .word or x.kind == .string) {
            try names.append(c.arena, x);
        } else try c.unsupported(x, "LVS {s} NAME: '{s}' is not a name", .{ kind, x.text });
    }
    for (names.items) |x| {
        const pattern = try c.arena.dupe(u8, x.text);
        std.mem.replaceScalar(u8, pattern, '?', '*');
        try c.rules.connects.append(c.arena, .{
            .a = try c.graph().intern(c.arena, pattern),
            .b = try c.graph().intern(c.arena, kind),
            .via = null,
            .kind = .supply,
            .line = c.lineOf(x),
        });
    }
    return true;
}

fn classWord(w: []const u8) ?[]const u8 {
    const map = [_][2][]const u8{
        .{ "MOS", "mos" },      .{ "RESISTORS", "res" }, .{ "CAPACITORS", "cap" },
        .{ "DIODES", "diode" }, .{ "BIPOLAR", "bjt" },
    };
    for (map) |m| if (eqlWord(w, m[0])) return m[1];
    return null;
}

fn reduce(c: *Ctx, t: []const Token) Allocator.Error!bool {
    assert(at(t, 1, "REDUCE"));
    var i: usize = 2;
    const semi = at(t, i, "SEMI");
    if (semi) i += 1;
    const series = at(t, i, "SERIES");
    if (!series and !at(t, i, "PARALLEL")) return false;
    const class = if (i + 1 < t.len) classWord(t[i + 1].text) else null;
    const yes = i + 2 < t.len and eqlWord(t[i + 2].text, "YES");
    const no = i + 2 < t.len and eqlWord(t[i + 2].text, "NO");
    if (class == null or !(yes or no) or t.len != i + 3 or (semi and !eqlWord(class.?, "mos"))) {
        try c.unsupported(t[0], "LVS REDUCE: only 'PARALLEL|SERIES MOS|RESISTORS|CAPACITORS|" ++
            "DIODES|BIPOLAR YES|NO' and 'SEMI SERIES MOS YES|NO' are read", .{});
        return true;
    }
    const args: []const []const u8 = if (semi)
        &.{ if (yes) "enable" else "disable", "semi" }
    else
        &.{if (yes) "enable" else "disable"};
    try c.rules.compare.append(c.arena, .{
        .kind = if (series) .series else .parallel,
        .class = class.?,
        .args = try c.arena.dupe([]const u8, args),
        .line = c.lineOf(t[0]),
        .condition = try c.condsOf(t[0].guard),
    });
    return true;
}

fn ignorePorts(c: *Ctx, t: []const Token) Allocator.Error!bool {
    if (eqlWord(t[3].text, "NO")) {
        try c.rules.compare.append(c.arena, .{
            .kind = .require_pins,
            .class = "",
            .line = c.lineOf(t[0]),
            .condition = try c.condsOf(t[0].guard),
        });
    } else {
        try c.row(.info, .assumed, t[0], "LVS IGNORE PORTS {s}: states no pin check", .{t[3].text});
    }
    return true;
}

/// `TRACE PROPERTY type(model) source layout [tolerance] [ABSOLUTE]`.
fn trace(c: *Ctx, t: []const Token) Allocator.Error!bool {
    assert(at(t, 1, "PROPERTY"));
    var i: usize = 2;
    if (i >= t.len) return false;
    var class = t[i].text;
    i += 1;
    if (i + 2 < t.len and isSym(t[i], "(") and isSym(t[i + 2], ")")) {
        class = t[i + 1].text;
        i += 3;
    }
    const absolute = at(t, t.len - 1, "ABSOLUTE");
    const end = if (absolute) t.len - 1 else t.len;
    const ok = i + 2 <= end and end - i <= 3 and t[i].kind == .word and t[i + 1].kind == .word;
    if (!ok) {
        try c.unsupported(t[0], "TRACE PROPERTY: only 'type(model) prop prop [tol] " ++
            "[ABSOLUTE]' is read", .{});
        return true;
    }
    var tol: Decimal = Decimal.zero;
    if (end - i == 3) tol = valueOf(c, t[i + 2]) orelse {
        try c.unsupported(t[i + 2], "TRACE PROPERTY: '{s}' is not a number or a variable", .{
            t[i + 2].text,
        });
        return true;
    };
    const prop = try std.ascii.allocUpperString(c.arena, t[i].text);
    var args: [3][]const u8 = .{ prop, "0", "0" };
    if (absolute) args[2] = try c.arena.print("{f}", .{tol}) else args[1] = try c.arena.print(
        "{f}",
        .{tol.divInt(100) orelse tol},
    );
    try c.rules.compare.append(c.arena, .{
        .kind = .tolerance,
        .class = class,
        .args = try c.arena.dupe([]const u8, args[0..if (absolute) 3 else 2]),
        .line = c.lineOf(t[0]),
        .condition = try c.condsOf(t[0].guard),
    });
    return true;
}

fn valueOf(c: *Ctx, t: Token) ?Decimal {
    if (t.kind == .number) return Decimal.parse(t.text);
    const key = std.ascii.allocLowerString(c.arena, t.text) catch return null;
    return c.vars.get(key);
}

// ---- writing ----

const Error = write_mod.Error;

fn unsupported(c: *W, who: []const u8, what: []const u8, line: u32, reason: []const u8) Error!void {
    try write_mod.unsupported(c.report, who, what, "svrf", reason);
    c.report.entries.items[c.report.entries.items.len - 1].line = line;
    try c.w.print("// omitted {s} ({s}): {s}\n", .{ who, what, reason });
}

/// The SVRF name of the layer called `text` in the rules, or null.
fn layerName(c: *W, text: []const u8) ?[]const u8 {
    const idx = c.g.names.getIndex(text) orelse return null;
    return c.names.get(@fromBackingInt(@as(u32, @intCast(idx))));
}

fn original(c: *W, n: ir.Name) bool {
    const e = c.layer_expr.get(n) orelse return false;
    return switch (c.g.opOf(e)) {
        .gds, .gds_any, .@"or" => true,
        else => false,
    };
}

/// One non-hard connect of an LVS deck, in source order.
pub fn connect(c: *W, k: ir.Connect) Error!void {
    assert(k.kind != .hard);
    const a = c.names.get(k.a);
    const b = c.names.get(k.b);
    switch (k.kind) {
        .hard => unreachable, // the caller writes it
        .soft => if (a != null and b != null) {
            try c.w.print("SCONNECT {s} {s}\n", .{ a.?, b.? });
        } else try unsupported(c, c.g.str(k.a), "soft", k.line, "a layer is not written"),
        .label => if (a == null or b == null or !original(c, k.b)) {
            const why = "the text layer must be an original layer";
            try unsupported(c, c.g.str(k.a), "label", k.line, why);
        } else {
            try c.w.print("TEXT LAYER {s}\n", .{b.?});
            if (k.a != k.b) try c.w.print("ATTACH {s} {s}\n", .{ b.?, a.? });
            try c.w.print("PORT LAYER TEXT {s}\n", .{b.?});
        },
        .supply => {
            const kw = if (std.mem.eql(u8, c.g.str(k.b), "power")) "POWER" else "GROUND";
            const pattern = try c.arena.dupe(u8, c.g.str(k.a));
            std.mem.replaceScalar(u8, pattern, '*', '?');
            try c.w.print("LVS {s} NAME {f}\n", .{ kw, svrf.Quoted{ .s = pattern } });
        },
        .global, .implicit => try unsupported(c, c.g.str(k.a), @tagName(k.kind), k.line, "SVRF " ++
            "names nets by labels and supply names; it has no global or implicit statement"),
    }
}

/// The devices, then the compare settings, of an LVS deck.
pub fn body(c: *W) Error!void {
    assert(c.names.count() >= c.rules.layers.items.len);
    var conductors = try writtenConductors(c);
    try joinConductors(c, &conductors);
    try drawnLabels(c, conductors.keys());
    var seen: Seen = .empty;
    for (c.rules.devices.items) |d| try writeDevice(c, d, &seen, &conductors);
    for (c.rules.compare.items) |s| try setting(c, s, &seen);
}

fn elementOf(d: ir.Device) []const u8 {
    for (d.options) |o| if (std.mem.eql(u8, o.key, "element")) return o.value;
    return switch (d.class.?) {
        .mos3, .mos4 => "M",
        .res, .res3 => "R",
        .cap, .cap3 => "C",
        .diode => "D",
        .bjt3, .bjt4 => "Q",
    };
}

fn pairValue(pairs: []const ir.Pair, key: []const u8) ?[]const u8 {
    for (pairs) |p| if (std.mem.eql(u8, p.key, key)) return p.value;
    return null;
}

const Seen = std.StringHashMapUnmanaged(void);
const NameSet = std.AutoArrayHashMapUnmanaged(ir.Name, void);

fn writeDevice(c: *W, d: ir.Device, seen: *Seen, conductors: *const NameSet) Error!void {
    assert(d.name.len > 0);
    const cl = d.class orelse
        return unsupported(c, d.name, "device", 0, "it names no device class");
    const seed = layerName(c, c.g.str(d.seed)) orelse
        return unsupported(c, d.name, "device", 0, "its seed layer is not written");
    const mos = cl == .mos3 or cl == .mos4;
    const terms = schema.deviceTerminals(cl);
    var layers: [4][]const u8 = undefined;
    for (terms, 0..) |name, k| {
        const text = pairValue(d.terminals, name) orelse
            return unsupported(c, d.name, "device", 0, "a terminal has no layer");
        layers[k] = layerName(c, text) orelse
            return unsupported(c, d.name, "device", 0, "a terminal layer is not written");
        const idx = c.g.names.getIndex(text).?;
        if (!conductors.contains(@fromBackingInt(@as(u32, @intCast(idx))))) {
            return unsupported(c, d.name, "device", 0, "a terminal layer carries no net");
        }
    }
    // SVRF takes one DEVICE per seed and set of pin layers.
    var parts: [4][]const u8 = layers;
    std.mem.sort([]const u8, parts[0..terms.len], {}, textLess);
    var key: std.ArrayList(u8) = .empty;
    try key.appendSlice(c.arena, seed);
    for (parts[0..terms.len]) |x| try key.print(c.arena, " {s}", .{x});
    if ((try seen.getOrPut(c.arena, key.items)).found_existing) {
        const why = "an earlier DEVICE has this seed and these pin layers, and SVRF takes one";
        return unsupported(c, d.name, "device", 0, why);
    }
    // Two DEVICEs of one model must agree on which pins swap, which other layers do not.
    const model = try c.arena.print("{s} {s}", .{ elementOf(d), d.name });
    if ((try seen.getOrPut(c.arena, model)).found_existing) {
        const why = "an earlier DEVICE has this model, and SVRF takes one pin layout per model";
        return unsupported(c, d.name, "device", 0, why);
    }
    try c.w.print("DEVICE {s} ({f}) {s}", .{ elementOf(d), svrf.Quoted{ .s = d.name }, seed });
    const order: []const usize = if (mos) &.{ 1, 0, 2, 3 } else &.{ 0, 1, 2, 3 }; // G S D B
    for (order[0..terms.len]) |k| {
        try c.w.print(" {s}", .{layers[k]});
        if (mos) try c.w.print(" ({s})", .{terms[k]});
    }
    try c.w.writeByte('\n');
    try program(c, d, cl, seed);
}

fn measureText(m: schema.Measure, seed: []const u8, w: *std.Io.Writer) std.Io.Writer.Error!bool {
    switch (m) {
        .gate_width => try w.print("(perim_co({s},S) + perim_co({s},D)) * 0.5", .{ seed, seed }),
        .gate_length => try w.print("(perim({s}) - perim_co({s},S) - perim_in({s},S) - " ++
            "perim_co({s},D) - perim_in({s},D)) * 0.5", .{ seed, seed, seed, seed, seed }),
        .source_area => try w.writeAll("area(S)"),
        .drain_area => try w.writeAll("area(D)"),
        .source_perimeter => try w.writeAll("perimeter(S)"),
        .drain_perimeter => try w.writeAll("perimeter(D)"),
        else => return false,
    }
    return true;
}

fn program(c: *W, d: ir.Device, cl: schema.DeviceClass, seed: []const u8) Error!void {
    if (d.params.len == 0) return;
    if (cl == .res or cl == .res3) {
        const r = pairValue(d.params, "R") orelse "";
        const k = if (std.mem.startsWith(u8, r, "squares * ")) r["squares * ".len..] else "";
        if (d.params.len == 1 and k.len > 0) return c.w.print("[ {s} ]\n", .{k});
    } else if (cl == .mos3 or cl == .mos4) {
        return mosProgram(c, d, seed);
    }
    try unsupported(c, d.name, "device properties", 0, "only MOS properties and a resistor's " ++
        "sheet resistance have an SVRF form");
}

/// The SVRF expression of parameter `p`: its measure (times a constant), or its own text
/// when it is not a measure (a source's expression, kept as written); null (after a row)
/// for a measure SVRF has no form for.
fn paramExpr(c: *W, d: ir.Device, p: ir.Pair, seed: []const u8) Error!?[]const u8 {
    assert(p.key.len > 0);
    const star = std.mem.indexOf(u8, p.value, " * ");
    const base = if (star) |i| p.value[0..i] else p.value;
    const m = std.meta.stringToEnum(schema.Measure, base) orelse return p.value;
    var text: std.Io.Writer.Allocating = .init(c.arena);
    if (star != null) try text.writer.writeByte('(');
    if (try measureText(m, seed, &text.writer)) {
        if (star) |i| try text.writer.print(") * {s}", .{p.value[i + 3 ..]});
        return text.written();
    }
    try write_mod.row(c.report, .@"error", .unsupported, d.name, "{s}: parameter {s} = {s} " ++
        "cannot be written for svrf: no SVRF measure for it", .{ d.name, p.key, p.value });
    return null;
}

fn mosProgram(c: *W, d: ir.Device, seed: []const u8) Error!void {
    assert(d.params.len > 0);
    var keys: std.ArrayList([]const u8) = .empty;
    var exprs: std.ArrayList([]const u8) = .empty;
    for (d.params) |p| {
        const e = try paramExpr(c, d, p, seed) orelse continue;
        try keys.append(c.arena, p.key);
        try exprs.append(c.arena, e);
    }
    try c.w.writeAll("[\nPROPERTY ");
    for (keys.items, 0..) |k, i| try c.w.print("{s}{s}", .{ if (i == 0) "" else ", ", k });
    try c.w.writeByte('\n');
    for (keys.items, exprs.items) |k, e| try c.w.print("{s} = {s}\n", .{ k, e });
    try c.w.writeAll("]\n");
}

fn setting(c: *W, s: ir.Compare, seen: *const Seen) Error!void {
    if (s.condition.len != 0) {
        return unsupported(c, s.class, @tagName(s.kind), s.line, "it applies under a switch");
    }
    switch (s.kind) {
        .parallel, .series => try reduceOut(c, s, seen),
        .tolerance => try traceOut(c, s, seen),
        .require_pins => try c.w.writeAll("LVS IGNORE PORTS NO\n"),
        .delete_property => try write_mod.row(c.report, .info, .assumed, s.class, "{s}: " ++
            "Calibre compares only the properties a TRACE PROPERTY names, so {s} is left out " ++
            "by writing none", .{ s.class, if (s.args.len > 0) s.args[0] else "it" }),
        else => try unsupported(c, s.class, @tagName(s.kind), s.line, "SVRF has no statement " ++
            "written for it"),
    }
}

fn reduceOut(c: *W, s: ir.Compare, seen: *const Seen) Error!void {
    assert(s.kind == .parallel or s.kind == .series);
    const map = [_][2][]const u8{
        .{ "mos", "MOS" },      .{ "res", "RESISTORS" }, .{ "cap", "CAPACITORS" },
        .{ "diode", "DIODES" }, .{ "bjt", "BIPOLAR" },
    };
    const mode = if (s.args.len > 0) s.args[0] else "";
    const yes = std.mem.eql(u8, mode, "enable");
    const semi = s.args.len == 2 and std.mem.eql(u8, s.args[1], "semi");
    const plain = s.args.len == 1 or semi;
    if (!plain or !(yes or std.mem.eql(u8, mode, "disable"))) {
        const why = "only enable or disable is written";
        return unsupported(c, s.class, @tagName(s.kind), s.line, why);
    }
    const kw = if (s.kind == .parallel) "PARALLEL" else if (semi) "SEMI SERIES" else "SERIES";
    for (map) |m| if (std.mem.eql(u8, s.class, m[0])) {
        return c.w.print("LVS REDUCE {s} {s} {s}\n", .{ kw, m[1], if (yes) "YES" else "NO" });
    };
    for (c.rules.devices.items) |d| {
        const named = std.mem.eql(u8, d.name, s.class) and isWritten(c, seen, d);
        if (!named or s.kind != .parallel or semi) continue;
        const q = svrf.Quoted{ .s = d.name };
        const word = if (yes) "YES" else "NO";
        return c.w.print("LVS REDUCE {s}({f}) PARALLEL {s}\n", .{ elementOf(d), q, word });
    }
    const why = "the class is not mos, res, cap, diode or bjt, nor a parallel setting of a device";
    try unsupported(c, s.class, @tagName(s.kind), s.line, why);
}

fn traceOut(c: *W, s: ir.Compare, seen: *const Seen) Error!void {
    assert(s.kind == .tolerance);
    const a = s.args;
    const rel = if (a.len > 1) Decimal.parse(a[1]) else null;
    const abs = if (a.len > 2) Decimal.parse(a[2]) else Decimal.zero;
    if (a.len < 2 or rel == null or abs == null or (!rel.?.isZero() and !abs.?.isZero())) {
        return unsupported(c, s.class, "tolerance", s.line, "SVRF states a relative or an " ++
            "absolute tolerance, not both");
    }
    for (c.rules.devices.items) |d| {
        if (!std.mem.eql(u8, d.name, s.class) or !isWritten(c, seen, d)) continue;
        if (!computed(d, a[0])) {
            return unsupported(c, s.class, "tolerance", s.line, "the device's properties do " ++
                "not include it as an SVRF program computes them");
        }
        const q = svrf.Quoted{ .s = d.name };
        const prop = svrf.Quoted{ .s = a[0] };
        try c.w.print("TRACE PROPERTY {s}({f}) {f} {f} ", .{ elementOf(d), q, prop, prop });
        if (!abs.?.isZero()) return c.w.print("{f} ABSOLUTE\n", .{abs.?});
        return c.w.print("{f}\n", .{rel.?.mul(Decimal.fromInt(100)) orelse rel.?});
    }
    try unsupported(c, s.class, "tolerance", s.line, "no extracted device has this name");
}

const test_deck =
    \\LAYER a 1
    \\LAYER b 2
    \\LAYER c 3
    \\CONNECT a b BY c
    \\SCONNECT a b
    \\TEXT LAYER a
    \\ATTACH a b
    \\LVS POWER NAME VDD V?
    \\LVS GROUND NAME GND
    \\LVS REDUCE PARALLEL MOS YES
    \\LVS REDUCE SEMI SERIES MOS YES
    \\LVS IGNORE PORTS NO
    \\LVS REPORT x.rep
    \\DEVICE MN (nfet) c a (G) b (S) b (D) a (B) CMACRO PROPS c a
    \\TRACE PROPERTY MN(nfet) w w 5
    \\DMACRO PROPS seed well {
    \\[
    \\PROPERTY W, L, AS
    \\W = (perim_co(seed,S) + perim_co(seed,D)) * 0.5
    \\L = perim(seed) * 0.5
    \\AS = area(S)
    \\if ( AS == 0 ) {
    \\AS = area(D)
    \\}
    \\]
    \\}
;

fn zeroLines(rules: *ir.Rules) void {
    for (rules.connects.items) |*c| c.line = 0;
    for (rules.compare.items) |*c| c.line = 0;
}

fn jsonOf(arena: Allocator, rules: *const ir.Rules) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    try @import("../rules_json.zig").write(&out.writer, rules);
    return out.written();
}

test "LVS statements lower to connects, a device and settings; the deck writes back the same" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var report: ir.Report = .init(arena);
    var rules = try svrf.read(arena, test_deck, .{}, &report);
    for (report.entries.items) |e| try std.testing.expect(e.severity != .@"error");
    try std.testing.expectEqual(@as(usize, 7), rules.connects.items.len);
    try std.testing.expectEqual(schema.ConnectKind.supply, rules.connects.items[5].kind);
    try std.testing.expectEqualStrings("V*", rules.graph.str(rules.connects.items[5].a));
    const d = rules.devices.items[0];
    try std.testing.expectEqual(schema.DeviceClass.mos4, d.class.?);
    try std.testing.expectEqualStrings("nfet", d.name);
    try std.testing.expectEqualStrings("gate_width", pairValue(d.params, "W").?);
    // L is not a canonical measure: kept as written, with a row; AS has a fallback: a row.
    try std.testing.expectEqualStrings("perim ( c ) * 0.5", pairValue(d.params, "L").?);
    try std.testing.expectEqualStrings("source_area", pairValue(d.params, "AS").?);
    try std.testing.expectEqual(@as(usize, 4), rules.compare.items.len);
    try std.testing.expectEqualStrings("0.05", rules.compare.items[3].args[1]);
    var approximated: usize = 0;
    for (report.entries.items) |e| if (e.code == .approximated) {
        approximated += 1;
    };
    try std.testing.expectEqual(@as(usize, 2), approximated);

    var text: std.Io.Writer.Allocating = .init(arena);
    var wreport: ir.Report = .init(arena);
    try write_mod_write(arena, &rules, &text.writer, &wreport);
    var back = try svrf.read(arena, text.written(), .{}, &report);
    zeroLines(&rules);
    zeroLines(&back);
    try std.testing.expectEqualStrings(try jsonOf(arena, &rules), try jsonOf(arena, &back));
}

fn write_mod_write(
    arena: Allocator,
    rules: *const ir.Rules,
    w: *std.Io.Writer,
    report: *ir.Report,
) !void {
    try svrf.write(arena, rules, .{ .stages = &.{.lvs} }, w, report);
}

fn textLess(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.lessThan(u8, a, b);
}

/// The original layers `e` is drawn from, each once, following layer references.
// tidy: allow-fn(recursion) depth bound: ir.Graph.depth_max, asserted on entry
fn sources(
    c: *W,
    e: ir.NodeId,
    seen: *std.AutoArrayHashMapUnmanaged(ir.NodeId, void),
    depth: u32,
) Allocator.Error!void {
    assert(depth < ir.Graph.depth_max);
    if ((try seen.getOrPut(c.arena, e)).found_existing) return;
    switch (c.g.opOf(e)) {
        .ref => {
            const x = c.layer_expr.get(c.g.opt(e, .what).?.name) orelse return;
            try sources(c, x, seen, depth + 1);
        },
        else => for (c.g.inputsOf(e)) |i| try sources(c, i, seen, depth + 1),
    }
}

/// When the rules name no label, a text drawn on a layer of a conductor names its net, as in
/// Magic: every original layer a connected layer is drawn from is a text layer attached to it.
fn drawnLabels(c: *W, conductors: []const ir.Name) Error!void {
    assert(c.names.count() >= c.rules.layers.items.len);
    for (c.rules.connects.items) |k| if (k.kind == .label) return;
    var found: std.AutoArrayHashMapUnmanaged(ir.NodeId, void) = .empty;
    var attached: std.ArrayList(struct { ir.NodeId, []const u8 }) = .empty;
    var numbers: std.AutoArrayHashMapUnmanaged(ir.NodeId, i64) = .empty;
    for (conductors) |n| {
        const name = c.names.get(n) orelse continue;
        found.clearRetainingCapacity();
        try sources(c, c.layer_expr.get(n) orelse continue, &found, 0);
        for (found.keys()) |e| {
            const op = c.g.opOf(e);
            if (op != .gds and op != .gds_any) continue;
            const got = try numbers.getOrPut(c.arena, e);
            if (!got.found_existing) got.value_ptr.* = try c.numberOf(e);
            try attached.append(c.arena, .{ e, name });
        }
    }
    if (numbers.count() == 0) return;
    try write_mod.row(c.report, .info, .assumed, "", "no label is stated: a text on a layer a " ++
        "conductor is made from names its net, as in Magic", .{});
    for (numbers.keys(), numbers.values()) |e, n| {
        const l = c.g.opt(e, .layer).?.int;
        if (c.g.opOf(e) == .gds) {
            const d = c.g.opt(e, .datatype).?.int;
            try c.w.print("LAYER MAP {d} TEXTTYPE {d} {d}\n", .{ l, d, n });
        }
        try c.w.print("TEXT LAYER {d}\nPORT LAYER TEXT {d}\n", .{ n, n });
    }
    for (attached.items) |a| try c.w.print("ATTACH {d} {s}\n", .{ numbers.get(a[0]).?, a[1] });
}

/// The layers of the CONNECTs written: the layers that carry nets.
fn writtenConductors(c: *W) Error!std.AutoArrayHashMapUnmanaged(ir.Name, void) {
    var out: std.AutoArrayHashMapUnmanaged(ir.Name, void) = .empty;
    for (c.rules.connects.items) |k| {
        if (k.kind != .hard) continue;
        _ = try c.connectNode(k.a) orelse continue;
        _ = try c.connectNode(k.b) orelse continue;
        try out.put(c.arena, k.a, {});
        try out.put(c.arena, k.b, {});
    }
    return out;
}

/// Layers made of one another are not joined in SVRF unless a CONNECT says so, though they
/// are in Magic (a gate type is poly; a well type is part of a family of well types): two
/// conductors that share a union member are joined. A device terminal layer no CONNECT names
/// is a conductor too when it shares a member with one.
fn joinConductors(c: *W, conductors: *std.AutoArrayHashMapUnmanaged(ir.Name, void)) Error!void {
    assert(c.names.count() >= c.rules.layers.items.len);
    var sets: std.ArrayList(NodeSet) = .empty;
    var tops: std.ArrayList(ir.NodeId) = .empty;
    for (conductors.keys()) |n| {
        try sets.append(c.arena, try memberSet(c, n));
        try tops.append(c.arena, c.layer_expr.get(n) orelse continue);
    }
    const first_terminal = conductors.count();
    for (c.rules.devices.items) |d| for (d.terminals) |term| {
        const idx = c.g.names.getIndex(term.value) orelse continue;
        const n: ir.Name = @fromBackingInt(@as(u32, @intCast(idx)));
        if (conductors.contains(n)) continue;
        const mine = try memberSet(c, n);
        const at_k = for (sets.items, 0..) |theirs, k| {
            if (sharesMember(&mine, &theirs)) break k;
        } else continue;
        const own = c.names.get(n) orelse continue;
        const other = c.names.get(conductors.keys()[at_k]) orelse continue;
        try c.w.print("CONNECT {s} {s}\n", .{ own, other });
        try conductors.put(c.arena, n, {});
        try sets.append(c.arena, mine);
        try tops.append(c.arena, c.layer_expr.get(n).?);
    };
    const keys = conductors.keys();
    for (keys, 0..) |a, i| for (keys[i + 1 ..], i + 1..) |b, j| {
        if (i >= first_terminal or j >= first_terminal) continue; // joined above
        const part = within(c, &sets.items[j], tops.items[i]) or
            within(c, &sets.items[i], tops.items[j]);
        if (!part) continue;
        const sa = c.names.get(a) orelse continue;
        const sb = c.names.get(b) orelse continue;
        if (std.mem.eql(u8, sa, sb)) continue;
        const na = try c.connectNode(a) orelse continue;
        const same = na == (try c.connectNode(b) orelse continue);
        if (!same) try c.w.print("CONNECT {s} {s}\n", .{ sa, sb });
    };
}

const NodeSet = std.AutoArrayHashMapUnmanaged(ir.NodeId, void);

fn memberSet(c: *W, n: ir.Name) Allocator.Error!NodeSet {
    var set: NodeSet = .empty;
    if (c.layer_expr.get(n)) |e| try members(c, e, &set, 0);
    return set;
}

/// True when layer `e` is part of the nodes `held`: a union is part when each member is
/// (unions are flattened as nodes are made).
fn within(c: *W, held: *const NodeSet, e: ir.NodeId) bool {
    if (held.contains(e)) return true;
    if (c.g.opOf(e) != .@"or") return false;
    for (c.g.inputsOf(e)) |i| if (!held.contains(i)) return false;
    return true;
}

fn sharesMember(a: *const NodeSet, b: *const NodeSet) bool {
    for (a.keys()) |m| if (b.contains(m)) return true;
    return false;
}

/// The nodes `e` is a union of, following layer references: `e`, and the members of its
/// unions, each once. Layers it only subtracts or intersects are not members.
// tidy: allow-fn(recursion) depth bound: ir.Graph.depth_max, asserted on entry
fn members(
    c: *W,
    e: ir.NodeId,
    seen: *std.AutoArrayHashMapUnmanaged(ir.NodeId, void),
    depth: u32,
) Allocator.Error!void {
    assert(depth < ir.Graph.depth_max);
    if ((try seen.getOrPut(c.arena, e)).found_existing) return;
    switch (c.g.opOf(e)) {
        .@"or" => for (c.g.inputsOf(e)) |i| try members(c, i, seen, depth + 1),
        .ref => {
            const x = c.layer_expr.get(c.g.opt(e, .what).?.name) orelse return;
            try members(c, x, seen, depth + 1);
        },
        else => {},
    }
}

/// True when the deck written for `d` computes property `name`: only a MOS device's program
/// is written (and a resistor's R from its sheet resistance).
fn computed(d: ir.Device, name: []const u8) bool {
    const cl = d.class orelse return false;
    const mos = cl == .mos3 or cl == .mos4;
    if (!mos and cl != .res and cl != .res3) return false;
    if (!mos and (d.params.len != 1 or !std.mem.startsWith(u8, d.params[0].value, "squares * "))) {
        return false; // the resistor program is written for R alone
    }
    for (d.params) |p| if (std.ascii.eqlIgnoreCase(p.key, name)) return true;
    return false;
}

/// True when a DEVICE statement was written for `d`'s element and model.
fn isWritten(c: *W, seen: *const Seen, d: ir.Device) bool {
    var buf: [256]u8 = undefined;
    const key = std.fmt.bufPrint(&buf, "{s} {s}", .{ elementOf(d), d.name }) catch return false;
    _ = c;
    return seen.contains(key);
}
