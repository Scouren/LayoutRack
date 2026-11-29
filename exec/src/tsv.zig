//! `Trace` → TSV text, one line per row, decision and error (the `lrtrace` output).
//! Cites: docs/dev/PLAN.md 3 (lengths are `decimal µm + integer dbu`); the measured
//! number rule is trace.zig's `decimal15`.
//!
//! Contents:
//! - `pub fn writeTsv(trace: *const Trace, w: *std.Io.Writer) std.Io.Writer.Error!void`

const std = @import("std");
const assert = std.debug.assert;
const Io = std.Io;
const trace_zig = @import("trace.zig");
const Trace = trace_zig.Trace;
const Arg = trace_zig.Arg;
const Decimal = trace_zig.Decimal;
const Length = trace_zig.Length;

/// Writes one line per row (`id line op recv args`), then one per decision (`?at ...`) and
/// one per error (`!at line kind - "message"`), tab-separated. A line in an included file
/// is written `path:line`.
pub fn writeTsv(trace: *const Trace, w: *Io.Writer) Io.Writer.Error!void {
    const rows = trace.rows.slice();
    assert(trace.files.items.len > 0);
    assert(trace.ops.items.len <= rows.len + trace.decisions.items.len);
    for (0..rows.len) |i| {
        const r = rows.get(i);
        try w.print("{d}\t", .{i});
        try writeLine(trace, w, r.file, r.line);
        try w.print("\t{s}\t", .{trace.str(trace.ops.items[r.op])});
        if (r.recv == .none) try w.writeByte('-') else try w.print("@{d}", .{@backingInt(r.recv)});
        try w.writeByte('\t');
        try writeArgs(trace, w, trace.args(r.args));
        try w.writeByte('\n');
    }
    for (trace.decisions.items) |d| {
        try w.print("?{d}\t", .{d.at});
        try writeLine(trace, w, d.file, d.line);
        try w.print("\t{s}\t-\t", .{trace.str(trace.ops.items[d.op])});
        try writeArgs(trace, w, trace.args(d.args));
        try w.writeByte('\n');
    }
    for (trace.errors.items) |e| {
        try w.print("!{d}\t", .{e.at});
        try writeLine(trace, w, e.file, e.line);
        try w.print("\t{t}\t-\t", .{e.kind});
        try writeJson(w, trace.str(e.msg));
        try w.writeByte('\n');
    }
}

// ---- private ----

fn writeLine(trace: *const Trace, w: *Io.Writer, file_index: u16, line: u32) Io.Writer.Error!void {
    if (file_index != 0) try w.print("{s}:", .{trace.str(trace.files.items[file_index])});
    try w.print("{d}", .{line});
}

fn writeArgs(trace: *const Trace, w: *Io.Writer, args: []const Arg) Io.Writer.Error!void {
    var i: usize = 0;
    while (i < args.len) {
        if (i != 0) try w.writeByte(' ');
        i = try writeArg(trace, w, args, i);
    }
    assert(i == args.len);
}

/// Writes the value at `args[i]` and its items; returns the index past them.
// tidy: allow(recursion) depth is at most ruby_host.c's DEPTH_MAX (8) list levels
fn writeArg(trace: *const Trace, w: *Io.Writer, args: []const Arg, i: usize) Io.Writer.Error!usize {
    assert(i < args.len);
    var next = i + 1;
    switch (args[i]) {
        .proxy => |id| try w.print("@{d}", .{id}),
        .int => |n| try w.print("{d}", .{n}),
        .float => |d| try writeDecimal(w, d, .float),
        .str => |s| try writeJson(w, trace.str(s)),
        .sym => |s| try w.print(":{s}", .{trace.str(s)}),
        .nil => try w.writeAll("nil"),
        .boolean => |v| try w.writeAll(if (v) "true" else "false"),
        .list, .hash => |n| {
            const hash = args[i] == .hash;
            try w.writeByte(if (hash) '{' else '[');
            for (0..if (hash) n * 2 else n) |k| {
                if (k != 0) try w.writeAll(if (hash and k % 2 == 1) "=>" else ",");
                next = try writeArg(trace, w, args, next);
            }
            try w.writeByte(if (hash) '}' else ']');
        },
        .range => |kind| {
            next = try writeArg(trace, w, args, next);
            try w.writeAll(if (kind == .exclusive) "..." else "..");
            next = try writeArg(trace, w, args, next);
        },
        .length => |len| try writeLength(w, len),
        .opaque_value => |s| try w.print("<{s}>", .{trace.str(s)}),
    }
    return next;
}

/// `<um:X>`, `<dbu:N>` or `<um:X+dbu:N>`.
fn writeLength(w: *Io.Writer, len: Length) Io.Writer.Error!void {
    const has_um = len.um.mant != 0 or len.dbu.mant == 0;
    try w.writeByte('<');
    if (has_um) {
        try w.writeAll("um:");
        try writeDecimal(w, len.um, .plain);
    }
    if (len.dbu.mant != 0) {
        try w.writeAll(if (has_um) "+dbu:" else "dbu:");
        try writeDecimal(w, len.dbu, .plain);
    }
    try w.writeByte('>');
}

/// `.float` always shows a fraction (`20.0`), so a float never reads as an integer.
fn writeDecimal(w: *Io.Writer, d: Decimal, style: enum { float, plain }) Io.Writer.Error!void {
    var buf: [24]u8 = undefined;
    const digits = std.fmt.bufPrint(&buf, "{d}", .{@abs(d.mant)}) catch |err| switch (err) {
        error.NoSpaceLeft => unreachable, // 19 digits at most
    };
    assert(digits.len > 0);
    if (d.mant < 0) try w.writeByte('-');
    if (d.exp >= 0) {
        try w.writeAll(digits);
        try w.splatByteAll('0', @intCast(d.exp));
        if (style == .float) try w.writeAll(".0");
        return;
    }
    const frac: usize = @intCast(-d.exp);
    if (digits.len > frac) {
        try w.print("{s}.{s}", .{ digits[0 .. digits.len - frac], digits[digits.len - frac ..] });
    } else {
        try w.writeAll("0.");
        try w.splatByteAll('0', frac - digits.len);
        try w.writeAll(digits);
    }
}

fn writeJson(w: *Io.Writer, s: []const u8) Io.Writer.Error!void {
    try w.writeByte('"');
    for (s) |ch| switch (ch) {
        '"' => try w.writeAll("\\\""),
        '\\' => try w.writeAll("\\\\"),
        '\n' => try w.writeAll("\\n"),
        '\t' => try w.writeAll("\\t"),
        '\r' => try w.writeAll("\\r"),
        0...8, 11, 12, 14...0x1f, 0x7f => try w.print("\\u{x:0>4}", .{ch}),
        else => try w.writeByte(ch),
    };
    try w.writeByte('"');
}

test "writeDecimal writes the plain decimal" {
    var buf: [64]u8 = undefined;
    var w: Io.Writer = .fixed(&buf);
    try writeDecimal(&w, .{ .mant = 175, .exp = -3 }, .float);
    try w.writeByte(' ');
    try writeDecimal(&w, .{ .mant = 1, .exp = 2 }, .float);
    try w.writeByte(' ');
    try writeDecimal(&w, .{ .mant = -1, .exp = -5 }, .float);
    try w.writeByte(' ');
    try writeLength(&w, .{ .um = .{ .mant = 2, .exp = -1 }, .dbu = .{ .mant = 1, .exp = 0 } });
    try w.writeByte(' ');
    try writeLength(&w, .{ .um = .{ .mant = 0, .exp = 0 }, .dbu = .{ .mant = 1, .exp = 0 } });
    try std.testing.expectEqualStrings("0.175 100.0 -0.00001 <um:0.2+dbu:1> <dbu:1>", w.buffered());
}
