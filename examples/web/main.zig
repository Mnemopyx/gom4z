// SPDX-License-Identifier: MIT
//! The reactive layer in a page: no threads, no system and no imports.
//! Built with the tests, so that gom4z stays fit for a browser.

const std = @import("std");
const gom = @import("gom4z");
const Ctx = gom.react.Ctx;
const gpa = std.heap.wasm_allocator;

/// The default log needs a system; a page has its own way to show one.
pub const std_options: std.Options = .{ .logFn = silent };

fn silent(comptime _: std.log.Level, comptime _: @EnumLiteral(), comptime _: []const u8, _: anytype) void {}

const Box = struct {
    pub const _class = .{};
    pub const _react = .{ .state = .{ "width", "height", "scaled" }, .derived = .{ .area = area } };
    width: i64 = 0,
    height: i64 = 0,
    /// The step `box.scale`'s.
    scaled: i64 = 0,

    fn area(c: *Ctx, _: *Box) anyerror!i64 {
        return try c.get(c.self(), Box, "width") * try c.get(c.self(), Box, "height");
    }
};

fn scale(c: *Ctx, _: *Box) anyerror!void {
    try c.set(Box, "scaled", 10 * try c.get(c.self(), Box, "width"));
}

/// The area and then the scaled width of a box made 3 by 4 and changed to
/// 5 by 4: 20 and 50, as 20050; or -1.
export fn check() i32 {
    return run() catch -1;
}

fn run() !i32 {
    var r: gom.Registry = .{};
    defer r.deinit(gpa);
    try gom.Static(.{Box}).register(&r);
    var rt: gom.React = .{ .r = &r, .al = gpa };
    defer rt.deinit();
    try rt.register(Box);
    _ = try rt.step(.{ .name = "box.scale", .on = Box, .reads = .{"width"}, .writes = .{"scaled"}, .run = scale });
    var cx: gom.Context = .init(&rt, gpa);
    defer cx.deinit();

    cx.txns.begin();
    const box = try cx.txns.createAs(Box);
    try cx.set(box, Box, "width", 3);
    try cx.set(box, Box, "height", 4);
    cx.txns.end();
    _ = try cx.subscribe(box, Box, "scaled");

    cx.txns.begin();
    try cx.set(box, Box, "width", 5);
    cx.txns.end();
    while (cx.settle(1) > 0) {}
    return @intCast(1000 * try cx.get(box, Box, "area") + try cx.get(box, Box, "scaled"));
}
