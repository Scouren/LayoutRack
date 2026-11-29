//! The sectioned-records family: bytes → sections of line records, each a
//! list of tokens. A section opens with a line of one word at the top level
//! and closes with `end`; a line ending in `\` continues on the next; a line
//! whose first non-blank character is `#` is a comment; `"..."` is one
//! token. Which words open which sections is the dialect's business.
//!
//! Cites: Magic maintainer's guide "The Technology File" (line syntax);
//! docs/dev/PLAN.md 5.1 (syntax families).
//!
//! Contents:
//! - `pub const Token = struct`, `pub const Record = struct`, `pub const Section = struct`
//! - `pub const Doc = struct`
//! - `pub fn parse(arena: Allocator, source: []const u8, report: *Report) Allocator.Error!Doc`

const std = @import("std");
const ir = @import("../core/ir.zig");
const Allocator = std.mem.Allocator;
const assert = std.debug.assert;

pub const Token = struct {
    text: []const u8,
    quoted: bool = false,
    /// A quoted token whose closing quote is missing: it runs to the end of
    /// the line.
    unterminated: bool = false,
};

/// One logical line. `line` is its first physical line, from 1.
pub const Record = struct { line: u32, tokens: []const Token };

/// A section's records lie between its opening line and its `end`.
pub const Section = struct { name: []const u8, line: u32, records: []const Record };

pub const Doc = struct { sections: []const Section };

/// Splits `source` into sections. A top-level line that does not open a
/// section, and a section with no `end`, are `unknown_construct` errors.
pub fn parse(arena: Allocator, source: []const u8, report: *ir.Report) Allocator.Error!Doc {
    var sections: std.ArrayList(Section) = .empty;
    var records: std.ArrayList(Record) = .empty;
    var open: ?Section = null;
    var lines = Lines{ .source = source };
    while (try lines.next(arena)) |logical| {
        const tokens = try tokenize(arena, logical.text);
        if (tokens.len == 0) continue;
        const rec: Record = .{ .line = logical.line, .tokens = tokens };
        const single = tokens.len == 1 and !tokens[0].quoted;
        if (open) |*s| {
            if (single and std.mem.eql(u8, tokens[0].text, "end")) {
                s.records = try records.toOwnedSlice(arena);
                try sections.append(arena, s.*);
                open = null;
            } else try records.append(arena, rec);
        } else if (single and !std.mem.eql(u8, tokens[0].text, "end")) {
            open = .{ .name = tokens[0].text, .line = rec.line, .records = &.{} };
        } else {
            try report.add(
                .@"error",
                .unknown_construct,
                rec.line,
                "'{s}' outside any section",
                .{tokens[0].text},
            );
        }
    }
    if (open) |s| {
        try report.add(
            .@"error",
            .unknown_construct,
            s.line,
            "section '{s}' has no 'end'",
            .{s.name},
        );
        try sections.append(arena, .{ .name = s.name, .line = s.line, .records = records.items });
    }
    assert(open == null or sections.items.len > 0);
    return .{ .sections = sections.items };
}

// ---- private ----

const Logical = struct { line: u32, text: []const u8 };

/// Physical lines joined into logical ones; comments and blank lines dropped.
const Lines = struct {
    source: []const u8,
    pos: usize = 0,
    line: u32 = 0,

    fn next(l: *Lines, arena: Allocator) Allocator.Error!?Logical {
        while (l.pos < l.source.len) {
            assert(l.line < std.math.maxInt(u32));
            const first = l.line + 1;
            var text = l.physical();
            if (isComment(text)) continue;
            if (!continues(text)) return .{ .line = first, .text = text };
            var joined: std.ArrayList(u8) = .empty;
            while (continues(text)) {
                try joined.appendSlice(
                    arena,
                    text[0 .. std.mem.trimEnd(u8, text, " \t\r").len - 1],
                );
                try joined.append(arena, ' ');
                if (l.pos >= l.source.len) break;
                text = l.physical();
            }
            if (!continues(text)) try joined.appendSlice(arena, text);
            return .{ .line = first, .text = joined.items };
        }
        return null;
    }

    fn physical(l: *Lines) []const u8 {
        assert(l.pos < l.source.len);
        const end = std.mem.indexOfScalarPos(u8, l.source, l.pos, '\n') orelse l.source.len;
        const text = l.source[l.pos..end];
        l.pos = @min(end + 1, l.source.len);
        l.line += 1;
        return std.mem.trimEnd(u8, text, "\r");
    }
};

fn isComment(text: []const u8) bool {
    const t = std.mem.trimStart(u8, text, " \t");
    return t.len > 0 and t[0] == '#';
}

fn continues(text: []const u8) bool {
    const t = std.mem.trimEnd(u8, text, " \t\r");
    return t.len > 0 and t[t.len - 1] == '\\';
}

fn tokenize(arena: Allocator, text: []const u8) Allocator.Error![]const Token {
    var out: std.ArrayList(Token) = .empty;
    var i: usize = 0;
    while (i < text.len) {
        if (text[i] == ' ' or text[i] == '\t') {
            i += 1;
            continue;
        }
        if (text[i] == '"') {
            const close = std.mem.indexOfScalarPos(u8, text, i + 1, '"');
            const end = close orelse text.len;
            const body = std.mem.trimEnd(u8, text[i + 1 .. end], " \t");
            try out.append(arena, .{ .text = body, .quoted = true, .unterminated = close == null });
            i = if (close) |c| c + 1 else text.len;
            continue;
        }
        const start = i;
        while (i < text.len and text[i] != ' ' and text[i] != '\t') i += 1;
        try out.append(arena, .{ .text = text[start..i] });
    }
    assert(i >= text.len);
    return out.items;
}

test "sections, continuations, comments, quoted messages" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var report: ir.Report = .init(arena);
    const src = "# header\ntech\n  format 35\nend\ndrc\n # a comment\n width *m1,rm1 \\\n" ++
        "\t140 \"Metal1 width < %d (met1.1)\"\n" ++
        " rect_only x \"open quote (capm.7)\nend\nstray words\n";
    const doc = try parse(arena, src, &report);
    try std.testing.expectEqual(@as(usize, 2), doc.sections.len);
    try std.testing.expectEqualStrings("drc", doc.sections[1].name);
    try std.testing.expectEqual(@as(u32, 5), doc.sections[1].line);
    const w = doc.sections[1].records[0];
    try std.testing.expectEqual(@as(u32, 7), w.line);
    try std.testing.expectEqual(@as(usize, 4), w.tokens.len);
    try std.testing.expectEqualStrings("140", w.tokens[2].text);
    try std.testing.expect(w.tokens[3].quoted);
    try std.testing.expectEqualStrings("Metal1 width < %d (met1.1)", w.tokens[3].text);
    const r = doc.sections[1].records[1];
    try std.testing.expect(r.tokens[2].unterminated);
    try std.testing.expectEqualStrings("open quote (capm.7)", r.tokens[2].text);
    try std.testing.expectEqual(@as(usize, 1), report.entries.items.len);
    try std.testing.expectEqual(@as(u32, 11), report.entries.items[0].line);
}

test "a section left open is reported at its line" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var report: ir.Report = .init(arena);
    const doc = try parse(arena, "planes\n  well,w\n", &report);
    try std.testing.expectEqual(@as(usize, 1), doc.sections.len);
    try std.testing.expectEqual(@as(usize, 1), doc.sections[0].records.len);
    try std.testing.expectEqual(@as(u32, 1), report.entries.items[0].line);
}
