//! The keyword-statement family: bytes → tokens → statements. No dialect's
//! words are known here; the dialect passes a keyword matcher to `split`.
//!
//! Lexing: `//` comments to the end of the line, `/* */` comments across
//! lines, `"..."` and `'...'` strings (one line), `@` messages (the rest of
//! the line, one token), numbers, words (letters, digits, `_`, `.`, `$`)
//! and symbols (`==` `<=` `>=` `!=` `&&` `||` `::` and single characters).
//!
//! Preprocessing, line by line before lexing: `#DEFINE name [value]`,
//! `#UNDEFINE name`, `#IFDEF name [value]`, `#IFNDEF name [value]`, `#ELSE`,
//! `#ENDIF` (case-insensitive, live even inside a `/* */` comment), and
//! `INCLUDE path` alone on a line, read through the caller's `Resolver`.
//! Conditionals are not evaluated: each token carries the guard it was read
//! under, so the dialect can keep both branches as switch conditions.
//!
//! Statements (`split`): a statement runs over lines until a second primary
//! keyword outside `()` and `[]`. When that keyword shares a line with the
//! statement, the split is at the keyword; otherwise at the start of its
//! line. A line starting `word =` or `word {` also starts a statement, and
//! `{ ... }` after a statement's head is its body.
//!
//! Contents:
//! - `pub const Kind = enum`, `pub const Token = struct`, `pub const Guard = struct`
//! - `pub const GuardId = enum(u32)`, `pub const Define = struct`, `pub const Doc = struct`
//! - `pub const Resolver = struct`, `pub const Match = struct`, `pub const Stmt = struct`
//! - `pub fn lex(arena: Allocator, source: []const u8, resolver: ?Resolver,
//!   report: *ir.Report) Allocator.Error!Doc`
//! - `pub fn split(arena: Allocator, tokens: []const Token, matcher: Matcher,
//!   report: *ir.Report) Allocator.Error![]const Stmt`
//! - `pub fn eqlWord(a: []const u8, b: []const u8) bool`

const std = @import("std");
const ir = @import("../core/ir.zig");
const Allocator = std.mem.Allocator;
const assert = std.debug.assert;

pub const Kind = enum { word, number, string, symbol, message };

pub const Token = struct {
    text: []const u8,
    kind: Kind,
    /// The line in its file, from 1.
    line: u32,
    /// 0: the deck; n: `Doc.files[n - 1]`.
    file: u16 = 0,
    /// The first token on its line.
    bol: bool = false,
    guard: GuardId = .none,
};

pub const GuardId = enum(u32) { none = std.math.maxInt(u32), _ };

/// One `#IFDEF`/`#IFNDEF` branch: true when `name` is defined (with
/// `value`, when given), negated for `#IFNDEF` and for an `#ELSE` branch.
/// `parent` is the branch it is nested in.
pub const Guard = struct {
    name: []const u8,
    value: ?[]const u8,
    negate: bool,
    parent: GuardId,
    line: u32,
};

/// A `#DEFINE` (`undefine`: `#UNDEFINE`), with the guard it was read under.
pub const Define = struct {
    name: []const u8,
    value: ?[]const u8,
    undefine: bool,
    line: u32,
    guard: GuardId,
};

pub const Doc = struct {
    tokens: []const Token,
    guards: []const Guard,
    defines: []const Define,
    /// Included files, by the path the deck gave.
    files: []const []const u8,
    /// The deck line of each included file's `INCLUDE`.
    include_lines: []const u32,
};

/// Reads an `INCLUDE`d file. Returns null when the path is not allowed or
/// cannot be read; the resolver says why in `report`.
pub const Resolver = struct {
    ctx: *const anyopaque,
    read: *const fn (
        ctx: *const anyopaque,
        arena: Allocator,
        path: []const u8,
        line: u32,
        report: *ir.Report,
    ) Allocator.Error!?[]const u8,
};

/// What the dialect's matcher says about the words at a token: `len` words
/// form one keyword (0: not a keyword), which is `primary` when it heads a
/// statement or an operation.
pub const Match = struct { len: u8 = 0, primary: bool = false };

/// The dialect's keyword table, as a function of the tokens from one on.
pub const Matcher = *const fn (tokens: []const Token) Match;

/// A statement: its tokens and, for `head { ... }`, the body's statements.
pub const Stmt = struct {
    tokens: []const Token,
    body: ?[]const Stmt = null,
    /// The line of the first token (in its file).
    line: u32,
};

/// Tokens of `source` and of every file it includes. A directive or
/// comment that is not closed is an `unknown_construct` row.
pub fn lex(
    arena: Allocator,
    source: []const u8,
    resolver: ?Resolver,
    report: *ir.Report,
) Allocator.Error!Doc {
    var l: Lexer = .{ .arena = arena, .report = report, .resolver = resolver };
    try l.file(source, 0, 0);
    if (l.open.items.len > 0) {
        const g = l.guards.items[@backingInt(l.open.items[0])];
        try report.add(.@"error", .unknown_construct, g.line, "#IFDEF '{s}' has no #ENDIF", .{
            g.name,
        });
    }
    assert(l.files.items.len == l.include_lines.items.len);
    return .{
        .tokens = l.tokens.items,
        .guards = l.guards.items,
        .defines = l.defines.items,
        .files = l.files.items,
        .include_lines = l.include_lines.items,
    };
}

/// Statements of `tokens` (from `lex`). An unmatched `}` or an unclosed
/// `{` is an `unknown_construct` row.
pub fn split(
    arena: Allocator,
    tokens: []const Token,
    matcher: Matcher,
    report: *ir.Report,
) Allocator.Error![]const Stmt {
    var s: Splitter = .{ .arena = arena, .tokens = tokens, .matcher = matcher, .report = report };
    const out = try s.block(0);
    if (s.pos < tokens.len) {
        try report.add(.@"error", .unknown_construct, tokens[s.pos].line, "'}}' with no '{{'", .{});
    }
    assert(s.pos <= tokens.len);
    return out;
}

/// Case-insensitive equality, the way keywords and names compare.
pub fn eqlWord(a: []const u8, b: []const u8) bool {
    return std.ascii.eqlIgnoreCase(a, b);
}

// ---- private ----

/// The deepest `INCLUDE` nesting and `{}` nesting read.
const depth_max = 16;

const Lexer = struct {
    arena: Allocator,
    report: *ir.Report,
    resolver: ?Resolver,
    tokens: std.ArrayList(Token) = .empty,
    guards: std.ArrayList(Guard) = .empty,
    defines: std.ArrayList(Define) = .empty,
    files: std.ArrayList([]const u8) = .empty,
    include_lines: std.ArrayList(u32) = .empty,
    /// The guards of the open `#IFDEF`s, innermost last.
    open: std.ArrayList(GuardId) = .empty,
    in_comment: bool = false,

    fn guard(l: *const Lexer) GuardId {
        return if (l.open.items.len == 0) .none else l.open.items[l.open.items.len - 1];
    }

    /// `deck_line`: the deck line of the `INCLUDE` that read this file (0 for the deck).
    // tidy: allow-fn(recursion) depth bound: depth_max, checked before each INCLUDE
    fn file(l: *Lexer, source: []const u8, file_id: u16, depth: u32) Allocator.Error!void {
        assert(depth <= depth_max);
        var line: u32 = 0;
        var it = std.mem.splitScalar(u8, source, '\n');
        while (it.next()) |raw| {
            line += 1;
            const text = std.mem.trimEnd(u8, raw, "\r");
            const t = std.mem.trim(u8, text, " \t");
            const at = if (file_id == 0) line else l.include_lines.items[file_id - 1];
            if (t.len > 0 and t[0] == '#') {
                try l.directive(t, at);
                continue;
            }
            if (!l.in_comment and isInclude(t)) {
                try l.include(t, at, depth);
                continue;
            }
            try l.lexLine(text, line, file_id);
        }
        assert(line >= 1);
    }

    fn directive(l: *Lexer, t: []const u8, line: u32) Allocator.Error!void {
        var words = std.mem.tokenizeAny(u8, t[1..], " \t");
        const kw = words.next() orelse "";
        const name = words.next();
        const value = words.next();
        const is_if = eqlWord(kw, "IFDEF") or eqlWord(kw, "IFNDEF");
        if (is_if or eqlWord(kw, "DEFINE") or eqlWord(kw, "UNDEFINE")) {
            const n = name orelse return l.report.add(
                .@"error",
                .unknown_construct,
                line,
                "#{s} without a name",
                .{kw},
            );
            const v = if (value) |x| unquote(x) else null;
            if (!is_if) return l.defines.append(l.arena, .{
                .name = unquote(n),
                .value = v,
                .undefine = eqlWord(kw, "UNDEFINE"),
                .line = line,
                .guard = l.guard(),
            });
            try l.guards.append(l.arena, .{
                .name = unquote(n),
                .value = v,
                .negate = eqlWord(kw, "IFNDEF"),
                .parent = l.guard(),
                .line = line,
            });
            return l.open.append(l.arena, lastGuard(l.guards.items));
        }
        if (eqlWord(kw, "ELSE") or eqlWord(kw, "ENDIF")) {
            const top = l.open.pop() orelse return l.report.add(
                .@"error",
                .unknown_construct,
                line,
                "#{s} with no #IFDEF",
                .{kw},
            );
            if (eqlWord(kw, "ENDIF")) return;
            var g = l.guards.items[@backingInt(top)];
            g.negate = !g.negate;
            g.line = line;
            try l.guards.append(l.arena, g);
            return l.open.append(l.arena, lastGuard(l.guards.items));
        }
        assert(!is_if);
        try l.report.add(.@"error", .unsupported, line, "directive '#{s}' is not read", .{kw});
    }

    fn include(l: *Lexer, t: []const u8, line: u32, depth: u32) Allocator.Error!void {
        const path = unquote(std.mem.trim(u8, t["INCLUDE".len..], " \t"));
        const r = l.resolver orelse return l.report.add(
            .@"error",
            .unsupported,
            line,
            "INCLUDE {s}: no file access here (read the deck as a file)",
            .{path},
        );
        if (depth >= depth_max) return l.report.add(
            .@"error",
            .unsupported,
            line,
            "INCLUDE {s}: nested deeper than {d}",
            .{ path, depth_max },
        );
        const text = try r.read(r.ctx, l.arena, path, line, l.report) orelse return;
        try l.files.append(l.arena, path);
        try l.include_lines.append(l.arena, line);
        assert(l.files.items.len < std.math.maxInt(u16));
        try l.file(text, @intCast(l.files.items.len), depth + 1);
    }

    fn lexLine(l: *Lexer, text: []const u8, line: u32, file_id: u16) Allocator.Error!void {
        var i: usize = 0;
        var bol = true;
        while (i < text.len) {
            if (l.in_comment) {
                const end = std.mem.indexOfPos(u8, text, i, "*/") orelse return;
                l.in_comment = false;
                i = end + 2;
                continue;
            }
            const c = text[i];
            if (c == ' ' or c == '\t') {
                i += 1;
                continue;
            }
            if (std.mem.startsWith(u8, text[i..], "//")) return;
            if (std.mem.startsWith(u8, text[i..], "/*")) {
                l.in_comment = true;
                i += 2;
                continue;
            }
            const tok = scan(text, i);
            try l.tokens.append(l.arena, .{
                .text = tok.text,
                .kind = tok.kind,
                .line = line,
                .file = file_id,
                .bol = bol,
                .guard = l.guard(),
            });
            bol = false;
            assert(tok.end > i);
            i = tok.end;
        }
    }
};

fn isInclude(t: []const u8) bool {
    if (t.len <= "INCLUDE".len) return false;
    return eqlWord(t[0.."INCLUDE".len], "INCLUDE") and (t[7] == ' ' or t[7] == '\t');
}

fn unquote(s: []const u8) []const u8 {
    const quoted = s.len >= 2 and (s[0] == '"' or s[0] == '\'');
    if (quoted and s[s.len - 1] == s[0]) return s[1 .. s.len - 1];
    return s;
}

const Scanned = struct { text: []const u8, kind: Kind, end: usize };

/// The token starting at `text[i]`, which is not blank and starts no comment.
fn scan(text: []const u8, i: usize) Scanned {
    assert(i < text.len);
    const c = text[i];
    if (c == '@') {
        const body = std.mem.trim(u8, text[i + 1 ..], " \t");
        return .{ .text = body, .kind = .message, .end = text.len };
    }
    if (c == '"' or c == '\'') {
        const close = std.mem.indexOfScalarPos(u8, text, i + 1, c) orelse text.len;
        const end = @min(close + 1, text.len);
        return .{ .text = text[i + 1 .. close], .kind = .string, .end = end };
    }
    const point = c == '.' and i + 1 < text.len and std.ascii.isDigit(text[i + 1]);
    if (std.ascii.isDigit(c) or point) {
        var j = i;
        while (j < text.len and (std.ascii.isDigit(text[j]) or text[j] == '.')) j += 1;
        const exp = j + 1 < text.len and (text[j] == 'e' or text[j] == 'E') and
            (std.ascii.isDigit(text[j + 1]) or text[j + 1] == '-' or text[j + 1] == '+');
        if (exp) {
            j += 2;
            while (j < text.len and std.ascii.isDigit(text[j])) j += 1;
        }
        if (j >= text.len or !isWordChar(text[j])) {
            return .{ .text = text[i..j], .kind = .number, .end = j };
        }
    }
    if (isWordChar(c)) {
        var j = i;
        while (j < text.len and isWordChar(text[j])) j += 1;
        return .{ .text = text[i..j], .kind = .word, .end = j };
    }
    const two = [_][]const u8{ "==", "<=", ">=", "!=", "&&", "||", "::" };
    for (two) |s| if (std.mem.startsWith(u8, text[i..], s)) {
        return .{ .text = s, .kind = .symbol, .end = i + 2 };
    };
    return .{ .text = text[i .. i + 1], .kind = .symbol, .end = i + 1 };
}

fn lastGuard(guards: []const Guard) GuardId {
    assert(guards.len > 0);
    return @fromBackingInt(@as(u32, @intCast(guards.len - 1)));
}

fn isWordChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_' or c == '.' or c == '$';
}

const Splitter = struct {
    arena: Allocator,
    tokens: []const Token,
    matcher: Matcher,
    report: *ir.Report,
    pos: usize = 0,

    fn isSym(s: *const Splitter, i: usize, sym: []const u8) bool {
        if (i >= s.tokens.len) return false;
        return s.tokens[i].kind == .symbol and std.mem.eql(u8, s.tokens[i].text, sym);
    }

    /// Statements until a `}` at this level (left at `pos`) or the end.
    // tidy: allow-fn(recursion) depth bound: depth_max, checked on entry
    fn block(s: *Splitter, depth: u32) Allocator.Error![]const Stmt {
        var out: std.ArrayList(Stmt) = .empty;
        if (depth >= depth_max) {
            const line = s.tokens[s.pos].line;
            try s.report.add(.@"error", .unknown_construct, line, "'{{' nested too deep", .{});
            return out.items;
        }
        var i = s.pos;
        var start = i;
        var primary = false;
        var nest: u32 = 0;
        while (i < s.tokens.len) {
            const t = s.tokens[i];
            if (nest == 0 and s.isSym(i, "}")) break;
            if (nest == 0 and s.isSym(i, "{")) {
                const head = s.tokens[start..i];
                s.pos = i + 1;
                const body = try s.block(depth + 1);
                i = s.pos;
                if (s.isSym(i, "}")) i += 1 else {
                    const why = "'{{' with no '}}'";
                    try s.report.add(.@"error", .unknown_construct, t.line, why, .{});
                }
                const line = if (head.len > 0) head[0].line else t.line;
                try out.append(s.arena, .{ .tokens = head, .body = body, .line = line });
                start = i;
                primary = false;
                continue;
            }
            if (t.kind == .message) {
                try s.flush(&out, start, i);
                try out.append(s.arena, .{ .tokens = s.tokens[i..][0..1], .line = t.line });
                i += 1;
                start = i;
                primary = false;
                continue;
            }
            // A line starting `word =` or `word {` starts a statement.
            const opens = s.isSym(i + 1, "=") or s.isSym(i + 1, "{");
            if (nest == 0 and t.bol and t.kind != .symbol and opens and i > start) {
                try s.flush(&out, start, i);
                start = i;
                primary = false;
            }
            if (t.kind == .symbol) {
                if (s.isSym(i, "(") or s.isSym(i, "[")) nest += 1;
                if ((s.isSym(i, ")") or s.isSym(i, "]")) and nest > 0) nest -= 1;
                i += 1;
                continue;
            }
            const m = if (t.kind == .word) s.matcher(s.tokens[i..]) else Match{};
            if (m.primary and nest == 0) {
                if (primary) {
                    const cut = s.lineStart(start, i);
                    try s.flush(&out, start, cut);
                    start = cut;
                }
                primary = true;
            }
            i += @max(1, m.len);
        }
        try s.flush(&out, start, i);
        s.pos = i;
        assert(s.pos <= s.tokens.len);
        return out.items;
    }

    /// Where the statement starting at `start` is split for a primary
    /// keyword at `at`: `at` on the statement's last line, else its line's start.
    fn lineStart(s: *const Splitter, start: usize, at: usize) usize {
        assert(at > start);
        const prev = s.tokens[at - 1];
        if (prev.line == s.tokens[at].line and prev.file == s.tokens[at].file) {
            var i = at;
            while (i > start and !s.tokens[i].bol) i -= 1;
            return if (i == start) at else i;
        }
        return at;
    }

    fn flush(
        s: *Splitter,
        out: *std.ArrayList(Stmt),
        start: usize,
        end: usize,
    ) Allocator.Error!void {
        if (end <= start) return;
        try out.append(s.arena, .{ .tokens = s.tokens[start..end], .line = s.tokens[start].line });
    }
};

// ---- tests ----

fn testMatcher(tokens: []const Token) Match {
    const kws = [_][]const u8{ "AND", "LAYER", "EXT", "GROUP", "SIZE" };
    const two = tokens.len >= 2 and eqlWord(tokens[0].text, "NOT");
    if (two and eqlWord(tokens[1].text, "CONNECTED")) return .{ .len = 2 };
    if (eqlWord(tokens[0].text, "NOT")) return .{ .len = 1, .primary = true };
    for (kws) |k| if (eqlWord(tokens[0].text, k)) return .{ .len = 1, .primary = true };
    return .{};
}

fn texts(arena: Allocator, st: Stmt) ![]const u8 {
    var b: std.ArrayList(u8) = .empty;
    for (st.tokens, 0..) |t, i| {
        if (i > 0) try b.append(arena, ' ');
        try b.appendSlice(arena, t.text);
    }
    return b.items;
}

test "statements split at a second primary keyword, by line" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var report: ir.Report = .init(arena);
    const src =
        \\layer a 1 /* a
        \\ comment */ layer b 2
        \\x = a AND
        \\  b // trailing
        \\GROUP g
        \\r1 r2
        \\R.1 { @Message one
        \\ EXT a < 0.1 NOT CONNECTED
        \\ a AND (b NOT a) }
        \\y = SIZE a BY 0.5e-1
    ;
    const doc = try lex(arena, src, null, &report);
    const st = try split(arena, doc.tokens, testMatcher, &report);
    try std.testing.expectEqual(@as(usize, 0), report.entries.items.len);
    try std.testing.expectEqual(@as(usize, 6), st.len);
    try std.testing.expectEqualStrings("layer a 1", try texts(arena, st[0]));
    try std.testing.expectEqualStrings("layer b 2", try texts(arena, st[1]));
    try std.testing.expectEqualStrings("x = a AND b", try texts(arena, st[2]));
    try std.testing.expectEqualStrings("GROUP g r1 r2", try texts(arena, st[3]));
    const body = st[4].body.?;
    try std.testing.expectEqual(@as(usize, 3), body.len);
    try std.testing.expectEqual(Kind.message, body[0].tokens[0].kind);
    try std.testing.expectEqualStrings("Message one", body[0].tokens[0].text);
    try std.testing.expectEqualStrings("EXT a < 0.1 NOT CONNECTED", try texts(arena, body[1]));
    try std.testing.expectEqualStrings("a AND ( b NOT a )", try texts(arena, body[2]));
    try std.testing.expectEqualStrings("0.5e-1", st[5].tokens[5].text);
    try std.testing.expectEqual(Kind.number, st[5].tokens[5].kind);
}

test "conditionals guard tokens; includes go through the resolver" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var report: ir.Report = .init(arena);
    const Fake = struct {
        fn read(
            _: *const anyopaque,
            _: Allocator,
            path: []const u8,
            _: u32,
            _: *ir.Report,
        ) Allocator.Error!?[]const u8 {
            return if (std.mem.eql(u8, path, "inc.svrf")) "layer c 3\n" else null;
        }
    };
    const src = "#DEFINE FULL\n#IFDEF FULL\nlayer a 1\n#ELSE\nlayer b 2\n#endif\n" ++
        "include \"inc.svrf\"\n#IFDEF X";
    const doc = try lex(arena, src, .{ .ctx = undefined, .read = Fake.read }, &report);
    try std.testing.expectEqual(@as(usize, 1), doc.defines.len);
    try std.testing.expectEqual(@as(usize, 3), doc.guards.len);
    const a = doc.tokens[0];
    const b = doc.tokens[3];
    try std.testing.expect(!doc.guards[@backingInt(a.guard)].negate);
    try std.testing.expect(doc.guards[@backingInt(b.guard)].negate);
    try std.testing.expectEqualStrings("c", doc.tokens[7].text);
    try std.testing.expectEqual(@as(u16, 1), doc.tokens[7].file);
    try std.testing.expectEqual(GuardId.none, doc.tokens[7].guard);
    try std.testing.expectEqual(@as(u32, 7), doc.include_lines[0]);
    try std.testing.expectEqual(@as(usize, 1), report.entries.items.len); // #IFDEF X has no #ENDIF
}
