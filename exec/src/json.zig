//! Streaming JSON tokens for the mruby host. The caller owns a capped scratch allocation.
//! Strings returned by next are valid until the next token. No Ruby longjmp crosses Zig.
const std = @import("std");
const assert = std.debug.assert;

const Reader = struct {
    scanner: std.json.Scanner,
    stack: [512]u8,
    stack_storage: std.heap.FixedBufferAllocator,
    strings: []u8,
};

pub export fn lr_json_size() usize {
    return @sizeOf(Reader);
}

pub export fn lr_json_init(
    r: *Reader,
    source: [*]const u8,
    len: usize,
    buffer: [*]u8,
    capacity: usize,
) void {
    r.stack_storage = .init(&r.stack);
    r.strings = buffer[0..capacity];
    r.scanner = .initCompleteInput(r.stack_storage.allocator(), source[0..len]);
}

const Kind = enum(c_int) { invalid, object, array, end, string, int, float, yes, no, nil, eof };
const Token = extern struct { str: ?[*]const u8, len: usize, int: i64, float: f64 };

pub export fn lr_json_next(r: *Reader, out: *Token) c_int {
    assert(r.scanner.is_end_of_input);
    var storage: std.heap.FixedBufferAllocator = .init(r.strings);
    const t = r.scanner.nextAllocMax(storage.allocator(), .alloc_if_needed, r.strings.len) catch
        return @backingInt(Kind.invalid);
    const kind: Kind = switch (t) {
        .object_begin => .object,
        .array_begin => .array,
        .object_end, .array_end => .end,
        .end_of_document => .eof,
        .null => .nil,
        .true => .yes,
        .false => .no,
        .string, .allocated_string => |s| blk: {
            out.str = s.ptr;
            out.len = s.len;
            break :blk .string;
        },
        .number, .allocated_number => |s| switch (std.json.Value.parseFromNumberSlice(s)) {
            .integer => |i| blk: {
                out.int = i;
                break :blk .int;
            },
            .float => |f| blk: {
                out.float = f;
                break :blk .float;
            },
            else => .invalid,
        },
        else => unreachable,
    };
    return @backingInt(kind);
}
