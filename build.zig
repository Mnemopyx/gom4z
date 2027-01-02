// SPDX-License-Identifier: MIT
//! gom4z's build: the `gom4z` module (the Graven Object Model, `src/`) and
//! its tests. It depends only on Zig's standard library.
//!
//! A package that depends on gom4z gets the module by name:
//!
//!     const gom = b.dependency("gom4z", .{ .target = target, .optimize = optimize });
//!     mod.addImport("gom4z", gom.module("gom4z"));

const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const test_filter = b.option([]const u8, "test-filter", "Run only the tests whose names contain this");
    const filters: []const []const u8 = if (test_filter) |f| b.dupeStrings(&.{f}) else &.{};

    const mod = b.addModule("gom4z", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
    });

    const test_step = b.step("test", "Run the library tests");
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .filters = filters, .root_module = mod })).step);

    // The calculator example (examples/calc): std.math called at run time
    // through gom4z's reflected signatures and thunks.
    const calc_mod = b.createModule(.{
        .root_source_file = b.path("examples/calc/main.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "gom4z", .module = mod }},
    });
    const calc = b.addExecutable(.{ .name = "gom4z-calc", .root_module = calc_mod });
    b.installArtifact(calc);
    const run_calc = b.addRunArtifact(calc);
    run_calc.stdio = .inherit;
    b.step("calc", "Run the calculator example (a REPL)").dependOn(&run_calc.step);
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .filters = filters, .root_module = calc_mod })).step);

    // Every kind of type put together with the builder (examples/types):
    // tests only.
    const types_mod = b.createModule(.{
        .root_source_file = b.path("examples/types/main.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "gom4z", .module = mod }},
    });
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .filters = filters, .root_module = types_mod })).step);

    // As a page has it: the tests with one thread, and the reactive layer
    // built for a browser (examples/web), which has no system either.
    const alone = b.createModule(.{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
        .single_threaded = true,
    });
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .filters = filters, .root_module = alone })).step);
    const browser = b.resolveTargetQuery(.{ .cpu_arch = .wasm32, .os_tag = .freestanding });
    const web = b.addExecutable(.{ .name = "gom4z-web", .root_module = b.createModule(.{
        .root_source_file = b.path("examples/web/main.zig"),
        .target = browser,
        .optimize = optimize,
        .imports = &.{.{ .name = "gom4z", .module = b.createModule(.{
            .root_source_file = b.path("src/root.zig"),
            .target = browser,
            .optimize = optimize,
        }) }},
    }) });
    web.entry = .disabled;
    web.rdynamic = true;
    test_step.dependOn(&web.step);
    b.step("web", "Build the reactive layer for a browser (examples/web)").dependOn(&b.addInstallArtifact(web, .{}).step);
}
