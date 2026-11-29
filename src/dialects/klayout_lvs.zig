//! Canonical connectivity, recognition and compare settings as a KLayout LVS deck.
//! See KLayout's DRC and LVS Netter references and its built-in device extractors.
//!
//! Contents:
//! - `pub fn write(arena: Allocator, rules: *const ir.Rules, w: *Writer,
//!   report: *ir.Report) Error!void`

const std = @import("std");
const ir = @import("../core/ir.zig");
const schema = @import("../core/schema.zig");
const decimal = @import("../core/decimal.zig");
const output = @import("../write.zig");
const erc = @import("klayout_erc.zig");
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const Error = output.Error;
const assert = std.debug.assert;
const Str = []const u8;
const eq = std.mem.eql;

pub fn write(arena: Allocator, rules: *const ir.Rules, w: *Writer, report: *ir.Report) Error!void {
    var c: Context = .{ .arena = arena, .rules = rules, .w = w, .report = report };
    for (rules.layers.items) |l| {
        try c.layers.put(arena, rules.graph.str(l.name), l);
        for (l.aliases) |a| try c.layers.put(arena, rules.graph.str(a), l);
    }
    assert(c.layers.count() >= rules.layers.items.len);
    try w.writeAll("deep\nsource($input, $top_cell)\nreport_lvs($report)\n");
    for (rules.devices.items) |d| {
        if (pair(d.options, "form") != null) c.magic = true;
        if (d.class) |cl| try c.classes.put(arena, d.name, cl);
    }
    try c.schematic();
    for (rules.connects.items) |cn| try c.connect(cn);
    // Device extraction adds terminal shapes to the layers it names: ERC copies come first.
    const has_erc = erc.any(rules);
    if (has_erc) try erc.copies(rules, w, &c);
    for (rules.devices.items) |d| try c.device(d);
    if (c.magic) try w.writeAll("align\nnetlist.make_top_level_pins\n");
    // Magic's extracted top-level ports are part of its external circuit interface.
    var pins = c.magic;
    for (rules.compare.items) |s| {
        if (s.kind == .require_pins and s.condition.len == 0) pins = true else try c.setting(s);
    }
    if (c.magic) try w.writeAll("netlist.simplify\nschematic.simplify\n");
    // An ERC run has no reference: compare only when `-rd schematic=` is given.
    if (has_erc) try w.writeAll("if $schematic\n");
    try w.writeAll("matched = compare\n");
    if (pins) try w.writeAll("matched &&= flag_missing_ports\n");
    try w.writeAll("if netlist.top_circuit_count == 0 && schematic.top_circuit_count == 0\n");
    try w.writeAll("  puts 'No circuits to compare'\nelse\n");
    try w.writeAll("  puts(matched ? \"Netlists match\" : \"Netlists don't match\")\nend\n");
    if (has_erc) try w.writeAll("end\n");
    if (has_erc) try erc.write(arena, rules, w, report, &c);
}

const Source = enum { input, polygons, labels };
const Key = struct { node: ir.NodeId, source: Source };
const Context = struct {
    arena: Allocator,
    rules: *const ir.Rules,
    w: *Writer,
    report: *ir.Report,
    layers: std.StringHashMapUnmanaged(ir.Layer) = .empty,
    classes: std.StringHashMapUnmanaged(schema.DeviceClass) = .empty,
    memo: std.AutoHashMapUnmanaged(Key, ?Str) = .empty,
    magic: bool = false,
    labeled: std.AutoHashMapUnmanaged(ir.NodeId, void) = .empty,

    fn omit(c: *Context, who: Str, what: Str, reason: Str) Error!void {
        try output.unsupported(c.report, who, what, "klayout", reason);
        try c.w.print("# omitted {f} ({f})\n", .{ ruby(who), ruby(what) });
    }

    pub fn layer(c: *Context, name: Str) Error!?Str {
        const l = c.layers.get(name) orelse {
            try c.omit(name, "ref", "no layer definition");
            return null;
        };
        const conductor = try c.expr(l.expr, purpose(l.purpose), 0) orelse return null;
        if (c.magic and !(try c.labeled.getOrPut(c.arena, l.expr)).found_existing) {
            var inputs: std.AutoArrayHashMapUnmanaged(ir.NodeId, void) = .empty;
            try c.labelInputs(l.expr, &inputs, 0);
            for (inputs.keys()) |id| {
                const text = try c.expr(id, .labels, 0) orelse continue;
                const stmt = "connect({s}, {s}.interacting({s}))\n";
                try c.w.print(stmt, .{ conductor, text, conductor });
            }
        }
        return conductor;
    }

    // CIF input expressions carry the label-bearing GDS datatypes along with paint.
    // A boolean result in KLayout loses these texts. Attach the original texts at
    // their coordinates on the resulting conductor. A subtraction's mask carries no names.
    // tidy: allow-fn(recursion) node inputs form a DAG, bounded by Graph.depth_max
    fn labelInputs(
        c: *Context,
        id: ir.NodeId,
        ids: *std.AutoArrayHashMapUnmanaged(ir.NodeId, void),
        depth: u32,
    ) Error!void {
        assert(depth < ir.Graph.depth_max);
        const g = &c.rules.graph;
        const a = g.inputsOf(id);
        switch (g.opOf(id)) {
            .gds, .gds_any => try ids.put(c.arena, id, {}),
            .@"or" => for (a) |n| try c.labelInputs(n, ids, depth + 1),
            .not, .size, .@"and" => try c.labelInputs(a[0], ids, depth + 1),
            else => {},
        }
    }

    // tidy: allow-fn(recursion) graph nodes and references are bounded by Graph.depth_max
    pub fn expr(c: *Context, id: ir.NodeId, src: Source, depth: u32) Error!?Str {
        const g = &c.rules.graph;
        if (depth >= ir.Graph.depth_max) {
            try c.omit("layer", "ref", "cyclic or too deeply nested layer references");
            return null;
        }
        assert(@backingInt(id) < g.ops.items.len);
        const op = g.opOf(id);
        const key: Key = .{
            .node = id,
            .source = if (op == .gds or op == .gds_any) src else .input,
        };
        if (c.memo.getEntry(key)) |e| return e.value_ptr.*;
        if (op == .ref) {
            const name = g.str(g.opt(id, .what).?.name);
            const l = c.layers.get(name) orelse {
                try c.omit(name, "ref", "no layer definition");
                return null;
            };
            return c.expr(l.expr, purpose(l.purpose), depth + 1);
        }
        const ins = g.inputsOf(id);
        const args = try c.arena.alloc(Str, ins.len);
        for (ins, args) |n, *a| a.* = try c.expr(n, .input, depth + 1) orelse {
            try c.memo.put(c.arena, key, null);
            return null;
        };
        const value = try c.definition(id, key.source, args) orelse {
            try c.omit("layer", @tagName(op), "no equivalent layer expression");
            try c.memo.put(c.arena, key, null);
            return null;
        };
        const varname = try c.arena.print("l{d}_{t}", .{ @backingInt(id), key.source });
        try c.w.print("{s} = {s}\n", .{ varname, value });
        try c.memo.put(c.arena, key, varname);
        // Magic type lists are sets of conducting paint types. A boolean region in
        // KLayout is a separate conductor until it is joined to those component layers.
        if (c.magic and op == .@"or") {
            for (ins, args) |n, a| if (g.opOf(n) == .ref)
                try c.w.print("connect({s}, {s})\n", .{ varname, a });
        }
        return varname;
    }

    fn definition(c: *Context, id: ir.NodeId, src: Source, a: []const Str) Error!?Str {
        const g = &c.rules.graph;
        const op = g.opOf(id);
        const ar = c.arena;
        assert(a.len == g.inputsOf(id).len);
        return switch (op) {
            .gds => try ar.print("{t}({d}, {d})", .{
                src, g.opt(id, .layer).?.int, g.opt(id, .datatype).?.int,
            }),
            .gds_any => try ar.print("{t}({d})", .{ src, g.opt(id, .layer).?.int }),
            .extent => "extent",
            .empty => "polygon_layer",
            .@"or", .@"and", .not, .xor => try std.mem.join(ar, switch (op) {
                .@"or" => " | ",
                .@"and" => " & ",
                .not => " - ",
                .xor => " ^ ",
                else => unreachable,
            }, a),
            .size => blk: {
                const dx = g.opt(id, .dx) orelse return null;
                const dy = g.opt(id, .dy) orelse dx;
                const corner = if (g.opt(id, .corner)) |v| g.str(v.name) else "";
                const mode = if (eq(u8, corner, "square")) ", square_limit" else "";
                if (corner.len > 0 and mode.len == 0) return null;
                break :blk try ar.print("{s}.sized({f}, {f}{s})", .{
                    a[0], Length{ .v = dx.len }, Length{ .v = dy.len }, mode,
                });
            },
            .holes, .edges, .first, .second, .rectangles, .squares, .merge => try ar.print(
                "{s}.{s}",
                .{ a[0], if (op == .merge) "merged" else @tagName(op) },
            ),
            .interacting, .inside, .outside, .covering, .inside_part, .outside_part => blk: {
                const neg = if (g.opt(id, .negate)) |v| v.flag else false;
                break :blk try ar.print("{s}.{s}{t}({s})", .{
                    a[0], if (neg) "not_" else "", op, a[1],
                });
            },
            .with_area, .edge_filter => try c.filter(id, a[0]),
            .@"opaque" => try c.rubyLayer(id, a),
            else => null,
        };
    }

    fn filter(c: *Context, id: ir.NodeId, parent: Str) Error!?Str {
        const g = &c.rules.graph;
        const limit = g.opt(id, .value) orelse return null;
        const comparator = g.opt(id, .cmp) orelse return null;
        const cmp = g.str(comparator.name);
        const area = g.opOf(id) == .with_area;
        const method = if (area) "with_area" else "with_length";
        const v = Length{ .v = if (area) .{ .um = limit.area } else limit.len };
        if (eq(u8, cmp, "lt"))
            return try c.arena.print("{s}.{s}(nil, {f})", .{ parent, method, v });
        if (eq(u8, cmp, "ge"))
            return try c.arena.print("{s}.{s}({f}, nil)", .{ parent, method, v });
        if (eq(u8, cmp, "eq")) return try c.arena.print("{s}.{s}({f})", .{ parent, method, v });
        return null;
    }

    fn rubyLayer(c: *Context, id: ir.NodeId, args: []const Str) Error!?Str {
        const g = &c.rules.graph;
        const language = g.opt(id, .language) orelse return null;
        if (!eq(u8, g.str(language.name), "klayout")) return null;
        const what = g.opt(id, .what) orelse return null;
        const method = g.str(what.name);
        assert(args.len == g.inputsOf(id).len);
        if (args.len == 0) return null;
        if (eq(u8, method, "texts") and args.len == 1) {
            const pattern = g.opt(id, .cells) orelse return null;
            return try c.arena.print("{s}.texts({f})", .{ args[0], ruby(g.str(pattern.name)) });
        }
        if (eq(u8, method, "extents") and args.len == 1)
            return try c.arena.print("{s}.extents", .{args[0]});
        if (eq(u8, method, "overlapping") or eq(u8, method, "not_overlapping")) {
            if (args.len != 2) return null;
            return try c.arena.print("{s}.{s}({s})", .{ args[0], method, args[1] });
        }
        if (eq(u8, method, "extended") and args.len == 1) {
            const dx = g.opt(id, .dx) orelse return null;
            const dy = g.opt(id, .dy) orelse return null;
            return try c.arena.print("{s}.extended(:in=>{f}, :out=>{f})", .{
                args[0], Length{ .v = dx.len }, Length{ .v = dy.len },
            });
        }
        return null;
    }

    fn connect(c: *Context, cn: ir.Connect) Error!void {
        const g = &c.rules.graph;
        const an = g.str(cn.a);
        const bn = g.str(cn.b);
        if (cn.kind == .implicit) {
            try c.w.print("connect_implicit({f}, {f})\n", .{ ruby(bn), ruby(an) });
            return;
        }
        const a = try c.layer(an) orelse return;
        if (cn.kind == .soft) {
            if (c.softGlobal(cn.b)) |net|
                return c.w.print("soft_connect_global({s}, {f})\n", .{ a, ruby(net) });
        }
        if (cn.kind == .global) {
            if (c.softGlobal(cn.a) != null) return;
            try c.w.print("connect_global({s}, {f})\n", .{ a, ruby(bn) });
            return;
        }
        const bl = c.layers.get(bn);
        const b = if (cn.kind == .label and bl != null)
            try c.expr(bl.?.expr, .labels, 0) orelse return
        else
            try c.layer(bn) orelse return;
        if (cn.via) |v| {
            assert(cn.kind == .hard);
            const via = try c.layer(g.str(v)) orelse return;
            try c.w.print("connect({s}, {s})\nconnect({s}, {s})\n", .{ a, via, via, b });
        } else {
            const cmd = if (cn.kind == .soft) "soft_connect" else "connect";
            try c.w.print("{s}({s}, {s})\n", .{ cmd, a, b });
        }
    }

    fn softGlobal(c: *Context, n: ir.Name) ?Str {
        const g = &c.rules.graph;
        const l = c.layers.get(g.str(n)) orelse return null;
        if (!eq(u8, l.purpose, "soft_global")) return null;
        for (c.rules.connects.items) |cn| {
            if (cn.kind == .global and cn.a == n) return g.str(cn.b);
        }
        return null;
    }

    fn device(c: *Context, d: ir.Device) Error!void {
        const cl = d.class orelse return c.omit(d.name, "device", "no device class");
        for (d.options) |opt| {
            if (eq(u8, opt.key, "require") or eq(u8, opt.key, "exclude"))
                return c.omit(d.name, opt.key, "additional Magic device recognition mask");
        }
        const terminals = schema.deviceTerminals(cl);
        var vars: [4]Str = undefined;
        assert(terminals.len <= vars.len);
        for (terminals, vars[0..terminals.len]) |t, *v| {
            const name = pair(d.terminals, t) orelse
                return c.omit(d.name, @tagName(cl), "missing terminal");
            v.* = try c.layer(name) orelse return;
        }
        const seed = try c.layer(c.rules.graph.str(d.seed)) orelse return;
        var args: Writer.Allocating = .init(c.arena);
        const w = &args.writer;
        const strict = eq(u8, pair(d.options, "strict") orelse "", "true");
        const extractor: Str = switch (cl) {
            .mos3 => if (strict) "dmos3" else "mos3",
            .mos4 => if (strict) "dmos4" else "mos4",
            .res => "resistor",
            .res3 => "resistor_with_bulk",
            .cap => "capacitor",
            .cap3 => "capacitor_with_bulk",
            else => @tagName(cl),
        };
        const factor = try c.scale(d, cl) orelse return;
        try w.print("extract_devices({s}({f}{s}), {{", .{ extractor, ruby(d.name), factor });
        switch (cl) {
            .mos3, .mos4 => {
                if (strict) {
                    const s = try c.role(d, "s", vars[0]) orelse return;
                    const drain = try c.role(d, "d", vars[2]) orelse return;
                    try w.print("'S'=>{s}, 'D'=>{s}", .{ s, drain });
                } else {
                    const sd = try c.role(d, "sd", vars[0]) orelse return;
                    try w.print("'SD'=>{s}", .{sd});
                }
                try w.print(", 'G'=>{s}, 'tS'=>{s}, 'tG'=>{s}, 'tD'=>{s}", .{
                    seed, vars[0], vars[1], vars[2],
                });
                if (cl == .mos4 and !try c.bulk(w, d, vars[3], "B")) return;
            },
            else => if (!try c.passive(w, cl, d, seed, vars[0..terminals.len])) return,
        }
        try w.writeAll("})\n");
        try c.w.writeAll(args.written());
    }

    fn bulk(c: *Context, w: *Writer, d: ir.Device, terminal: Str, pin: Str) Error!bool {
        const well = try c.role(d, "w", terminal) orelse return false;
        try w.print(", 'W'=>{s}", .{well});
        if (!eq(u8, well, terminal)) try w.print(", 't{s}'=>{s}", .{ pin, terminal });
        return true;
    }

    fn role(c: *Context, d: ir.Device, key: Str, fallback: Str) Error!?Str {
        if (pair(d.options, key)) |n| return c.layer(n);
        return fallback;
    }

    fn scale(c: *Context, d: ir.Device, cl: schema.DeviceClass) Error!?Str {
        assert(d.class == cl);
        const res = cl == .res or cl == .res3;
        if (!res and cl != .cap and cl != .cap3) return "";
        const value = pair(d.params, if (res) "R" else "C") orelse {
            try c.omit(d.name, @tagName(cl), "missing sheet resistance or area capacitance");
            return null;
        };
        const parts: Str = if (res) "squares" else "area";
        if (eq(u8, value, parts)) return ", 1.0";
        const n = if (std.mem.startsWith(u8, value, parts)) value[parts.len..] else "";
        const factor = std.mem.trim(u8, n, " ");
        if (factor.len > 1 and factor[0] == '*') {
            const raw = std.mem.trim(u8, factor[1..], " ");
            if (number(raw)) return try c.arena.print(", {s}", .{raw});
        }
        try c.omit(d.name, @tagName(cl), "unrecognized parameter measure");
        return null;
    }

    fn passive(
        c: *Context,
        w: *Writer,
        cl: schema.DeviceClass,
        d: ir.Device,
        seed: Str,
        t: []const Str,
    ) Error!bool {
        assert(t.len == schema.deviceTerminals(cl).len);
        switch (cl) {
            .res, .res3 => {
                var joined = t[0];
                if (!eq(u8, t[0], t[1])) joined = try c.arena.print("({s} | {s})", .{ t[0], t[1] });
                const contact = try c.role(d, "c", joined) orelse return false;
                try w.print("'R'=>{s}, 'C'=>{s}, 'tA'=>{s}, 'tB'=>{s}", .{
                    seed, contact, t[0], t[1],
                });
            },
            .cap, .cap3 => {
                const p1 = try c.role(d, "p1", seed) orelse return false;
                const p2 = try c.role(d, "p2", t[1]) orelse return false;
                try w.print("'P1'=>{s}, 'P2'=>{s}, 'tA'=>{s}, 'tB'=>{s}", .{ p1, p2, t[0], t[1] });
            },
            .diode => {
                const p = try c.role(d, "p", t[0]) orelse return false;
                const n = try c.role(d, "n", t[1]) orelse return false;
                try w.print("'P'=>{s}, 'N'=>{s}, 'tA'=>{s}, 'tC'=>{s}", .{ p, n, t[0], t[1] });
            },
            .bjt3, .bjt4 => {
                for (schema.deviceTerminals(cl), t, 0..) |term, v, i| {
                    const key = try std.ascii.allocLowerString(c.arena, term);
                    const rec = try c.role(d, key, v) orelse return false;
                    try w.print("{s}'{s}'=>{s}, 't{s}'=>{s}", .{
                        if (i == 0) "" else ", ", term, rec, term, v,
                    });
                }
            },
            else => unreachable,
        }
        if (cl == .res3 or cl == .cap3) return c.bulk(w, d, t[2], "W");
        return true;
    }

    fn schematic(c: *Context) Error!void {
        if (!c.magic) return c.w.writeAll(if (erc.any(c.rules))
            "schematic($schematic) if $schematic\n"
        else
            "schematic($schematic)\n");
        try c.w.writeAll(
            \\class LayoutRackSpice < RBA::NetlistSpiceReaderDelegate
            \\  MODELS = {
            \\
        );
        for (c.rules.devices.items) |d| {
            const form = pair(d.options, "form") orelse continue;
            if (!eq(u8, form, "msubcircuit")) continue;
            const cl = d.class orelse continue;
            if (cl != .mos3 and cl != .mos4) continue;
            const rk = if (cl == .mos3) "MOS3Transistor" else "MOS4Transistor";
            try c.w.print("    {f}.upcase => [{f}, RBA::DeviceClass{s}],\n", .{
                ruby(d.name), ruby(d.name), rk,
            });
        }
        // Magic subcircuit model parameters on the reference X cards are in micrometres.
        try c.w.writeAll(
            \\  }
            \\  def parse_element(line, type)
            \\    super
            \\  rescue RuntimeError
            \\    # Geometric resistors give a model and dimensions in place of a resistance.
            \\    raise unless type == 'R'
            \\    data = super(line, 'X')
            \\    raise unless data.parameters['W'] && data.parameters['L']
            \\    raise unless data.net_names.size == 2
            \\    data.value = Float::NAN
            \\    data
            \\  end
            \\  def wants_subcircuit(name)
            \\    MODELS.key?(name.upcase)
            \\  end
            \\  def element(circuit, type, name, model, value, nets, params)
            \\    return super unless type == 'X' && wants_subcircuit(model)
            \\    canonical, kind = MODELS.fetch(model.upcase)
            \\    @classes ||= {}
            \\    cls = @classes[canonical]
            \\    unless cls
            \\      cls = kind.new
            \\      cls.name = canonical
            \\      circuit.netlist.add(cls)
            \\      @classes[canonical] = cls
            \\    end
            \\    device = circuit.create_device(cls, name)
            \\    nets.zip(%w[D G S B]).each { |net, pin| device.connect_terminal(pin, net) }
            \\    %w[W L AS AD PS PD].each { |p| device.set_parameter(p, params[p]) if params[p] }
            \\    true
            \\  end
            \\end
            \\schematic($schematic, RBA::NetlistSpiceReader.new(LayoutRackSpice.new))
            \\
        );
        assert(c.magic);
    }

    fn setting(c: *Context, s: ir.Compare) Error!void {
        const class = ruby(s.class);
        const a = s.args;
        if (s.condition.len != 0 or s.pattern) return c.noSetting(s);
        assert(s.circuit <= 2);
        switch (s.kind) {
            .@"align" => return c.w.writeAll("align\n"),
            .blackbox => return c.w.print("blank_circuit({f})\n", .{class}),
            .equate_classes => if (a.len != 0) {
                const circuit = a.len == 2 and eq(u8, a[1], "circuit");
                const fn_name = if (circuit) "same_circuits" else "same_device_classes";
                return c.w.print("{s}({f}, {f})\n", .{ fn_name, class, ruby(a[0]) });
            },
            .equate_nets => if (a.len == 2)
                return c.w.print("same_nets({f}, {f}, {f})\n", .{ class, ruby(a[0]), ruby(a[1]) }),
            .max_depth, .max_resistance, .min_capacitance => if (a.len == 1 and number(a[0])) {
                const cmd: Str = switch (s.kind) {
                    .max_depth => "max_depth",
                    .max_resistance => "max_res",
                    .min_capacitance => "min_caps",
                    else => unreachable,
                };
                return c.w.print("{s}({s})\n", .{ cmd, a[0] });
            },
            .ignore_class => if (s.circuit != 0) {
                const circuit = a.len == 1 and eq(u8, a[0], "circuit");
                const cmd = if (circuit) "same_circuits" else "same_device_classes";
                if (s.circuit == 1) return c.w.print("{s}({f}, nil)\n", .{ cmd, class });
                return c.w.print("{s}(nil, {f})\n", .{ cmd, class });
            },
            .parallel, .series => return c.combination(s),
            .prepare, .flatten => return c.prepare(s),
            .tolerance, .delete_property, .enable_property => return c.property(s),
            .permute => if (a.len >= 2 and s.class.len != 0 and !c.classes.contains(s.class)) {
                try c.w.print("equivalent_pins({f}", .{class});
                for (a) |p| {
                    if (std.fmt.parseUnsigned(u32, p, 10)) |n| {
                        try c.w.print(", {d}", .{n});
                    } else |_| try c.w.print(", {f}", .{ruby(p)});
                }
                return c.w.writeAll(")\n");
            },
            else => {},
        }
        try c.noSetting(s);
    }

    fn combination(c: *Context, s: ir.Compare) Error!void {
        if (s.args.len != 1) return c.noSetting(s);
        const mode = s.args[0];
        const enable = eq(u8, mode, "enable");
        if (!enable and !eq(u8, mode, "disable") and !eq(u8, mode, "none"))
            return c.noSetting(s);
        assert(s.kind == .parallel or s.kind == .series);
        const property_name = if (s.kind == .parallel) "parallel" else "serial";
        for ([_]Str{ "netlist", "schematic" }, 1..) |net, n| {
            if (s.circuit != 0 and s.circuit != n) continue;
            try c.w.print("{s}.each_device_class {{ |cls| cls.supports_{s}_combination = {s}", .{
                net, property_name, if (enable) "true" else "false",
            });
            if (s.class.len > 0) try c.w.print(" if cls.name.casecmp?({f})", .{ruby(s.class)});
            try c.w.writeAll(" }\n");
        }
    }

    fn noSetting(c: *Context, s: ir.Compare) Error!void {
        try c.omit(s.class, @tagName(s.kind), "no matching KLayout comparator setting");
        c.report.entries.items[c.report.entries.items.len - 1].line = s.line;
    }

    fn property(c: *Context, s: ir.Compare) Error!void {
        const a = s.args;
        const class = c.classes.get(s.class);
        if (s.class.len == 0 or a.len == 0) return c.noSetting(s);
        if (s.circuit != 0) return c.noSetting(s);
        for (a, 0..) |p, i| {
            if (i > 0 and s.kind == .tolerance) break;
            const prop = if (class) |cl| for (schema.deviceParams(cl)) |k| {
                if (std.ascii.eqlIgnoreCase(k, p)) break k;
            } else return c.noSetting(s) else p;
            if (s.kind == .tolerance) {
                if (a.len < 2 or a.len > 3 or !number(a[1])) return c.noSetting(s);
                const abs = if (a.len == 3) a[2] else "0";
                if (!number(abs)) return c.noSetting(s);
                try c.w.print("tolerance({f}, {f}, {s}, {s})\n", .{
                    ruby(s.class), ruby(prop), abs, a[1],
                });
            } else {
                assert(s.kind == .delete_property or s.kind == .enable_property);
                const ignore = s.kind == .delete_property;
                const cmd = if (ignore) "ignore_parameter" else "enable_parameter";
                try c.w.print("{s}({f}, {f})\n", .{ cmd, ruby(s.class), ruby(prop) });
            }
        }
    }

    fn prepare(c: *Context, s: ir.Compare) Error!void {
        for ([_]Str{ "netlist", "schematic" }, 1..) |net, n| {
            if (s.circuit != 0 and s.circuit != n) continue;
            if (s.kind == .flatten) {
                try c.w.print("{s}.flatten_circuit({f})\n", .{ net, ruby(s.class) });
                continue;
            }
            assert(s.kind == .prepare);
            for (s.args) |a| {
                const allowed = [_]Str{
                    "simplify", "combine_devices", "purge", "purge_nets", "make_top_level_pins",
                };
                for (allowed) |m| {
                    if (eq(u8, a, m)) break;
                } else return c.noSetting(s);
                try c.w.print("{s}.{s}\n", .{ net, a });
            }
        }
    }
};

fn purpose(s: Str) Source {
    if (eq(u8, s, "label") or eq(u8, s, "labels")) return .labels;
    return if (eq(u8, s, "drawing")) .polygons else .input;
}

fn pair(items: []const ir.Pair, key: Str) ?Str {
    for (items) |p| if (eq(u8, p.key, key)) return p.value;
    return null;
}

fn number(s: Str) bool {
    for (s) |ch| {
        if (!std.ascii.isDigit(ch) and std.mem.indexOfScalar(u8, "-+.eE", ch) == null) return false;
    }
    const n = std.fmt.parseFloat(f64, s) catch return false;
    return std.math.isFinite(n);
}

const Length = struct {
    v: decimal.Length,
    pub fn format(l: Length, w: *Writer) Writer.Error!void {
        try l.v.um.format(w);
        if (l.v.um.exp >= 0) try w.writeAll(".0");
        if (!l.v.plain()) try w.print(" + ({f}).dbu", .{l.v.dbu});
    }
};

const StringLiteral = struct {
    s: Str,
    pub fn format(l: StringLiteral, w: *Writer) Writer.Error!void {
        try w.writeByte('"');
        for (l.s) |ch| switch (ch) {
            '"', '\\', '#' => try w.writeAll(&.{ '\\', ch }),
            '\n' => try w.writeAll("\\n"),
            '\r' => try w.writeAll("\\r"),
            else => try w.writeByte(ch),
        };
        try w.writeByte('"');
    }
};

pub fn ruby(s: Str) StringLiteral {
    return .{ .s = s };
}
