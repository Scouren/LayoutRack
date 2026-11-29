//! Exact numbers: decimal text → `Decimal` (an integer coefficient times a
//! power of ten) → decimal text, and `Length` (µm plus a database-unit term).
//! Nothing here is a float, so `0.14` stays the digits 14 and the exponent -2.
//!
//! Cites: docs/dev/PLAN.md section 3 (numbers are exact; a length is
//! `µm + dbu`). Ported in spirit from SpiceRack `src/reader/numbers.zig`
//! (`parseNumber`), without its scale suffixes.
//!
//! Contents:
//! - `pub const exp_max = 60`
//! - `pub const Decimal = struct`: `zero`, `fromInt`, `parse`, `mul`, `divInt`,
//!   `shift`, `negate`, `eql`, `toInt`, `isZero`, `format`
//! - `pub const Length = struct`: `parse`, `eql`, `plain`, `format`

const std = @import("std");
const assert = std.debug.assert;

/// The largest power of ten, either way, a `Decimal` holds.
pub const exp_max = 60;

/// `coef × 10^exp`, normalised: `coef` is not a multiple of ten unless it is
/// zero, and zero has `exp == 0`. So two equal values have equal fields.
pub const Decimal = struct {
    coef: i64,
    exp: i16,

    pub const zero: Decimal = .{ .coef = 0, .exp = 0 };

    pub fn fromInt(i: i64) Decimal {
        return norm(i, 0);
    }

    /// `[+-]digits[.digits][(e|E)[+-]digits]`, the whole of `text`; null when
    /// it is not that, needs more than 18 digits, or its exponent passes
    /// `exp_max`.
    pub fn parse(text: []const u8) ?Decimal {
        var i: usize = 0;
        const negative = i < text.len and text[i] == '-';
        if (i < text.len and (text[i] == '-' or text[i] == '+')) i += 1;
        var coef: i64 = 0;
        var exp: i32 = 0;
        var digits: u32 = 0;
        var point = false;
        while (i < text.len) : (i += 1) {
            const ch = text[i];
            if (ch == '.' and !point) {
                point = true;
                continue;
            }
            if (!std.ascii.isDigit(ch)) break;
            digits += 1;
            if (digits > 18) return null;
            coef = coef * 10 + (ch - '0');
            if (point) exp -= 1;
        }
        if (digits == 0) return null;
        if (i < text.len and (text[i] == 'e' or text[i] == 'E')) {
            const e = std.fmt.parseInt(i32, text[i + 1 ..], 10) catch return null;
            exp += e;
            i = text.len;
        }
        if (i != text.len) return null;
        if (exp > exp_max or exp < -exp_max) return null;
        assert(digits <= 18);
        return norm(if (negative) -coef else coef, @intCast(exp));
    }

    /// `a × b`, or null when the coefficient overflows.
    pub fn mul(a: Decimal, b: Decimal) ?Decimal {
        const p = @mulWithOverflow(a.coef, b.coef);
        if (p[1] != 0) return null;
        const e = @as(i32, a.exp) + b.exp;
        if (e > exp_max or e < -exp_max) return null;
        return norm(p[0], @intCast(e));
    }

    /// `a / n` when it has a finite decimal expansion of at most 18 digits;
    /// null otherwise. Asserts that `n > 0`.
    pub fn divInt(a: Decimal, n: i64) ?Decimal {
        assert(n > 0);
        var coef: i64 = a.coef;
        var exp: i32 = a.exp;
        var k: u32 = 0;
        while (k <= 18) : (k += 1) {
            if (@rem(coef, n) == 0) {
                if (exp < -exp_max) return null;
                return norm(@divExact(coef, n), @intCast(exp));
            }
            const p = @mulWithOverflow(coef, 10);
            if (p[1] != 0) return null;
            coef = p[0];
            exp -= 1;
        }
        return null;
    }

    /// `a × 10^e`. Asserts that the result stays within `exp_max`.
    pub fn shift(a: Decimal, e: i16) Decimal {
        if (a.coef == 0) return a;
        const r = @as(i32, a.exp) + e;
        assert(r <= exp_max);
        assert(r >= -exp_max);
        return .{ .coef = a.coef, .exp = @intCast(r) };
    }

    pub fn negate(a: Decimal) Decimal {
        return .{ .coef = -a.coef, .exp = a.exp };
    }

    pub fn eql(a: Decimal, b: Decimal) bool {
        return a.coef == b.coef and a.exp == b.exp;
    }

    pub fn isZero(a: Decimal) bool {
        return a.coef == 0;
    }

    /// The value as an integer when it is one and fits; null otherwise.
    pub fn toInt(a: Decimal) ?i64 {
        if (a.exp < 0) return null;
        var v = a.coef;
        var e: i16 = 0;
        while (e < a.exp) : (e += 1) {
            const p = @mulWithOverflow(v, 10);
            if (p[1] != 0) return null;
            v = p[0];
        }
        return v;
    }

    /// Positional notation, never an exponent: `0.14`, `140`, `-0.0005`.
    pub fn format(a: Decimal, w: *std.Io.Writer) std.Io.Writer.Error!void {
        assert(a.exp <= exp_max);
        assert(a.exp >= -exp_max);
        if (a.coef < 0) try w.writeByte('-');
        var buf: [20]u8 = undefined;
        var start: usize = buf.len;
        var v: u64 = @abs(a.coef);
        while (true) { // bound: a u64 has at most 20 digits
            start -= 1;
            buf[start] = '0' + @as(u8, @intCast(v % 10));
            v /= 10;
            if (v == 0) break;
        }
        const digits = buf[start..];
        if (a.exp >= 0) {
            try w.writeAll(digits);
            try w.splatByteAll('0', @intCast(a.exp));
            return;
        }
        const frac: usize = @intCast(-@as(i32, a.exp));
        if (frac >= digits.len) {
            try w.writeAll("0.");
            try w.splatByteAll('0', frac - digits.len);
            try w.writeAll(digits);
        } else {
            try w.writeAll(digits[0 .. digits.len - frac]);
            try w.writeByte('.');
            try w.writeAll(digits[digits.len - frac ..]);
        }
    }
};

/// A length: an exact number of µm plus an exact number of database units, which may be
/// fractional (`sized(-0.5 * (d - 1.dbu))` is half a dbu); a unit's size depends on the
/// layout checked, not on the deck.
pub const Length = struct {
    um: Decimal,
    dbu: Decimal = .zero,

    /// `0.14` or `0.2+1dbu`, `0.2-0.5dbu` (the form `format` writes); null otherwise.
    pub fn parse(text: []const u8) ?Length {
        if (!std.mem.endsWith(u8, text, "dbu")) return .{
            .um = Decimal.parse(text) orelse return null,
        };
        const sign = std.mem.lastIndexOfAny(u8, text, "+-") orelse return null;
        if (sign == 0) return null;
        const dbu = Decimal.parse(text[sign .. text.len - 3]) orelse return null;
        if (dbu.isZero()) return null;
        return .{ .um = Decimal.parse(text[0..sign]) orelse return null, .dbu = dbu };
    }

    pub fn eql(a: Length, b: Length) bool {
        return a.um.eql(b.um) and a.dbu.eql(b.dbu);
    }

    /// Whether the length has no database-unit term.
    pub fn plain(a: Length) bool {
        return a.dbu.isZero();
    }

    pub fn format(a: Length, w: *std.Io.Writer) std.Io.Writer.Error!void {
        try a.um.format(w);
        if (a.dbu.isZero()) return;
        if (a.dbu.coef > 0) try w.writeByte('+');
        try a.dbu.format(w);
        try w.writeAll("dbu");
    }
};

// ---- private ----

fn norm(coef: i64, exp: i16) Decimal {
    if (coef == 0) return Decimal.zero;
    var c = coef;
    var e = exp;
    while (@rem(c, 10) == 0) {
        c = @divExact(c, 10);
        e += 1;
    }
    assert(c != 0);
    return .{ .coef = c, .exp = e };
}

fn render(arena: std.mem.Allocator, v: anytype) ![]const u8 {
    return arena.print("{f}", .{v});
}

test "parse is exact and normalised" {
    const d = Decimal.parse("0.14").?;
    try std.testing.expectEqual(@as(i64, 14), d.coef);
    try std.testing.expectEqual(@as(i16, -2), d.exp);
    try std.testing.expect(Decimal.parse("0.140").?.eql(d));
    try std.testing.expect(Decimal.parse("14e-2").?.eql(d));
    try std.testing.expect(Decimal.parse("1E6").?.eql(.{ .coef = 1, .exp = 6 }));
    try std.testing.expect(Decimal.parse("-0.1").?.eql(.{ .coef = -1, .exp = -1 }));
    try std.testing.expect(Decimal.parse("0").?.eql(Decimal.zero));
    try std.testing.expect(Decimal.parse("140.").?.eql(.{ .coef = 14, .exp = 1 }));
    try std.testing.expectEqual(@as(?Decimal, null), Decimal.parse("abc"));
    try std.testing.expectEqual(@as(?Decimal, null), Decimal.parse("1.2.3"));
    try std.testing.expectEqual(@as(?Decimal, null), Decimal.parse(""));
    try std.testing.expectEqual(@as(?Decimal, null), Decimal.parse("1e999"));
    try std.testing.expectEqual(@as(?Decimal, null), Decimal.parse("1234567890123456789"));
}

test "scale: nm to µm and back, and exact division" {
    const nm = Decimal.parse("140").?;
    const um = nm.shift(-3);
    try std.testing.expect(um.eql(Decimal.parse("0.14").?));
    try std.testing.expectEqual(@as(?i64, 140), um.shift(3).toInt());
    try std.testing.expectEqual(@as(?i64, null), Decimal.parse("0.5").?.toInt());
    try std.testing.expect(Decimal.fromInt(10).divInt(4).?.eql(Decimal.parse("2.5").?));
    try std.testing.expectEqual(@as(?Decimal, null), Decimal.fromInt(1).divInt(3));
    const area = Decimal.parse("70110").?.mul(Decimal.parse("1e-6").?).?;
    try std.testing.expect(area.eql(Decimal.parse("0.07011").?));
}

test "format is positional and round-trips" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const cases = [_][]const u8{ "0.14", "140", "-0.0005", "0", "1000000", "2.5", "12.345" };
    for (cases) |c| {
        const s = try render(arena, Decimal.parse(c).?);
        try std.testing.expectEqualStrings(c, s);
        try std.testing.expect(Decimal.parse(s).?.eql(Decimal.parse(c).?));
    }
    const l: Length = .{ .um = Decimal.parse("0.2").?, .dbu = Decimal.fromInt(1) };
    try std.testing.expectEqualStrings("0.2+1dbu", try render(arena, l));
    try std.testing.expect(Length.parse("0.2+1dbu").?.eql(l));
    try std.testing.expect(Length.parse("0.14").?.eql(.{ .um = Decimal.parse("0.14").? }));
    try std.testing.expectEqualStrings(
        "0.2-3dbu",
        try render(arena, Length{ .um = l.um, .dbu = Decimal.fromInt(-3) }),
    );
    const half: Length = .{ .um = Decimal.zero, .dbu = Decimal.parse("-0.5").? };
    try std.testing.expectEqualStrings("0-0.5dbu", try render(arena, half));
    try std.testing.expect(Length.parse("0-0.5dbu").?.eql(half));
    try std.testing.expect(Length.parse("0.2+0dbu") == null);
}
