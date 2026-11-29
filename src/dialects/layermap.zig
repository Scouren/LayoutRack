//! Canonical drawn layers → a layer map: a KLayout layer-properties file
//! (`.lyp`, XML: one `<properties>` per layer with its `<name>` and
//! `<source>layer/datatype@1</source>`) or a plain GDS map (`name layer
//! datatype` per line). A drawn layer is one whose expression is a `gds`
//! pair; a derived layer is not drawn and is left out (one info row), and a
//! layer with no GDS number (`named`, `gds_any`) is an `unsupported` row.
//!
//! Cites: KLayout's layer-properties file format (what `LayoutView.load_layer_props`
//! reads; checked in python/test_sources.py with KLayout 0.30); docs/dev/PLAN.md 1
//! (the `layermap` writer).
//!
//! Contents:
//! - `pub const Format = enum`
//! - `pub fn write(rules: *const ir.Rules, format: Format, w: *std.Io.Writer,
//!   report: *ir.Report) Error!void`
//! - `pub const Error`

const std = @import("std");
const ir = @import("../core/ir.zig");
const write_mod = @import("../write.zig");
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const assert = std.debug.assert;

pub const Format = enum { lyp, map };

pub const Error = Allocator.Error || Writer.Error;

/// The drawn layers of `rules` in `format` on `w`, in layer order.
pub fn write(rules: *const ir.Rules, format: Format, w: *Writer, report: *ir.Report) Error!void {
    const g = &rules.graph;
    const head = "<?xml version=\"1.0\" encoding=\"utf-8\"?>\n<layer-properties>\n";
    if (format == .lyp) try w.writeAll(head);
    var derived: usize = 0;
    var n: usize = 0;
    for (rules.layers.items) |l| {
        const name = g.str(l.name);
        switch (g.opOf(l.expr)) {
            .gds => {},
            .named, .gds_any => {
                try write_mod.unsupported(report, name, "named", "layermap", "a layer map needs " ++
                    "a GDS layer and datatype");
                continue;
            },
            else => {
                derived += 1;
                continue;
            },
        }
        const layer = g.opt(l.expr, .layer).?.int;
        const datatype = g.opt(l.expr, .datatype).?.int;
        switch (format) {
            .map => try w.print("{s} {d} {d}\n", .{ name, layer, datatype }),
            .lyp => try properties(w, name, layer, datatype, n),
        }
        n += 1;
    }
    if (format == .lyp) try w.writeAll("</layer-properties>\n");
    if (derived > 0) try write_mod.row(report, .info, .skipped, "", "{d} derived layers are not " ++
        "drawn: left out of the layer map", .{derived});
    assert(n + derived <= rules.layers.items.len);
}

// ---- private ----

/// Frame and fill colours, one per layer in turn.
const palette = [_][]const u8{
    "#ff0000", "#0000ff", "#008000", "#ff8000", "#8000ff", "#008080", "#c0c000", "#ff00ff",
    "#804000", "#0080ff", "#80ff00", "#ff0080",
};

fn properties(w: *Writer, name: []const u8, layer: i64, datatype: i64, i: usize) Writer.Error!void {
    const color = palette[i % palette.len];
    try w.print(
        \\ <properties>
        \\  <frame-color>{s}</frame-color>
        \\  <fill-color>{s}</fill-color>
        \\  <frame-brightness>0</frame-brightness>
        \\  <fill-brightness>0</fill-brightness>
        \\  <dither-pattern>I{d}</dither-pattern>
        \\  <valid>true</valid>
        \\  <visible>true</visible>
        \\  <transparent>false</transparent>
        \\  <width>1</width>
        \\  <marked>false</marked>
        \\  <animation>0</animation>
        \\  <name>
    , .{ color, color, 1 + i % 8 });
    try xml(w, name);
    try w.print("</name>\n  <source>{d}/{d}@1</source>\n </properties>\n", .{ layer, datatype });
}

/// `s` with `&`, `<`, `>` and `"` escaped.
fn xml(w: *Writer, s: []const u8) Writer.Error!void {
    for (s) |ch| switch (ch) {
        '&' => try w.writeAll("&amp;"),
        '<' => try w.writeAll("&lt;"),
        '>' => try w.writeAll("&gt;"),
        '"' => try w.writeAll("&quot;"),
        else => try w.writeByte(ch),
    };
}

test "drawn layers are written, derived ones counted, named ones reported" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var r: ir.Rules = .init(@import("../core/decimal.zig").Decimal.fromInt(1));
    const g = &r.graph;
    const met1 = try g.intern(arena, "met<1>");
    const gds = try g.node(arena, .gds, &.{}, &.{
        .{ .key = .layer, .value = .{ .int = 68 } },
        .{ .key = .datatype, .value = .{ .int = 20 } },
    });
    try r.layers.append(arena, .{ .name = met1, .expr = gds });
    const poly = try g.intern(arena, "poly");
    try r.layers.append(arena, .{ .name = poly, .expr = try g.node(arena, .named, &.{}, &.{
        .{ .key = .what, .value = .{ .name = poly } },
    }) });
    const wide = try g.node(arena, .size, &.{gds}, &.{});
    try r.layers.append(arena, .{ .name = try g.intern(arena, "wide"), .expr = wide });
    var report: ir.Report = .init(arena);
    var map: Writer.Allocating = .init(arena);
    try write(&r, .map, &map.writer, &report);
    try std.testing.expectEqualStrings("met<1> 68 20\n", map.written());
    var lyp: Writer.Allocating = .init(arena);
    try write(&r, .lyp, &lyp.writer, &report);
    try std.testing.expect(std.mem.indexOf(u8, lyp.written(), "<name>met&lt;1&gt;</name>") != null);
    try std.testing.expect(std.mem.indexOf(u8, lyp.written(), "<source>68/20@1</source>") != null);
    try std.testing.expectEqual(@as(usize, 4), report.entries.items.len);
}
