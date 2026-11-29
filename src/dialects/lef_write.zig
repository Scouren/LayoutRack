//! Canonical rules → technology LEF: each check is raised into the
//! `lef.Layer` row of the LEF layer it constrains, and the rows are printed
//! in layer order. Reading the output back gives the same checks
//! (`lef.zig` lowers each statement to the forms raised here).
//!
//! LEF layers are the canonical layers whose `purpose` is a LEF `TYPE`
//! (what the LEF reader gives), in their order. A rule set with none (a
//! Magic deck) gets them from its connections: a layer that is the lower
//! layer of one connection and the upper of another is `ROUTING`, as is
//! the top of such a chain, and the via of a connection between two of
//! them is its `CUT`; that is an `assumed` row. A check on a derived layer
//! whose first member is a LEF layer (`*m1,rm1` = met1 + its contacts) is
//! written on that layer and is `permissive`: LEF checks that layer alone.
//!
//! LEF has no switches: a check under a condition is written when the
//! condition holds for the switch defaults (`opts.switches` over the rules'
//! own), and left out otherwise, counted in one info row.
//!
//! Inclusive canonical thresholds become LEF's strict ones on the database
//! grid: `wide_width w` (at least w) is `WIDTH w - 1dbu` (greater than),
//! so the reader's `3+1dbu` is written `3` and Magic's `3.005` is `3.004`.
//!
//! Cites: Si2 LEF/DEF Language Reference 5.8, LEF Syntax, "Layer (Routing)",
//! "Layer (Cut)"; docs/dev/PLAN.md 3 (nothing dropped in silence).
//!
//! Contents:
//! - `pub const caps: caps_mod.Caps`
//! - `pub fn write(arena: Allocator, rules: *const ir.Rules, opts: write_mod.Options,
//!   w: *std.Io.Writer, report: *ir.Report) Error!void`
//! - `pub const Error`

const std = @import("std");
const ir = @import("../core/ir.zig");
const schema = @import("../core/schema.zig");
const decimal = @import("../core/decimal.zig");
const caps_mod = @import("../caps.zig");
const write_mod = @import("../write.zig");
const lef = @import("lef.zig");
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const assert = std.debug.assert;
const Decimal = decimal.Decimal;
const Length = decimal.Length;
const NodeId = ir.NodeId;
const Key = schema.Key;
const Op = schema.Op;

/// What `lef.read` produces and `write` takes.
pub const caps: caps_mod.Caps = .{
    .read = sets,
    .write = sets,
    .reasons = &.{
        .{ .construct = "metric", .why = "LEF does not say how corners are measured" },
        .{ .construct = "shielded", .why = "LEF does not say whether shapes shield" },
        .{ .construct = "edge_rule", .why = "LEF has no general edge rules" },
    },
};

pub const Error = Allocator.Error || Writer.Error;

/// `rules` as a technology LEF on `w`, with the checks of `opts.stages` only
/// (all when null) that hold for the switch defaults. A check LEF cannot
/// hold, or an option it cannot state, is an `unsupported` row; the rest is
/// written.
pub fn write(
    arena: Allocator,
    rules: *const ir.Rules,
    opts: write_mod.Options,
    w: *Writer,
    report: *ir.Report,
) Error!void {
    var c: W = .{ .arena = arena, .rules = rules, .g = &rules.graph, .report = report };
    for (rules.layers.items) |l| try c.layer_expr.put(arena, l.name, l.expr);
    try c.layerList();
    var other: usize = 0;
    for (rules.checks.items) |chk| {
        const st = opts.stages orelse &.{chk.stage};
        if (std.mem.indexOfScalar(schema.Stage, st, chk.stage) == null) continue;
        if (!applies(&rules.graph, rules.switches.items, opts.switches, chk)) {
            other += 1;
            continue;
        }
        try c.raise(chk);
    }
    if (other > 0) try write_mod.row(report, .info, .skipped, "", "{d} checks hold under other " ++
        "switch values only: LEF has no switches, so they are left out (--switch picks)", .{other});
    try c.print(w);
    assert(c.lays.items.len == c.index.count());
}

// ---- private ----

const sets: caps_mod.Sets = .{
    .checks = &.{ .width, .space, .enclose, .area, .max_width, .off_grid },
    .ops = &.{ .ref, .gds, .named, .holes, .extent },
    .options = &.{
        .value,     .cmp,        .wide_width, .wide_width_max, .min_projection,
        .eol_width, .eol_within, .same_net,   .directional,
    },
    .stages = &.{.drc},
};

/// How far a derived layer is followed to the LEF layer it starts with.
const principal_depth_max = 64;

/// One cell of a run-length spacing table, before the table is built:
/// LEF thresholds (strict), 0 where the check has none.
const Cell = struct { layer: usize, width: Decimal, prl: Decimal, value: Decimal };

/// The enclosure of `cut` by the routing layer on `side`.
const Encl = struct { cut: usize, side: lef.Side, lo: ?Decimal = null, hi: ?Decimal = null };

const W = struct {
    arena: Allocator,
    rules: *const ir.Rules,
    g: *const ir.Graph,
    report: *ir.Report,
    layer_expr: std.AutoHashMapUnmanaged(ir.Name, NodeId) = .empty,
    lays: std.ArrayList(lef.Layer) = .empty,
    index: std.StringHashMapUnmanaged(usize) = .empty,
    cells: std.ArrayList(Cell) = .empty,
    encl: std.ArrayList(Encl) = .empty,
    grid: ?Decimal = null,

    fn layerList(c: *W) Error!void {
        for (c.rules.layers.items) |l| {
            const kind = std.meta.stringToEnum(lef.Kind, l.purpose) orelse continue;
            try c.addLayer(c.g.str(l.name), kind);
        }
        if (c.lays.items.len == 0) try c.inferLayers();
    }

    fn addLayer(c: *W, name: []const u8, kind: lef.Kind) Error!void {
        if (c.index.contains(name)) return;
        try c.index.put(c.arena, name, c.lays.items.len);
        try c.lays.append(c.arena, .{ .name = name, .line = 0, .kind = kind });
    }

    /// Routing and cut layers from the connections (see the header).
    fn inferLayers(c: *W) Error!void {
        const cs = c.rules.connects.items;
        var routing: std.AutoHashMapUnmanaged(ir.Name, void) = .empty;
        for (cs) |x| if (x.via != null) for (cs) |y| {
            if (y.via != null and y.b == x.a) try routing.put(c.arena, x.a, {});
        };
        for (cs) |x| if (x.via != null and routing.contains(x.a)) try routing.put(c.arena, x.b, {});
        // The bottom: a routing layer no connection from a routing layer reaches.
        var at: ?ir.Name = for (cs) |x| {
            if (!routing.contains(x.a)) continue;
            const reached = for (cs) |y| {
                if (y.b == x.a and routing.contains(y.a)) break true;
            } else false;
            if (!reached) break x.a;
        } else null;
        var steps: usize = 0;
        while (at) |a| : (steps += 1) {
            assert(steps <= cs.len); // each step climbs one connection
            try c.addLayer(c.g.str(a), .routing);
            at = null;
            for (cs) |x| if (x.a == a and x.via != null and routing.contains(x.b)) {
                if (c.index.contains(c.g.str(x.b))) continue;
                if (c.viaCount(x.via.?, &routing) == 1) try c.addLayer(c.g.str(x.via.?), .cut);
                at = x.b;
                break;
            };
        }
        var names: std.ArrayList(u8) = .empty;
        for (c.lays.items, 0..) |l, i| try names.print(c.arena, "{s}{s} {t}", .{
            if (i == 0) "" else ",", l.name, l.kind.?,
        });
        try write_mod.row(c.report, .info, .assumed, "", "no layer has a LEF TYPE: LEF layers " ++
            "from the connections:{s}", .{names.items});
    }

    /// How many connections between two routing layers use `via`.
    fn viaCount(c: *const W, via: ir.Name, routing: anytype) usize {
        var n: usize = 0;
        for (c.rules.connects.items) |x| {
            if (x.via == via and routing.contains(x.a) and routing.contains(x.b)) n += 1;
        }
        return n;
    }

    fn raise(c: *W, chk: ir.Check) Error!void {
        const g = c.g;
        const e = chk.expr;
        const op = g.opOf(e);
        if (chk.stage != .drc) return c.no(chk.id, @tagName(op), "LEF holds DRC rules only");
        var used: std.EnumSet(Key) = .initMany(&.{ .value, .cmp });
        if (g.opt(e, .cmp)) |v| if (!std.mem.eql(u8, g.str(v.name), "lt")) {
            return c.no(chk.id, "cmp", "LEF's limits are minimums: only `lt` is written");
        };
        const ins = g.inputsOf(e);
        assert(ins.len >= schema.info(op).inputs_min);
        switch (op) {
            .width, .max_width => {
                const l = try c.layerOf(chk.id, ins[0]) orelse return;
                const lay = &c.lays.items[l];
                const slot = if (op == .width) &lay.min_width else &lay.max_width;
                try c.fill(chk.id, slot, try c.length(chk.id, e, .value) orelse return);
            },
            .area => {
                const hole = g.opOf(ins[0]) == .holes;
                const of = if (hole) g.inputsOf(ins[0])[0] else ins[0];
                const lay = &c.lays.items[try c.layerOf(chk.id, of) orelse return];
                const slot = if (hole) &lay.enclosed_area else &lay.area;
                try c.fill(chk.id, slot, g.opt(e, .value).?.area);
            },
            .space => try c.space(chk.id, e, &used),
            .enclose => try c.enclose(chk.id, e, &used),
            .off_grid => {
                const why = "LEF has one grid, for the whole layout";
                if (g.opOf(ins[0]) != .extent) return c.no(chk.id, "off_grid", why);
                if (c.grid != null) return c.no(chk.id, "off_grid", "LEF has one grid");
                c.grid = try c.length(chk.id, e, .value) orelse return;
            },
            else => return c.no(chk.id, @tagName(op), "LEF has no such rule"),
        }
        for (g.optsOf(e)) |o| if (!used.contains(o.key)) {
            try c.no(chk.id, @tagName(o.key), "LEF has no form for it; written without it");
        };
    }

    fn space(c: *W, id: []const u8, e: NodeId, used: *std.EnumSet(Key)) Error!void {
        const g = c.g;
        const ins = g.inputsOf(e);
        assert(ins.len >= 1);
        assert(ins.len <= 2);
        const l = try c.layerOf(id, ins[0]) orelse return;
        const v = try c.length(id, e, .value) orelse return;
        const lay = &c.lays.items[l];
        const s: lef.Spacing = .{ .line = 0, .value = v, .form = .plain };
        if (ins.len == 2) {
            const m = try c.layerOf(id, ins[1]) orelse return;
            if (m != l) {
                if (lay.kind != .cut) return c.no(id, "space", "LEF states the spacing of two " ++
                    "layers on a cut layer only");
                var two = s;
                two.form = .{ .layer = c.lays.items[m].name };
                return lay.spacings.append(c.arena, two);
            }
        }
        const has = struct {
            fn f(gr: *const ir.Graph, x: NodeId, k: Key) bool {
                return gr.opt(x, k) != null;
            }
        }.f;
        if (has(g, e, .eol_width) and has(g, e, .eol_within)) {
            used.insert(.eol_width);
            used.insert(.eol_within);
            var x = s;
            x.form = .{ .eol = .{
                try c.length(id, e, .eol_width) orelse return,
                try c.length(id, e, .eol_within) orelse return,
            } };
            return lay.spacings.append(c.arena, x);
        }
        if (g.opt(e, .same_net)) |f| if (f.flag) {
            used.insert(.same_net);
            var x = s;
            x.form = .same_net;
            return lay.spacings.append(c.arena, x);
        };
        if (has(g, e, .wide_width) and has(g, e, .wide_width_max) and !has(g, e, .min_projection)) {
            used.insert(.wide_width);
            used.insert(.wide_width_max);
            var x = s;
            x.form = .{ .range = .{
                try c.length(id, e, .wide_width) orelse return,
                try c.length(id, e, .wide_width_max) orelse return,
            } };
            return lay.spacings.append(c.arena, x);
        }
        if (has(g, e, .wide_width) or has(g, e, .min_projection)) {
            used.insert(.wide_width);
            used.insert(.min_projection);
            return c.cells.append(c.arena, .{
                .layer = l,
                .width = try c.threshold(id, e, .wide_width) orelse return,
                .prl = try c.threshold(id, e, .min_projection) orelse return,
                .value = v,
            });
        }
        try lay.spacings.append(c.arena, s);
    }

    fn enclose(c: *W, id: []const u8, e: NodeId, used: *std.EnumSet(Key)) Error!void {
        const g = c.g;
        const ins = g.inputsOf(e);
        assert(ins.len == 2);
        const cut = try c.layerOf(id, ins[0]) orelse return;
        const metal = try c.layerOf(id, ins[1]) orelse return;
        if (c.lays.items[cut].kind != .cut) return c.no(id, "enclose", "LEF encloses cuts only");
        const side: lef.Side = for ([_]lef.Side{ .below, .above }) |sd| {
            const n = c.neighbour(cut, sd) orelse continue;
            if (n == metal) break sd;
        } else return c.no(id, "enclose", "LEF encloses a cut by its neighbouring routing layers");
        const v = try c.length(id, e, .value) orelse return;
        used.insert(.directional);
        const directional = if (g.opt(e, .directional)) |f| f.flag else false;
        const slot = for (c.encl.items) |*x| {
            if (x.cut == cut and x.side == side) break x;
        } else blk: {
            try c.encl.append(c.arena, .{ .cut = cut, .side = side });
            break :blk c.encl.lastPtr().?;
        };
        const field = if (directional) &slot.hi else &slot.lo;
        if (field.* != null) return c.no(id, "enclose", "LEF has one ENCLOSURE per side of a cut");
        field.* = v;
    }

    /// The routing layer next to LEF layer `i` on `side`.
    fn neighbour(c: *const W, i: usize, side: lef.Side) ?usize {
        assert(side != .both);
        if (side == .below) {
            var j = i;
            while (j > 0) {
                j -= 1;
                if (c.lays.items[j].kind == .routing) return j;
            }
            return null;
        }
        for (c.lays.items[i + 1 ..], i + 1..) |x, j| if (x.kind == .routing) return j;
        return null;
    }

    /// The LEF layer `node` is, or is derived from: the first input of a
    /// derived `or` (`*m1,rm1` = met1 + its contacts) or of a selection
    /// (`interacting`, ...), followed to a LEF layer. Derived is a
    /// `permissive` row: LEF checks that layer alone. Null after an
    /// `unsupported` row.
    fn layerOf(c: *W, id: []const u8, node: NodeId) Error!?usize {
        const g = c.g;
        assert(@backingInt(node) < g.ops.items.len);
        var at = node;
        var derived = false;
        var depth: usize = 0;
        while (depth < principal_depth_max) : (depth += 1) {
            switch (g.opOf(at)) {
                .interacting, .inside, .outside, .covering => {
                    at = g.inputsOf(at)[0];
                    derived = true;
                    continue;
                },
                .ref => {},
                else => break,
            }
            const name = g.opt(at, .what).?.name;
            if (c.index.get(g.str(name))) |i| {
                if (derived) try write_mod.row(c.report, .@"error", .permissive, id, "operand " ++
                    "{f} is derived from LEF layer '{s}': LEF checks that layer alone", .{
                    describe(g, node), c.lays.items[i].name,
                });
                return i;
            }
            const expr = c.layer_expr.get(name) orelse break;
            at = switch (g.opOf(expr)) {
                .ref => expr, // another name for a layer
                .@"or" => g.inputsOf(expr)[0],
                else => break,
            };
            derived = derived or g.opOf(expr) == .@"or";
        }
        try c.no(id, "operand", "it names no LEF layer");
        return null;
    }

    /// Key `k` of `e` as a LEF number: µm plus its dbu term on the database grid.
    fn length(c: *W, id: []const u8, e: NodeId, k: Key) Error!?Decimal {
        const l = c.g.opt(e, k).?.len;
        return c.onGrid(id, l, l.dbu);
    }

    /// An inclusive bound `k` (at least) as LEF's strict one (greater than): 1 dbu
    /// less; 0 when `e` has none.
    fn threshold(c: *W, id: []const u8, e: NodeId, k: Key) Error!?Decimal {
        const l = (c.g.opt(e, k) orelse return Decimal.zero).len;
        const less = lef.add(l.dbu, Decimal.fromInt(-1)) orelse {
            try c.no(id, "value", "out of range");
            return null;
        };
        return c.onGrid(id, l, less);
    }

    fn onGrid(c: *W, id: []const u8, l: Length, dbu: Decimal) Error!?Decimal {
        if (dbu.isZero()) return l.um;
        const step = dbu.mul(c.rules.dbu_nm.shift(-3));
        if (step) |s| if (lef.add(l.um, s)) |sum| return sum;
        try c.no(id, "value", "out of range");
        return null;
    }

    fn fill(c: *W, id: []const u8, slot: *?lef.Val, v: Decimal) Error!void {
        if (slot.* != null) return c.no(id, "value", "LEF has one such value per layer");
        slot.* = .{ .value = v, .line = 0 };
    }

    fn no(c: *W, id: []const u8, construct: []const u8, why: []const u8) Error!void {
        try write_mod.unsupported(c.report, id, construct, "lef", why);
    }

    fn print(c: *W, w: *Writer) Error!void {
        try w.writeAll("VERSION 5.8 ;\nBUSBITCHARS \"[]\" ;\nDIVIDERCHAR \"/\" ;\n\n");
        try w.print("UNITS\n  DATABASE MICRONS {d} ;\nEND UNITS\n\n", .{try c.microns()});
        if (c.grid) |g| try w.print("MANUFACTURINGGRID {f} ;\n\n", .{g});
        for (c.lays.items, 0..) |*lay, i| try c.printLayer(w, lay, i);
        try w.writeAll("END LIBRARY\n");
    }

    /// `DATABASE MICRONS n` with `n × dbu_nm = 1000`; 1000 after a row when none fits.
    fn microns(c: *W) Error!i64 {
        for ([_]i64{ 100, 200, 400, 800, 1000, 2000, 4000, 8000, 10000, 20000 }) |n| {
            const nm = Decimal.fromInt(n).mul(c.rules.dbu_nm) orelse continue;
            if (nm.eql(Decimal.fromInt(1000))) return n;
        }
        try c.no("", "dbu_nm", "no LEF DATABASE MICRONS value gives this database unit");
        return 1000;
    }

    fn printLayer(c: *W, w: *Writer, lay: *lef.Layer, i: usize) Error!void {
        assert(i < c.lays.items.len);
        try w.print("LAYER {s}\n  TYPE {s} ;\n", .{ lay.name, kindWord(lay.kind.?) });
        if (lay.min_width) |v| try w.print("  WIDTH {f} ;\n", .{v.value});
        if (lay.max_width) |v| try w.print("  MAXWIDTH {f} ;\n", .{v.value});
        const tabled = for (c.cells.items) |x| {
            if (x.layer == i) break true;
        } else false;
        for (lay.spacings.items) |s| {
            if (tabled and s.form == .plain) {
                try c.cells.append(c.arena, .{
                    .layer = i,
                    .width = Decimal.zero,
                    .prl = Decimal.zero,
                    .value = s.value,
                });
                continue;
            }
            try w.print("  SPACING {f}", .{s.value});
            switch (s.form) {
                .plain => {},
                .range => |r| try w.print(" RANGE {f} {f}", .{ r[0], r[1] }),
                .eol => |x| try w.print(" ENDOFLINE {f} WITHIN {f}", .{ x[0], x[1] }),
                .same_net => try w.writeAll(" SAMENET"),
                .layer => |n| try w.print(" LAYER {s}", .{n}),
            }
            try w.writeAll(" ;\n");
        }
        if (tabled) try c.printTable(w, i);
        if (lay.area) |v| try w.print("  AREA {f} ;\n", .{v.value});
        if (lay.enclosed_area) |v| try w.print("  MINENCLOSEDAREA {f} ;\n", .{v.value});
        try c.printEnclosures(w, i);
        try w.print("END {s}\n\n", .{lay.name});
    }

    /// Rows and columns are the thresholds the cells use, plus 0; each entry is
    /// the largest spacing of the cells it reaches, which is what the cells
    /// require as separate checks.
    fn printTable(c: *W, w: *Writer, i: usize) Error!void {
        var widths: std.ArrayList(Decimal) = .empty;
        var prls: std.ArrayList(Decimal) = .empty;
        try widths.append(c.arena, Decimal.zero);
        try prls.append(c.arena, Decimal.zero);
        for (c.cells.items) |x| if (x.layer == i) {
            try addSorted(c.arena, &widths, x.width);
            try addSorted(c.arena, &prls, x.prl);
        };
        try w.writeAll("  SPACINGTABLE\n    PARALLELRUNLENGTH");
        for (prls.items) |p| try w.print(" {f}", .{p});
        for (widths.items, 0..) |wd, r| {
            try w.print("\n    WIDTH {f}", .{wd});
            for (prls.items) |p| {
                var best = Decimal.zero;
                for (c.cells.items) |x| {
                    if (x.layer != i) continue;
                    if (lef.order(x.width, wd) == .gt or lef.order(x.prl, p) == .gt) continue;
                    if (lef.order(x.value, best) == .gt) best = x.value;
                }
                try w.print(" {f}", .{best});
            }
            assert(r < widths.items.len);
        }
        try w.writeAll(" ;\n");
    }

    fn printEnclosures(c: *W, w: *Writer, cut: usize) Error!void {
        var sides: [2]?Encl = .{ null, null };
        for (c.encl.items) |x| if (x.cut == cut) {
            sides[@backingInt(x.side)] = x;
        };
        assert(@backingInt(lef.Side.below) == 0);
        const b = sides[0];
        const a = sides[1];
        if (b != null and a != null and same(b.?, a.?)) return encl(w, "", b.?);
        if (b) |x| try encl(w, "BELOW ", x);
        if (a) |x| try encl(w, "ABOVE ", x);
    }
};

/// Whether every condition of `chk` holds for the switch values: `set` by
/// name, else the switch's own default.
fn applies(
    g: *const ir.Graph,
    switches: []const ir.Switch,
    set: []const write_mod.SwitchValue,
    chk: ir.Check,
) bool {
    for (chk.condition) |cd| {
        const name = g.str(cd.name);
        const v = for (set) |s| {
            if (std.mem.eql(u8, s.name, name)) break s.value;
        } else for (switches) |s| {
            if (s.name == cd.name) break g.str(s.default);
        } else return false;
        const ok = for (cd.values) |x| {
            if (std.mem.eql(u8, g.str(x), v)) break true;
        } else false;
        if (!ok) return false;
    }
    return true;
}

/// `'name'` of a layer, else `a '<op>' expression`.
fn describe(g: *const ir.Graph, node: NodeId) Described {
    return .{ .g = g, .node = node };
}

const Described = struct {
    g: *const ir.Graph,
    node: NodeId,

    pub fn format(d: Described, w: *Writer) Writer.Error!void {
        const g = d.g;
        if (g.opOf(d.node) == .ref) return w.print("'{s}'", .{g.str(g.opt(d.node, .what).?.name)});
        try w.print("a '{t}' expression", .{d.g.opOf(d.node)});
    }
};

fn encl(w: *Writer, side: []const u8, x: Encl) Writer.Error!void {
    const lo = x.lo orelse Decimal.zero;
    try w.print("  ENCLOSURE {s}{f} {f} ;\n", .{ side, lo, x.hi orelse lo });
}

fn same(a: Encl, b: Encl) bool {
    return optEql(a.lo, b.lo) and optEql(a.hi, b.hi);
}

fn optEql(a: ?Decimal, b: ?Decimal) bool {
    if (a == null or b == null) return a == null and b == null;
    return a.?.eql(b.?);
}

fn kindWord(k: lef.Kind) []const u8 {
    return switch (k) {
        .routing => "ROUTING",
        .cut => "CUT",
        .masterslice => "MASTERSLICE",
        .overlap => "OVERLAP",
        .implant => "IMPLANT",
    };
}

fn addSorted(arena: Allocator, list: *std.ArrayList(Decimal), d: Decimal) Allocator.Error!void {
    for (list.items, 0..) |x, i| switch (lef.order(d, x)) {
        .eq => return,
        .lt => return list.insert(arena, i, d),
        .gt => {},
    };
    try list.append(arena, d);
}

const rules_json = @import("../rules_json.zig");

/// The `rules` JSON of `r` with every check message blanked: LEF keeps no
/// messages, and the reader's say which line they came from.
fn structure(arena: Allocator, r: *ir.Rules) ![]const u8 {
    for (r.checks.items) |*c| {
        c.message = "";
        c.file = "";
        c.line = 0;
    }
    var a: Writer.Allocating = .init(arena);
    try rules_json.write(&a.writer, r);
    return a.written();
}

/// LEF → canonical → LEF → canonical; asserts both canonical forms are
/// equal and the second LEF is the first, byte for byte.
fn roundTrip(arena: Allocator, text: []const u8) !void {
    var report: ir.Report = .init(arena);
    var one = try lef.read(arena, text, .{}, &report);
    var out1: Writer.Allocating = .init(arena);
    try write(arena, &one, .{}, &out1.writer, &report);
    var two = try lef.read(arena, out1.written(), .{}, &report);
    var out2: Writer.Allocating = .init(arena);
    try write(arena, &two, .{}, &out2.writer, &report);
    try std.testing.expectEqualStrings(out1.written(), out2.written());
    try std.testing.expectEqualStrings(try structure(arena, &one), try structure(arena, &two));
    for (report.entries.items) |e| try std.testing.expect(e.code != .unsupported);
}

test "a technology LEF round-trips through the canonical rules" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const text =
        \\UNITS DATABASE MICRONS 2000 ; END UNITS
        \\MANUFACTURINGGRID 0.005 ;
        \\LAYER m1 TYPE ROUTING ; WIDTH 0.14 ;
        \\  SPACINGTABLE PARALLELRUNLENGTH 0 1 WIDTH 0 0.14 0.14 WIDTH 3 0.28 0.3 ;
        \\  AREA 0.083 ; MINENCLOSEDAREA 0.14 ;
        \\END m1
        \\LAYER v1 TYPE CUT ; WIDTH 0.15 ; SPACING 0.17 ;
        \\  ENCLOSURE BELOW 0.055 0.085 ; ENCLOSURE ABOVE 0.03 0.03 ;
        \\END v1
        \\LAYER m2 TYPE ROUTING ; MINWIDTH 0.23 ; MAXWIDTH 30 ; SPACING 0.23 ;
        \\  SPACING 0.3 RANGE 10.005 999 ; SPACING 0.1 ENDOFLINE 0.2 WITHIN 0.05 ;
        \\END m2
        \\
    ;
    try roundTrip(arena_state.allocator(), text);
}

test "the sky130 and IHP tech LEFs round-trip" {
    const home = std.testing.environ.getPosix("HOME") orelse return error.SkipZigTest;
    const files = [_][]const u8{
        ".volare/sky130A/libs.ref/sky130_fd_sc_hd/techlef/sky130_fd_sc_hd__nom.tlef",
        "pdks/IHP-Open-PDK/ihp-sg13g2/libs.ref/sg13g2_stdcell/lef/sg13g2_tech.lef",
    };
    var found: usize = 0;
    for (files) |f| {
        var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const path = try std.fs.path.join(arena, &.{ home, f });
        const cwd = std.Io.Dir.cwd();
        const text = cwd.readFileAlloc(std.testing.io, path, arena, .limited(1 << 24)) catch
            continue;
        try roundTrip(arena, text);
        found += 1;
    }
    if (found == 0) return error.SkipZigTest;
}
