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
}
