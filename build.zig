//! Build: `src/` → the `layoutrack` module, its tests, the `layoutrack`
//! command, the CPython extension (`zig build py`) and the lint gate.
//! Cites: Secular `build.zig` (same gate), SpiceRack `build.zig` (`py`).
//!
//! Run inside the flake's shell: `nix develop -c zig build test|lint|py` (Zig 0.18.0-dev.1151).
//!
//! Contents:
//! - `pub fn build(b: *std.Build) void`

const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const root = b.addModule("layoutrack", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
    });
    // The KLayout and Netgen readers run decks in exec's interpreters.
    const exec_dep = b.dependency("exec", .{ .target = target, .optimize = optimize });
    root.addImport("exec", exec_dep.module("exec"));

    // No test run and no install from a tree that breaks a rule.
    const lint_step = lint(b);
    const test_step = b.step("test", "Run the Zig unit tests");
    test_step.dependOn(lint_step);
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = root })).step);
    b.getInstallStep().dependOn(lint_step);

    const exe = b.addExecutable(.{
        .name = "layoutrack",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/host/main.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "layoutrack", .module = root }},
        }),
    });
    b.installArtifact(exe);

    // The CPython extension, `zig build py`: built against the limited C
    // API, it resolves the interpreter's symbols when loaded, so no Python
    // headers or libraries are needed to build it. Host only for now.
    const pyext = b.addLibrary(.{
        .name = "_core",
        .linkage = .dynamic,
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/host/pyext.zig"),
            // Zig's own TLS is not set up in a dlopen'd library; glibc's is.
            .link_libc = true,
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "layoutrack", .module = root }},
        }),
    });
    pyext.linker_allow_shlib_undefined = true;
    const install_py = b.addInstallFileWithDir(
        pyext.getEmittedBin(),
        .{ .custom = "../python/layoutrack" },
        "_core.abi3.so",
    );
    const py_step = b.step("py", "Build the Python extension into python/layoutrack/");
    py_step.dependOn(lint_step);
    py_step.dependOn(&install_py.step);
}

// ---- private ----

/// `zig fmt --check` over every Zig file, then `lint/perf_tidy.py` over `src`
/// and this file.
fn lint(b: *std.Build) *std.Build.Step {
    const step = b.step("lint", "Check formatting and the performance rules");
    step.dependOn(&b.addFmt(.{
        .paths = &.{ b.path("build.zig"), b.path("src") },
        .check = true,
    }).step);
    const tidy = b.addSystemCommand(&.{ "python3", "-I" });
    tidy.addFileArg(b.path("lint/perf_tidy.py"));
    tidy.addArgs(&.{ "src", "build.zig" });
    tidy.setCwd(b.path("."));
    tidy.has_side_effects = true; // the sources are not declared inputs: check on every build
    step.dependOn(&tidy.step);
    return step;
}
