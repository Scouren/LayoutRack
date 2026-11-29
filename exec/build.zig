//! Build: `src/` plus the vendored mruby 4.0 amalgamation and libtcl 8.6.16 → the `exec`
//! module (deck interpreters), its tests, the `lrtrace` tool and the lint gate.
//! Cites: ../build.zig (same lint gate); docs/dev/PLAN.md 5.2 (targets);
//! docs/verification.md 4 (what builds where).
//!
//! Run inside the repo's shell: `cd exec && nix develop .. -c zig build test|trace|cross`.
//! Nothing here runs Ruby, rake or configure: `tools/vendor-*.sh` did that once.
//!
//! Contents:
//! - `pub fn build(b: *std.Build) void`

const std = @import("std");
const tcl_targets = @import("vendor/tcl/targets.zig");

/// Tcl sources left out: src/c/cap_alloc.c is Tcl's allocator; the Windows registry and
/// DDE packages are extensions (they need Tcl's stub table) no deck may reach.
const tcl_skipped = [_][]const u8{ "generic/tclAlloc.c", "win/tclWinDde.c", "win/tclWinReg.c" };

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const lint_step = lint(b);
    const exec_mod = interpreters(b, target, optimize);
    b.modules.put(b.graph.arena, "exec", exec_mod) catch @panic("OOM"); // for phase 4b

    const tests = b.addRunArtifact(b.addTest(.{ .root_module = exec_mod }));
    tests.setCwd(b.path("."));
    const test_step = b.step("test", "Run the unit, deck and sandbox tests");
    test_step.dependOn(lint_step);
    test_step.dependOn(&tests.step);

    const main_mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
    });
    main_mod.addImport("exec", exec_mod);
    const exe = b.addExecutable(.{ .name = "lrtrace", .root_module = main_mod });
    b.installArtifact(exe);
    const run = b.addRunArtifact(exe);
    run.addPassthruArgs();
    const trace_step = b.step("trace", "Trace a deck: zig build trace -- ruby|tcl <deck> ...");
    trace_step.dependOn(&run.step);

    // wasm32-wasi is left out: mruby and Tcl need setjmp, which needs the WebAssembly
    // exception-handling proposal (docs/verification.md 4).
    const cross_step = b.step("cross", "Compile the library for every release target");
    for (tcl_targets.all) |t| {
        const query = std.Target.Query.parse(.{ .arch_os_abi = t.triple }) catch unreachable;
        const lib = b.addLibrary(.{
            .name = "exec",
            .root_module = interpreters(b, b.resolveTargetQuery(query), .safe),
        });
        cross_step.dependOn(&lib.step);
    }
    b.getInstallStep().dependOn(lint_step);
}

// ---- private ----

/// The `exec` module for one target: Zig sources, the two interpreters and their hosts.
fn interpreters(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.lang.Optimize,
) *std.Build.Module {
    const mod = b.createModule(.{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    mod.addIncludePath(b.path("src/c"));
    mod.addIncludePath(b.path("vendor/mruby"));
    // Vendored C: its own warnings are not ours, and UBSan traps on idioms both rely on.
    const vendored = [_][]const u8{ "-w", "-fno-sanitize=undefined" };
    // The hook is the instruction budget; the allocf is the memory cap (src/c/cap_alloc.c);
    // zig's linker has no `etext`/`edata` for mruby's read-only-string test.
    const mruby_flags = [_][]const u8{
        "-DMRB_USE_DEBUG_HOOK",
        "-DMRB_NO_DEFAULT_ALLOCF",
        "-DMRB_NO_DEFAULT_RO_DATA_P",
    };
    const mruby_c = b.path("vendor/mruby/mruby.c");
    mod.addCSourceFile(.{ .file = mruby_c, .flags = &(mruby_flags ++ vendored) });
    mod.addCSourceFile(.{ .file = b.path("src/c/ruby_host.c"), .flags = &mruby_flags });
    mod.addCSourceFile(.{ .file = b.path("src/c/cap_alloc.c"), .flags = &.{} });
    addTcl(b, mod, target.result, &vendored);
    if (target.result.os.tag == .windows) {
        // What Tcl's win/Makefile links (sockets, user profiles, the domain controller).
        const libs = [_][]const u8{ "ws2_32", "netapi32", "userenv" };
        for (libs) |lib| mod.linkSystemLibrary(lib, .{});
    }

    const targets_zig = b.path("vendor/tcl/targets.zig");
    mod.addAnonymousImport("tcl_targets", .{ .root_source_file = targets_zig });
    for (tcl_targets.library) |name| {
        mod.addAnonymousImport(b.fmt("tcl-library/{s}", .{name}), .{
            .root_source_file = b.path(b.fmt("vendor/tcl/library/{s}", .{name})),
        });
    }
    return mod;
}

/// libtcl with the flags its configure chose for `target`, minus `tcl_skipped`, plus
/// src/c/tcl_host.c.
fn addTcl(
    b: *std.Build,
    mod: *std.Build.Module,
    target: std.Target,
    vendored: []const []const u8,
) void {
    const key = b.fmt("{t}-{t}", .{ target.cpu.arch, target.os.tag });
    const t = for (tcl_targets.all) |t| {
        if (std.mem.startsWith(u8, t.triple, key)) break t;
    } else std.debug.panic("no Tcl configuration for {s}: add it to tools/vendor-tcl.sh", .{key});

    var defines: std.ArrayList([]const u8) = .empty;
    for (t.flags) |f| addTclFlag(b, mod, &defines, f);
    const common = defines.items.len;
    for (t.files) |file| {
        if (for (tcl_skipped) |skip| {
            if (std.mem.eql(u8, file.src, skip)) break true;
        } else false) continue;
        defines.shrinkRetainingCapacity(common);
        for (file.flags) |f| addTclFlag(b, mod, &defines, f);
        defines.appendSlice(b.allocator, vendored) catch @panic("OOM");
        mod.addCSourceFile(.{
            .file = b.path(b.fmt("vendor/tcl/{s}", .{file.src})),
            .flags = b.allocator.dupe([]const u8, defines.items) catch @panic("OOM"),
        });
    }
    defines.shrinkRetainingCapacity(common);
    mod.addCSourceFile(.{ .file = b.path("src/c/tcl_host.c"), .flags = defines.items });
}

/// A `-I` flag becomes an include path of the module; any other flag is kept.
fn addTclFlag(
    b: *std.Build,
    mod: *std.Build.Module,
    defines: *std.ArrayList([]const u8),
    f: []const u8,
) void {
    if (std.mem.startsWith(u8, f, "-I")) {
        mod.addIncludePath(b.path(b.fmt("vendor/tcl/{s}", .{f[2..]})));
    } else {
        defines.append(b.allocator, f) catch @panic("OOM");
    }
}

/// `zig fmt --check` over every Zig file here, then `../lint/perf_tidy.py` over `src`
/// and this file. Vendored C is not linted.
fn lint(b: *std.Build) *std.Build.Step {
    const step = b.step("lint", "Check formatting and the performance rules");
    step.dependOn(&b.addFmt(.{
        .paths = &.{ b.path("build.zig"), b.path("src") },
        .check = true,
    }).step);
    const tidy = b.addSystemCommand(&.{ "python3", "-I" });
    tidy.addFileArg(b.path("../lint/perf_tidy.py"));
    tidy.addArgs(&.{ "src", "build.zig" });
    tidy.setCwd(b.path("."));
    tidy.has_side_effects = true; // the sources are not declared inputs: check on every build
    step.dependOn(&tidy.step);
    return step;
}
