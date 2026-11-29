//! The CPython extension module `layoutrack._core`: deck text or a file in,
//! canonical rules as `rules` JSON and the report as JSON out.
//!
//! Written against the limited C API by hand (Zig 0.17 and later have no @cImport), so
//! one binary serves CPython 3.10 and later; everything crosses as text.
//! Cites: SpiceRack `src/host/pyext.zig` (the same shape).
//!
//! Contents: nothing `pub`; `export fn PyInit__core`, which CPython calls on import.

const std = @import("std");
const lr = @import("layoutrack");
const Allocator = std.mem.Allocator;
const assert = std.debug.assert;

const PyObject = opaque {};

const PyMethodDef = extern struct {
    name: ?[*:0]const u8,
    meth: ?*const fn (?*PyObject, ?*PyObject) callconv(.c) ?*PyObject,
    flags: c_int,
    doc: ?[*:0]const u8,
};

const PyModuleDef = extern struct {
    // PyModuleDef_Base
    ob_refcnt: isize = 1,
    ob_type: ?*anyopaque = null,
    m_init: ?*anyopaque = null,
    m_index: isize = 0,
    m_copy: ?*anyopaque = null,
    // PyModuleDef
    m_name: [*:0]const u8,
    m_doc: ?[*:0]const u8,
    m_size: isize = -1,
    m_methods: [*]PyMethodDef,
    m_slots: ?*anyopaque = null,
    m_traverse: ?*anyopaque = null,
    m_clear: ?*anyopaque = null,
    m_free: ?*anyopaque = null,
};

extern fn PyModule_Create2(def: *PyModuleDef, api_version: c_int) ?*PyObject;
extern fn Py_IsNone(o: *PyObject) c_int;
extern fn PyTuple_GetItem(t: *PyObject, i: isize) ?*PyObject;
extern fn PyTuple_New(n: isize) ?*PyObject;
extern fn PyTuple_Size(t: *PyObject) isize;
extern fn PyTuple_SetItem(t: *PyObject, i: isize, o: *PyObject) c_int;
extern fn PyUnicode_AsUTF8AndSize(o: *PyObject, size: *isize) ?[*]const u8;
extern fn PyUnicode_FromStringAndSize(s: [*]const u8, n: isize) ?*PyObject;
extern fn PyErr_SetString(ty: *PyObject, msg: [*:0]const u8) void;
extern fn PyErr_NoMemory() ?*PyObject;

const METH_VARARGS = 1;
const METH_NOARGS = 4;

const Fail = error{ Raised, OutOfMemory, WriteFailed };

var threaded: std.Io.Threaded = .init_single_threaded;

var methods = [_]PyMethodDef{
    .{
        .name = "read",
        .meth = pyRead,
        .flags = METH_VARARGS,
        .doc = "read(dialect, source, layer_names_json[, rc, path]) -> (rules JSON, report JSON)",
    },
    .{
        .name = "read_file",
        .meth = pyReadFile,
        .flags = METH_VARARGS,
        .doc = "read_file(dialect, path, layer_names_json) -> (rules JSON or 'null', report JSON)",
    },
    .{
        .name = "write",
        .meth = pyWrite,
        .flags = METH_VARARGS,
        .doc = "write(dialect, rules JSON, switches JSON[, base tech text (magic) or format " ++
            "(layermap: lyp|map)]) -> (text, report JSON)",
    },
    .{
        .name = "caps",
        .meth = pyCaps,
        .flags = METH_NOARGS,
        .doc = "caps() -> JSON: per dialect, what it reads and writes",
    },
    .{
        .name = "why_not",
        .meth = pyWhyNot,
        .flags = METH_VARARGS,
        .doc = "why_not(dialect, construct) -> why it cannot write it, '' when it can",
    },
    .{
        .name = "vocabulary",
        .meth = pyVocabulary,
        .flags = METH_NOARGS,
        .doc = "vocabulary() -> JSON: every op, option key, allowed word and stage",
    },
    .{ .name = null, .meth = null, .flags = 0, .doc = null },
};

var module: PyModuleDef = .{
    .m_name = "_core",
    .m_doc = "LayoutRack core: rule deck readers and writers.",
    .m_methods = &methods,
};

export fn PyInit__core() ?*PyObject {
    return PyModule_Create2(&module, 3);
}

// ---- private ----

/// `PyExc_ValueError`. A Windows DLL's data is reached through its import-table slot.
fn valueError() *PyObject {
    if (@import("builtin").os.tag == .windows) return struct {
        extern var __imp_PyExc_ValueError: **PyObject;
    }.__imp_PyExc_ValueError.*;
    return struct {
        extern var PyExc_ValueError: *PyObject;
    }.PyExc_ValueError;
}

fn raise(comptime fmt: []const u8, args: anytype) Fail {
    var buf: [1024]u8 = undefined;
    const msg: [:0]const u8 = std.fmt.bufPrintSentinel(
        &buf,
        fmt,
        args,
        0,
    ) catch "LayoutRack: message too long";
    PyErr_SetString(valueError(), msg.ptr);
    return error.Raised;
}

fn arg(args: ?*PyObject, i: isize) Fail![]const u8 {
    const t = args orelse return error.Raised;
    const o = PyTuple_GetItem(t, i) orelse return error.Raised;
    var n: isize = 0;
    const p = PyUnicode_AsUTF8AndSize(o, &n) orelse return error.Raised;
    return p[0..@intCast(n)];
}

fn text(s: []const u8) Fail!*PyObject {
    return PyUnicode_FromStringAndSize(s.ptr, @intCast(s.len)) orelse error.Raised;
}

fn pair(a: []const u8, b: []const u8) Fail!*PyObject {
    const t = PyTuple_New(2) orelse return error.Raised;
    _ = PyTuple_SetItem(t, 0, try text(a));
    _ = PyTuple_SetItem(t, 1, try text(b));
    return t;
}

/// Run one entry point with its own arena and turn Zig errors into Python ones.
fn call(comptime body: fn (Allocator, ?*PyObject) Fail!*PyObject, args: ?*PyObject) ?*PyObject {
    // tidy: allow(global-allocator-in-library) Python calls in here: there is no caller to take
    // an allocator from.
    var arena_state: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
    defer arena_state.deinit();
    return body(arena_state.allocator(), args) catch |err| switch (err) {
        error.Raised => null,
        error.OutOfMemory, error.WriteFailed => PyErr_NoMemory(),
    };
}

fn dialect(name: []const u8) Fail!lr.Dialect {
    return lr.dialectByName(name) orelse return raise(
        "unknown dialect '{s}': magic, svrf, klayout, netgen, lef, ihp-json, fp45-rules, rules",
        .{name},
    );
}

/// The rules (or `null`) and the report, as JSON.
fn result(arena: Allocator, rules: ?lr.ir.Rules, report: *const lr.ir.Report) Fail!*PyObject {
    var r: std.Io.Writer.Allocating = .init(arena);
    if (rules) |*x| try lr.rules_json.write(&r.writer, x) else try r.writer.writeAll("null");
    var e: std.Io.Writer.Allocating = .init(arena);
    try lr.rules_json.writeReport(&e.writer, report);
    return pair(r.written(), e.written());
}

/// Layer names (argument 2, JSON or "") and, when given, the Magic rc text (argument 3).
fn options(arena: Allocator, args: ?*PyObject, report: *lr.ir.Report) Fail!lr.ReadOptions {
    const names = try arg(args, 2);
    const t = args orelse return error.Raised;
    const n = PyTuple_Size(t);
    var opts: lr.ReadOptions = .{};
    if (names.len > 0) opts.layer_names = try lr.parseLayerNames(arena, names, report);
    if (n > 3 and Py_IsNone(PyTuple_GetItem(t, 3) orelse return error.Raised) == 0)
        opts.rc = try arg(t, 3);
    if (n > 4) opts.path = try arg(t, 4);
    if (n > 5) {
        const values = try switchValues(arena, try arg(t, 5));
        const rd = try arena.alloc(std.meta.Elem(@TypeOf(opts.rd)), values.len);
        for (values, rd) |v, *s| s.* = .{ .key = v.name, .value = v.value };
        opts.rd = rd;
        assert(opts.rd.len == values.len);
    }
    if (n > 6) {
        opts.include_roots = std.json.parseFromSliceLeaky(
            []const []const u8,
            arena,
            try arg(t, 6),
            .{},
        ) catch return raise("include_roots: expected a JSON array of paths", .{});
    }
    return opts;
}

fn vocabularyBody(arena: Allocator, _: ?*PyObject) Fail!*PyObject {
    var v: std.Io.Writer.Allocating = .init(arena);
    try lr.writeVocabulary(&v.writer);
    return text(v.written());
}

fn pyVocabulary(_: ?*PyObject, a: ?*PyObject) callconv(.c) ?*PyObject {
    return call(vocabularyBody, a);
}

fn readBody(arena: Allocator, args: ?*PyObject) Fail!*PyObject {
    const d = try dialect(try arg(args, 0));
    var report: lr.ir.Report = .init(arena);
    var opts = try options(arena, args, &report);
    if (d == .klayout and opts.path.len != 0) opts.io = threaded.io();
    const rules = try lr.read(arena, d, try arg(args, 1), opts, &report);
    return result(arena, rules, &report);
}

fn readFileBody(arena: Allocator, args: ?*PyObject) Fail!*PyObject {
    const d = try dialect(try arg(args, 0));
    const path = try arg(args, 1);
    var report: lr.ir.Report = .init(arena);
    const opts = try options(arena, args, &report);
    const rules = lr.readFile(threaded.io(), arena, d, path, opts, &report) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return raise("cannot read {s}: {t}", .{ path, e }),
    };
    return result(arena, rules, &report);
}

fn writeBody(arena: Allocator, args: ?*PyObject) Fail!*PyObject {
    const name = try arg(args, 0);
    const target = lr.write.targetByName(name) orelse return raise(
        "cannot write '{s}': klayout, magic, svrf, lef, layermap, rules",
        .{name},
    );
    var report: lr.ir.Report = .init(arena);
    const rules = try lr.read(arena, .rules, try arg(args, 1), .{}, &report);
    var opts: lr.write.Options = .{ .switches = try switchValues(arena, try arg(args, 2)) };
    assert(opts.format == .lyp);
    // Magic: the base tech file's text (its rc lines are also in the report); layermap: the format.
    if (PyTuple_Size(args orelse return error.Raised) > 3) {
        const extra = try arg(args, 3);
        if (target != .layermap) opts.base = extra else opts.format = std.meta.stringToEnum(
            lr.layermap.Format,
            extra,
        ) orelse return raise("layermap format '{s}': lyp or map", .{extra});
    }
    if (PyTuple_Size(args orelse return error.Raised) > 4) {
        const stage = try arg(args, 4);
        if (std.mem.eql(u8, stage, "lvs")) {
            opts.stages = &.{.lvs};
        } else if (std.mem.eql(u8, stage, "erc")) {
            opts.stages = &.{.erc};
        } else return raise("unknown writer stage '{s}'", .{stage});
    }
    var r: std.Io.Writer.Allocating = .init(arena);
    var rc: std.Io.Writer.Allocating = .init(arena);
    opts.rc = &rc.writer;
    if (rules) |*x| try lr.write.write(arena, target, x, opts, &r.writer, &report);
    var e: std.Io.Writer.Allocating = .init(arena);
    try lr.rules_json.writeReport(&e.writer, &report);
    const t = PyTuple_New(3) orelse return error.Raised;
    _ = PyTuple_SetItem(t, 0, try text(r.written()));
    _ = PyTuple_SetItem(t, 1, try text(e.written()));
    _ = PyTuple_SetItem(t, 2, try text(rc.written()));
    return t;
}

/// `{"name": "value", ...}` as switch defaults.
fn switchValues(arena: Allocator, json: []const u8) Fail![]const lr.write.SwitchValue {
    const root = std.json.parseFromSliceLeaky(std.json.Value, arena, json, .{}) catch
        return raise("switches: not a JSON object", .{});
    if (root != .object) return raise("switches: not a JSON object", .{});
    var out: std.ArrayList(lr.write.SwitchValue) = .empty;
    for (root.object.keys(), root.object.values()) |k, v| {
        if (v != .string) return raise("switch '{s}': the value is not a string", .{k});
        try out.append(arena, .{ .name = k, .value = v.string });
    }
    assert(out.items.len == root.object.count());
    return out.items;
}

fn capsBody(arena: Allocator, _: ?*PyObject) Fail!*PyObject {
    var v: std.Io.Writer.Allocating = .init(arena);
    try lr.caps.writeJson(&v.writer);
    return text(v.written());
}

fn whyNotBody(arena: Allocator, args: ?*PyObject) Fail!*PyObject {
    const name = try arg(args, 0);
    if (lr.caps.of(name) == null) return raise("unknown dialect '{s}'", .{name});
    const why = try lr.caps.whyNot(arena, name, try arg(args, 1));
    return text(why orelse "");
}

fn pyCaps(_: ?*PyObject, a: ?*PyObject) callconv(.c) ?*PyObject {
    return call(capsBody, a);
}

fn pyWhyNot(_: ?*PyObject, a: ?*PyObject) callconv(.c) ?*PyObject {
    return call(whyNotBody, a);
}

fn pyRead(_: ?*PyObject, a: ?*PyObject) callconv(.c) ?*PyObject {
    return call(readBody, a);
}
fn pyReadFile(_: ?*PyObject, a: ?*PyObject) callconv(.c) ?*PyObject {
    return call(readFileBody, a);
}
fn pyWrite(_: ?*PyObject, a: ?*PyObject) callconv(.c) ?*PyObject {
    return call(writeBody, a);
}
