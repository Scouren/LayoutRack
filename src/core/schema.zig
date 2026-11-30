//! The canonical vocabulary: operations of the layer and check graph, option
//! keys and the type of each value, stages, report severities and codes.
//! Every reader produces only these and every writer consumes only these;
//! no dialect is named here.
//!
//! Cites: docs/dev/PLAN.md 4.1-4.2 (ops, check options), 4.5 (identity).
//! The ops listed are those phase 1 needs; the rest of 4.2 comes with the
//! phases that read or write them.
//!
//! Contents:
//! - `pub const Op = enum(u8)`, `pub const OpInfo = struct`, `pub fn info(op: Op) OpInfo`
//! - `pub fn opByName(name: []const u8) ?Op`
//! - `pub const ValueType = enum`, `pub const Key = enum(u8)`, `pub const CompareKind = enum`
//! - `pub const DeviceClass = enum`, `pub fn deviceTerminals(c: DeviceClass) []const []const u8`,
//!   `pub fn deviceParams(c: DeviceClass) []const []const u8`, `pub const Measure = enum`,
//!   `pub const ConnectKind = enum`
//! - `pub fn keyType(op: Op, key: Key) ValueType`, `pub fn keyByName(name: []const u8) ?Key`
//! - `pub fn required(op: Op) []const Key`, `pub fn allowed(op: Op) []const Key`,
//!   `pub fn allows(op: Op, key: Key) bool`, `pub const Problem`,
//!   `pub fn problem(op: Op, opts: anytype) ?Problem`
//! - `pub fn words(key: Key) []const []const u8`
//! - `pub const NetKind = enum`, `pub const erc_later`
//! - `pub const Stage = enum`, `pub const Severity = enum`, `pub const Code = enum`

const std = @import("std");
const assert = std.debug.assert;

/// One operation of the graph. The JSON form writes the tag name.
pub const Op = enum(u8) {
    /// A named layer of the rule set, by name (JSON: the bare string).
    ref,
    /// A drawn layer: GDS `layer`, `datatype` (JSON: `["gds", 68, 20]`).
    gds,
    /// Everything: the extent of the layout.
    extent,
    /// Nothing.
    empty,
    /// A step with no canonical form; `what` names it. Its report row says why.
    unsupported,
    /// Intersection of all inputs.
    @"and",
    /// Union of all inputs.
    @"or",
    /// The first input minus the second.
    not,
    /// Symmetric difference of two inputs.
    xor,
    /// Each edge moved out by `dx`, `dy` (in when negative); `corner` says how
    /// corners are filled.
    size,
    /// The holes of the input, as polygons.
    holes,
    /// Polygons whose area compares to `value` by `cmp`.
    with_area,
    /// Cuts of side `size`, `space` apart, at least `border` inside each
    /// polygon (a contact array), aligned to a grid unless `centered`.
    squares_grid,
    /// Checks: each marks where the input breaks the rule. `value` and the
    /// options in PLAN 4.2 say what is measured and how.
    width,
    space,
    /// The second input encloses the first by `value`.
    enclose,
    /// The first input extends past the second by `value`.
    extend,
    overlap,
    area,
    /// Edge angles other than multiples of `value` degrees.
    angle,
    off_grid,
    max_width,
    /// Shapes that are not rectangles.
    rect_only,
    /// A general edge-neighbourhood rule: within `value` of an edge between
    /// the two inputs only `ok_types` may lie; `corner_types` and
    /// `corner_distance` extend it round corners; `four_way` checks all four
    /// directions.
    edge_rule,
    /// A drawn layer, every datatype: GDS `layer` (JSON: `["gds_any", 3]`).
    gds_any,
    /// Polygons of the first input that share area or an edge with the
    /// second (not a lone point); `negate`: those that do not.
    interacting,
    /// Polygons of the first input wholly inside the second (coincident
    /// edges allowed); `negate`: the rest.
    inside,
    /// Polygons of the first input sharing no area with the second; `negate`: the rest.
    outside,
    /// Polygons of the first input that contain a polygon of the second
    /// (coincident edges allowed); `negate`: the rest.
    covering,
    /// Shrunk by `value`, then grown by `value` (parts narrower than 2 × `value` vanish).
    open,
    /// Grown by `value`, then shrunk by `value`.
    close,
    /// The edges of the input's polygons.
    edges,
    /// The parts of the first input's edges that lie on the second input's edges.
    coincident,
    /// Edges of the input whose length compares to `value` by `cmp`.
    edge_filter,
    /// The input merged; with `min_count`, only where that many polygons overlap.
    merge,
    /// The input's vertices snapped to a grid of `value`.
    snap,
    /// Polygons that are rectangles; `negate`: the rest.
    rectangles,
    /// Polygons that are squares; `negate`: the rest.
    squares,
    /// Polygons whose number of holes compares to `value` by `cmp`.
    with_holes,
    /// Edges whose angle in degrees (of -90..90, against the x axis) compares to `value` by `cmp`.
    with_angle,
    /// The parts of the first input's edges inside the second input (not on its boundary).
    inside_part,
    /// The parts of the first input's edges outside the second input (not on its boundary).
    outside_part,
    /// The first edge of each edge pair.
    first,
    /// The second edge of each edge pair.
    second,
    /// Each edge pair as a polygon, grown by `value`; with 0, pairs of no area are dropped.
    to_region,
    /// Polygons of the input for which the predicate `what` holds (PLAN 5.1a: comparisons of
    /// `area`, `perimeter`, `holes`, `points` and `bbox_*` joined by `&&`, `||`, `!`).
    predicate,
    /// Source code with no canonical form, kept verbatim in `what` with its `language`; its
    /// inputs are the layers it reads. Same dialect to same dialect writes it back unchanged.
    @"opaque",
    /// A drawn layer the source names (`what`) without a GDS number (LEF, rules.txt).
    named,
    /// A rule value the source names without saying what it measures, on `extent`:
    /// `value` is the number as written, with no unit (IHP's rule-value file).
    named_value,
    /// Magic's `grow-min`: each tile (maximal horizontal strip) of the input that is narrower
    /// or shorter than `value` grows about its centre to `value`, then its box moves out to
    /// `grid`; `unit` is the layout unit its integer arithmetic runs in (docs/verification.md 18).
    grow_min,
    /// Magic's `bridge`: the input, with a box filled between two of its tiles that are at an
    /// outside corner of each other, less than `spacing` apart and overlapping by less than
    /// `value` (the bridge width); the box is `value` wide on the diagonal and on `grid`.
    bridge,
    /// The abutment box of each cell: the bounding box of the input's shapes in that cell.
    boundary,
    /// The area along each edge of the input (edges, with an inside, an outside): `inward`
    /// into the polygon the edge came from, `outward` away from it, and `at_start`, `at_end`
    /// past the edge's ends (KLayout `extended`, SVRF `EXPAND EDGE`).
    extended,
    /// ERC (PLAN 4.4), stage `erc`; the checks work on the extracted nets and devices.
    /// Two labels of different names on one net.
    label_short,
    /// One label name on two nets.
    label_open,
    /// A label that touches no shape of its layer.
    label_off_shape,
    /// Shapes of the input layer on a net with no label, no port and no device terminal.
    floating,
    /// A gate net with no source or drain connection and no port.
    floating_gate,
    /// A well (first input) with no tap (second input).
    floating_well,
    /// Each well (first input) is tied by a tap (second input) to a net of `net_kind`.
    well_tie,
    /// The body of every `device` (or of every mos) sits on a net of `net_kind`.
    bulk,
    /// Two different hard nets joined only through the soft layer (first input, a well or
    /// substrate) at shapes of the second input (the tap or contact layer that touches it).
    soft_connect,
    /// Latch-up: every diffusion (first input) is within `value` of a tap (second input),
    /// measured as the square grow of `size` is (a corner is `value` away on both axes).
    tap_distance,
    /// Every net that has shapes of the input layer (a pad) has a clamp: a device named `device`
    /// with one channel end on the net and the other on a net of `net_kind`.
    esd_path,
    /// A signal net that drives gates is driven from a supply above the gate rating of a device it
    /// drives (the highest power net on the other channel end of its drivers), and none of its
    /// drivers is a `device` (a level shifter).
    domain_crossing,
    /// Every net reaches a net of `net_kind` through device channels.
    path_to,
    /// Antenna ratio: on every net, the area of the second input (a metal) over the area of the
    /// first (the gates on the net) must not exceed `value`; a net with `diode` area `a` may
    /// reach `value + diode_credit * a` (um2). Nets are the connections of the rule set.
    antenna,
    /// Windows of `window` side, `step` apart, anchored at the lower left of the layout's extent
    /// and wholly inside it (`step` divides `window`), where the input's area over the window's
    /// compares to `value` (basis points: 2000 is 20%) by `cmp`; the markers are the windows.
    density,
    /// A net that is in two supply classes at once (power with ground, or two power voltages).
    supply_short,
    /// A device with a gate or channel net above its `device_rating`.
    overvoltage,
};

/// The shape of one op's JSON form and what its `value` means.
pub const OpInfo = struct {
    inputs_min: u8,
    /// `inputs_max_any`: no upper bound.
    inputs_max: u8,
    /// Options written positionally after the inputs, in this order.
    positional: []const Key = &.{},
    /// What `value` holds, for ops that take one.
    value: ValueType = .length,
    /// A rule check: the root of a `Check`.
    check: bool = false,
};

pub const inputs_max_any: u8 = 255;

pub fn info(op: Op) OpInfo {
    const i: OpInfo = switch (op) {
        .ref, .extent, .empty => .{ .inputs_min = 0, .inputs_max = 0 },
        .gds => .{ .inputs_min = 0, .inputs_max = 0, .positional = &.{ .layer, .datatype } },
        .unsupported => .{ .inputs_min = 0, .inputs_max = 0, .positional = &.{.what} },
        .@"and", .@"or" => .{ .inputs_min = 1, .inputs_max = inputs_max_any },
        .not, .xor => .{ .inputs_min = 2, .inputs_max = 2 },
        .size, .holes, .squares_grid => .{ .inputs_min = 1, .inputs_max = 1 },
        .with_area => .{ .inputs_min = 1, .inputs_max = 1, .value = .area },
        .width, .off_grid, .max_width, .rect_only => check(1, 1, .length),
        .overlap => check(1, 2, .length),
        .antenna => check(2, 2, .int),
        .density => check(1, 1, .int),
        .space => check(1, 2, .length),
        .enclose, .extend, .edge_rule => check(2, 2, .length),
        .area => check(1, 1, .area),
        .angle => check(1, 1, .int),
        .gds_any => .{ .inputs_min = 0, .inputs_max = 0, .positional = &.{.layer} },
        .grow_min, .bridge, .boundary, .extended => .{ .inputs_min = 1, .inputs_max = 1 },
        .interacting, .inside, .outside, .covering, .coincident => .{
            .inputs_min = 2,
            .inputs_max = 2,
        },
        .open, .close, .edges, .edge_filter => .{ .inputs_min = 1, .inputs_max = 1 },
        .merge, .rectangles, .squares, .first, .second => .{ .inputs_min = 1, .inputs_max = 1 },
        .snap, .to_region => .{ .inputs_min = 1, .inputs_max = 1 },
        .with_holes, .with_angle => .{ .inputs_min = 1, .inputs_max = 1, .value = .int },
        .inside_part, .outside_part => .{ .inputs_min = 2, .inputs_max = 2 },
        .predicate => .{ .inputs_min = 1, .inputs_max = 1 },
        .@"opaque" => .{ .inputs_min = 0, .inputs_max = inputs_max_any },
        .named => .{ .inputs_min = 0, .inputs_max = 0, .positional = &.{.what} },
        .named_value => check(1, 1, .name),
        .label_short, .label_open, .label_off_shape, .floating_gate => erc(0),
        .domain_crossing => erc(0),
        .bulk, .path_to, .supply_short, .overvoltage => erc(0),
        .floating, .esd_path => erc(1),
        .floating_well, .well_tie, .soft_connect, .tap_distance => erc(2),
    };
    assert(i.inputs_max >= i.inputs_min);
    return i;
}

pub fn opByName(name: []const u8) ?Op {
    return std.meta.stringToEnum(Op, name);
}

/// How an option's value is held and written.
pub const ValueType = enum {
    /// µm + dbu; JSON: a decimal string, `"0.14"` or `"0.2+1dbu"`.
    length,
    /// µm²; JSON: a decimal string.
    area,
    /// JSON: a number.
    int,
    /// JSON: true or false.
    flag,
    /// A word or a layer name; JSON: a string.
    name,
};

/// Option keys, in the order a node's options are kept and written.
pub const Key = enum(u8) {
    value,
    layer,
    datatype,
    what,
    dx,
    dy,
    corner,
    cmp,
    metric,
    angled,
    touching_ok,
    touching_illegal,
    surround_ok,
    corner_ok,
    absence_ok,
    absence_illegal,
    directional,
    bend_ok,
    bend_illegal,
    exact_width,
    overhang,
    exact,
    horizon,
    wide_width,
    ok_types,
    corner_types,
    corner_distance,
    four_way,
    plane,
    border,
    size,
    spacing,
    grid_x,
    grid_y,
    centered,
    /// A third shape between the two measured edges hides the pair.
    shielded,
    /// Two shapes meeting at one point: `measured` (a violation) or `ignored`.
    corner_touch,
    /// The tip of an acute corner, where two edges meet: `measured` or `ignored`.
    acute,
    /// An inner edge flush with the outer one (enclosure 0): `flagged` or `ignored`.
    zero_enclosure,
    /// An inner shape sticking out of or lying outside the outer: `flagged` or `ignored`.
    outside,
    /// One-layer spacing between edges of one polygon (`intra`), of
    /// different polygons (`inter`) or `both`.
    scope,
    /// A selector's complement: the polygons it does not select.
    negate,
    /// `merge`: how many polygons must overlap for a point to be kept.
    min_count,
    /// Checks: edges meeting at this angle (degrees) or more are not measured against each
    /// other (KLayout's default is 90).
    angle_limit,
    /// Checks: the whole edge is marked, not only the part that breaks the rule.
    whole_edges,
    /// Checks: violation patterns on a rectangle that are waived, space-separated
    /// (`one_side`, `two_sides`, `two_connected_sides`, `two_opposite_sides`, `three_sides`).
    rect_filter,
    /// Checks: only edge pairs whose projected run length is at least this.
    min_projection,
    /// Checks: only edge pairs whose projected run length is less than this.
    max_projection,
    /// Inputs: cell-name globs applied in order, space-separated: `-pat` leaves those
    /// cells' shapes out, `+pat` takes them back.
    cells,
    /// `opaque`: the language its source is written in (a dialect name: `klayout`, `netgen`).
    language,
    /// With `wide_width`: the rule applies only up to this width, inclusive (LEF `RANGE`).
    wide_width_max,
    /// Spacing: only from an end-of-line edge shorter than this (LEF `ENDOFLINE`).
    eol_width,
    /// With `eol_width`: how far past the line end the spacing applies.
    eol_within,
    /// Spacing: only between shapes of one net.
    same_net,
    /// ERC: `power`, `ground` or `signal`.
    net_kind,
    /// ERC: the device (SPICE model) the check is about; absent: all.
    device,
    /// ERC: a top-level pin of the cell counts as a port (a driver or a connection).
    ports,
    /// ERC: a label on a pin purpose counts as a driver.
    pin_labels,
    /// Selectors: how many polygons of the second input a polygon of the first must meet,
    /// `min..max` inclusive (`2..2` exactly two) or `min..` with no upper bound.
    count,
    /// `extended`: how far the area goes into the polygon the edge came from, away from it, and
    /// past the edge's start and end.
    inward,
    outward,
    at_start,
    at_end,
    /// `antenna`: the layer of diodes whose area raises a net's allowed ratio, and by how much per
    /// um2 of diode.
    diode,
    diode_credit,
    /// `density`: the side and the step of the windows.
    window,
    step,
    /// `grow_min`, `bridge`: the grid the result's box sides are moved out to; unset: none.
    grid,
    /// `grow_min`, `bridge`: the unit of the integer arithmetic (Magic's layout grid).
    unit,
    /// `opaque`: the file its source text came from (where the reader was reading).
    file,
    /// `opaque`: the one-based line its source text starts at.
    line,
};

/// One kind of LVS compare setting (PLAN 4.3). `ir.Compare.args` per kind is listed.
pub const CompareKind = enum {
    /// Pins of `class` that may be swapped: args are the pins.
    permute,
    /// A property compared within a tolerance: args `property`, the relative tolerance (a
    /// fraction), and optionally an absolute one in the property's unit (absent: 0); both add.
    tolerance,
    /// Parallel devices of `class` merged: args `enable`/`disable`, or `property`, `rule`
    /// (`add`, `par`, `critical`) for how that property combines.
    parallel,
    /// Series devices of `class` merged: args as for `parallel`.
    series,
    /// Properties of `class` not compared: args are the properties.
    delete_property,
    /// The device classes or cells `class` and args[0] are the same.
    equate_classes,
    /// The pins of `class` and of args[0] are matched by name.
    equate_pins,
    /// Instances of `class` are left out of the comparison.
    ignore_class,
    /// `class` is a black box: compared by its pins only, not its contents.
    blackbox,
    /// How deep the matcher may branch on ambiguous nets: args[0], a whole number.
    max_depth,
    /// Circuits with no counterpart in the other netlist are flattened into their parents.
    @"align",
    /// Circuit `class` is flattened into its parents before comparing.
    flatten,
    /// Resistors whose `R` is above args[0] ohms are left out, as opens.
    max_resistance,
    /// Capacitors whose `C` is below args[0] farads are left out, as opens.
    min_capacitance,
    /// Netlist `circuit` is rewritten before comparing by the steps in args, in order:
    /// `simplify`, `make_top_level_pins`, `combine_devices`, `purge`, `purge_nets`.
    prepare,
    /// In circuit `class`, net args[0] of the layout and args[1] of the reference are one net.
    equate_nets,
    /// Top-level pins missing from the layout or named differently fail the comparison.
    require_pins,
    /// Properties of `class` compared although they are not by default: args are the properties.
    enable_property,
};

/// A device class of the LVS vocabulary (PLAN 4.3); KLayout's built-in classes are the
/// reference. `deviceTerminals` and `deviceParams` give each one's terminals and parameters.
pub const DeviceClass = enum { mos3, mos4, res, res3, cap, cap3, diode, bjt3, bjt4 };

/// The terminals of `c`, in the order a netlist line lists them.
pub fn deviceTerminals(c: DeviceClass) []const []const u8 {
    return switch (c) {
        .mos3 => &.{ "S", "G", "D" },
        .mos4 => &.{ "S", "G", "D", "B" },
        .res, .cap => &.{ "A", "B" },
        .res3, .cap3 => &.{ "A", "B", "W" },
        .diode => &.{ "A", "C" },
        .bjt3 => &.{ "C", "B", "E" },
        .bjt4 => &.{ "C", "B", "E", "S" },
    };
}

/// The parameters of `c`. A mos device may also have `NF` when the deck counts fingers.
pub fn deviceParams(c: DeviceClass) []const []const u8 {
    return switch (c) {
        .mos3, .mos4 => &.{ "W", "L", "AS", "AD", "PS", "PD" },
        .res, .res3 => &.{ "R", "W", "L", "A", "P" },
        .cap, .cap3 => &.{ "C", "A", "P" },
        .diode => &.{ "A", "P" },
        .bjt3, .bjt4 => &.{ "AE", "PE", "AB", "PB", "AC", "PC", "NE" },
    };
}

/// What a device parameter measures. A parameter's text is `<measure>` or `<measure> *
/// <decimal>`, the constant exact (`R` = `squares * 120`: sheet resistance × squares).
pub const Measure = enum {
    /// The gate's edge length along S or D (KLayout's `W`).
    gate_width,
    /// The gate's extent from S to D.
    gate_length,
    source_area,
    drain_area,
    source_perimeter,
    drain_perimeter,
    /// Gates merged into the device.
    fingers,
    /// A resistor's length over its width.
    squares,
    /// Of the seed region: its length (along the current), width, area and perimeter.
    length,
    width,
    area,
    perimeter,
    emitter_area,
    emitter_perimeter,
    base_area,
    base_perimeter,
    collector_area,
    collector_perimeter,
    /// Emitters merged into the device.
    emitter_count,
};

/// How two regions, a region and a net, or nets of a name are joined (PLAN 4.3); see
/// `ir.Connect` for what `a`, `b` and `via` hold per kind.
pub const ConnectKind = enum {
    /// Touching shapes of `a` and `b` (through `via` when set) are one net.
    hard,
    /// `a` (upper, low-ohmic) joins `b` (lower, high-ohmic), and a net joined only through
    /// `b` is an error to report.
    soft,
    /// Every shape of region `a` is on the global net named `b`.
    global,
    /// Texts of layer `b` name the nets of region `a`.
    label,
    /// Pieces of a net named by the pattern `a` are one net, in cells matching the pattern
    /// `b` (`*`: every cell), though not joined in the layout.
    implicit,
    /// Nets named by the pattern `a` are supply nets of the kind `b`, `power` or `ground`.
    supply,
};

/// The type of `key`'s value on a node of `op`.
pub fn keyType(op: Op, key: Key) ValueType {
    const t: ValueType = switch (key) {
        .value => info(op).value,
        .layer, .datatype => .int,
        .what, .corner, .cmp, .metric, .angled, .corner_ok, .ok_types, .corner_types => .name,
        .plane => .name,
        .dx, .dy, .horizon, .wide_width, .corner_distance, .border, .size, .spacing => .length,
        .grid_x, .grid_y => .length,
        .touching_ok, .touching_illegal, .surround_ok, .absence_ok, .absence_illegal => .flag,
        .directional, .bend_ok, .bend_illegal, .exact_width, .overhang, .exact => .flag,
        .four_way, .centered => .flag,
        .shielded, .negate => .flag,
        .corner_touch, .acute, .zero_enclosure, .outside, .scope => .name,
        .min_count, .angle_limit => .int,
        .whole_edges => .flag,
        .rect_filter, .cells, .language => .name,
        .min_projection, .max_projection => .length,
        .wide_width_max, .eol_width, .eol_within => .length,
        .grid, .unit, .inward, .outward, .at_start, .at_end => .length,
        .window, .step => .length,
        .diode => .name,
        .diode_credit => .int,
        .same_net, .ports, .pin_labels => .flag,
        .net_kind, .device => .name,
        .count, .file => .name,
        .line => .int,
    };
    assert(key != .value or t == info(op).value);
    return t;
}

/// The option keys a node of `op` must carry; a writer may unwrap these without a check.
/// Every other key is optional (see `allowed`) and a writer must say what it does when unset.
pub fn required(op: Op) []const Key {
    return switch (op) {
        .ref, .named, .unsupported, .predicate => &.{.what},
        .@"opaque" => &.{ .what, .language },
        .gds => &.{ .layer, .datatype },
        .gds_any => &.{.layer},
        .squares_grid => &.{ .border, .size, .spacing },
        .grow_min => &.{ .value, .unit },
        .bridge => &.{ .value, .spacing, .unit },
        .width, .space, .enclose, .extend, .area, .angle, .max_width, .edge_rule => &.{.value},
        .tap_distance, .antenna => &.{.value},
        .named_value, .open, .close, .snap, .to_region, .with_area => &.{.value},
        .with_holes, .with_angle, .edge_filter => &.{ .value, .cmp },
        .density => &.{ .value, .cmp, .window, .step },
        else => &.{},
    };
}

/// The option keys a node of `op` may carry, the required ones first. A key outside this list
/// is a malformed node, whoever made it: a reader, the rules JSON or the Python builder.
pub fn allowed(op: Op) []const Key {
    return switch (op) {
        inline else => |o| blk: {
            const all = comptime join(required(o), optional(o));
            break :blk &all;
        },
    };
}

/// Whether a node of `op` may carry `key`.
pub fn allows(op: Op, key: Key) bool {
    return std.mem.indexOfScalar(Key, allowed(op), key) != null;
}

/// One way a node breaks its op's contract.
pub const Problem = union(enum) {
    /// A required key is absent.
    missing: Key,
    /// A key the op does not allow is present.
    forbidden: Key,
};

/// The first way the options `opts` (any slice of structs with a `key: Key` field) break
/// `op`'s contract, or null. Missing keys are found before forbidden ones.
pub fn problem(op: Op, opts: anytype) ?Problem {
    for (required(op)) |k| {
        const found = for (opts) |o| {
            if (o.key == k) break true;
        } else false;
        if (!found) return .{ .missing = k };
    }
    for (opts) |o| if (!allows(op, o.key)) return .{ .forbidden = o.key };
    return null;
}

pub fn keyByName(name: []const u8) ?Key {
    return std.meta.stringToEnum(Key, name);
}

/// The words a `name` option of `key` may hold (PLAN 4.2); empty when it
/// holds any name (a layer, a type list, a plane).
pub fn words(key: Key) []const []const u8 {
    return switch (key) {
        .corner => &.{ "square", "octagon", "round", "acute_kept" },
        .cmp => &.{ "lt", "le", "gt", "ge", "eq", "ne" },
        .metric => &.{ "euclidean", "square", "projection" },
        .angled => &.{ "normal", "axis" },
        .corner_touch, .acute => &.{ "measured", "ignored" },
        .zero_enclosure, .outside => &.{ "flagged", "ignored" },
        .scope => &.{ "intra", "inter", "both" },
        .net_kind => &.{ "power", "ground", "signal" },
        else => &.{},
    };
}

/// ERC checks of PLAN 4.4 that a later phase (7b) reads and writes: a reader that meets one
/// makes an `unsupported` row naming that phase.
pub const erc_later = [_][]const u8{};

/// What a net class says of a net (`ir.NetClass`).
pub const NetKind = enum { power, ground, signal };

/// What a rule belongs to (README "STAGES").
pub const Stage = enum { drc, lvs, erc, pex, antenna, density };

pub const Severity = enum { info, warning, @"error" };

/// Why a report row exists. Tools switch on this, never on the message.
pub const Code = enum {
    /// The reader met something it does not know: an error, with the line.
    unknown_construct,
    /// Understood, but with no canonical form: an error.
    unsupported,
    /// Read, but the canonical form is not exactly what the source says.
    approximated,
    /// A known construct that a later phase reads; not lowered yet.
    deferred,
    /// The reader filled in something the source does not say.
    assumed,
    /// A whole section with no verification meaning, skipped.
    skipped,
    /// A rule the source implies without stating it (Magic contact cuts).
    implied,
    /// Written so the target flags everything the source flags, and perhaps more: a warning.
    conservative,
    /// Written so the target may miss what the source flags: an error.
    permissive,
    /// The rules themselves are malformed (a required option is missing): an error.
    invalid,
};

// ---- private ----

fn erc(inputs: u8) OpInfo {
    return .{ .inputs_min = inputs, .inputs_max = inputs, .check = true };
}

fn check(min: u8, max: u8, value: ValueType) OpInfo {
    assert(min >= 1);
    assert(max >= min);
    return .{ .inputs_min = min, .inputs_max = max, .value = value, .check = true };
}

/// What a two-edge check measures and how (PLAN 4.2 check options, KLayout's check methods).
const measure_keys = [_]Key{
    .metric,         .angled,      .cmp,         .shielded,    .corner_touch,
    .acute,          .angle_limit, .whole_edges, .rect_filter, .min_projection,
    .max_projection,
};

/// Magic's rule flags, which its `spacing`, `surround`, `extend` and `maxwidth` rules take.
const flag_keys = [_]Key{
    .touching_ok,     .touching_illegal, .surround_ok, .corner_ok,    .absence_ok,
    .absence_illegal, .directional,      .bend_ok,     .bend_illegal, .exact_width,
};

const erc_keys = [_]Key{ .value, .net_kind, .device, .ports, .pin_labels };

/// The keys `op` may carry beyond `required(op)`.
fn optional(comptime op: Op) []const Key {
    const keys: []const Key = switch (op) {
        .gds, .gds_any => &.{.cells},
        .size => &.{ .dx, .dy, .corner },
        .with_area => &.{.cmp},
        .squares_grid => &.{ .grid_x, .grid_y, .centered },
        .merge => &.{.min_count},
        .grow_min, .bridge => &.{.grid},
        .antenna => &.{ .diode, .diode_credit },
        .extended => &.{ .inward, .outward, .at_start, .at_end },
        .interacting, .inside, .outside, .covering => &.{ .negate, .count },
        .rectangles, .squares => &.{.negate},
        .width => &measure_keys,
        .space => &(measure_keys ++ flag_keys ++ [_]Key{
            .scope,     .wide_width, .wide_width_max,
            .eol_width, .eol_within, .same_net,
        }),
        .enclose => &(measure_keys ++ flag_keys ++ [_]Key{ .zero_enclosure, .outside }),
        .extend => &(measure_keys ++ flag_keys ++ [_]Key{.overhang}),
        .max_width => &(measure_keys ++ flag_keys),
        .angle => &measure_keys,
        .overlap => &(measure_keys ++ [_]Key{ .value, .exact }),
        .area => &(measure_keys ++ [_]Key{.horizon}),
        .rect_only => &(measure_keys ++ [_]Key{.value}),
        .off_grid => &(measure_keys ++ [_]Key{ .value, .grid_x, .grid_y }),
        .edge_rule => &(measure_keys ++ [_]Key{
            .overhang,        .ok_types, .corner_types,
            .corner_distance, .four_way, .plane,
        }),
        .@"opaque" => &.{ .file, .line, .cells, .dx, .dy },
        .label_short, .label_open, .label_off_shape, .floating_gate, .domain_crossing => &erc_keys,
        .bulk, .path_to, .supply_short, .overvoltage, .esd_path => &erc_keys,
        .floating, .floating_well, .well_tie, .soft_connect => &erc_keys,
        else => &.{},
    };
    comptime assert(keys.len < 64);
    return keys;
}

fn join(comptime a: []const Key, comptime b: []const Key) [a.len + b.len]Key {
    var out: [a.len + b.len]Key = undefined;
    @memcpy(out[0..a.len], a);
    @memcpy(out[a.len..], b);
    return out;
}

test "the contract: required keys are allowed, none repeat, the value key fits the op" {
    for (std.enums.values(Op)) |op| {
        const all = allowed(op);
        for (required(op)) |k| try std.testing.expect(allows(op, k));
        for (all, 0..) |k, i| {
            try std.testing.expect(std.mem.indexOfScalar(Key, all[i + 1 ..], k) == null);
        }
        for (info(op).positional) |k| {
            try std.testing.expect(std.mem.indexOfScalar(Key, required(op), k) != null);
        }
    }
    const none = [_]struct { key: Key }{};
    const missing: ?Problem = .{ .missing = .layer };
    try std.testing.expectEqual(missing, problem(.gds, none));
    const dx = [_]struct { key: Key }{.{ .key = .dx }};
    const forbidden: ?Problem = .{ .forbidden = .dx };
    try std.testing.expectEqual(forbidden, problem(.holes, dx));
    try std.testing.expectEqual(@as(?Problem, null), problem(.size, dx));
    try std.testing.expect(allows(.interacting, .count) and !allows(.merge, .count));
}

test "every op and key has a name that maps back" {
    for (std.enums.values(Op)) |op| {
        try std.testing.expectEqual(op, opByName(@tagName(op)).?);
        const i = info(op);
        try std.testing.expect(i.inputs_max >= i.inputs_min);
    }
    for (std.enums.values(Key)) |k| try std.testing.expectEqual(k, keyByName(@tagName(k)).?);
    try std.testing.expectEqual(ValueType.area, keyType(.area, .value));
    try std.testing.expectEqual(ValueType.length, keyType(.width, .value));
    try std.testing.expect(info(.space).check);
    try std.testing.expect(!info(.@"or").check);
}
