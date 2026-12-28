// SPDX-License-Identifier: MIT
// Copyright (c) 2026 the Graven authors. MIT-licensed, as Zig's runtime is (Mnemopyx, 2026-12-19): see LICENSE.

//! Types put together with gom4z's `Builder`, one test for each thing it
//! does: `zig build test` runs them.

const std = @import("std");
const gom = @import("gom4z");
const newField = gom.newField;
const newFn = gom.newFn;
const al = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

test "each kind of type" {
    var r: gom.Registry = .{};
    defer r.deinit(al);
    var b: gom.Builder = .init(al);
    defer b.deinit();

    const fit = b.addEnum("Fit");
    fit.addField(.{ .name = "loose" });
    fit.addField(.{ .name = "tight", .value = 5 });

    const size = b.addStruct("Size");
    size.addField(newField(f64, .{ .name = "width" }));
    size.addField(newField(f64, .{ .name = "height" }));

    const flags = b.addStruct("Flags");
    flags.setLayout(.@"packed");
    flags.addField(newField(bool, .{ .name = "hidden" }));
    flags.addField(newField(u3, .{ .name = "layer" }));

    const number = b.addUnion("Number");
    number.addField(newField(i64, .{ .name = "whole" }));
    number.addField(newField(f64, .{ .name = "real" }));

    const hole = b.addUnion("Hole");
    hole.setTagType(.auto); // as Zig's union(enum)
    hole.addField(newField(void, .{ .name = "through" }));
    hole.addField(newField(f64, .{ .name = "blind" }));

    const plate = b.addClass("Plate", .none);
    plate.addField(newField(size.type, .{ .name = "size" }));
    plate.addField(newField(fit.type, .{ .name = "fit" }));
    plate.addField(newField(b.addSlice(hole.type), .{ .name = "holes" }));

    const round = b.addClass("RoundPlate", plate.type); // extends Plate
    round.addField(newField(f64, .{ .name = "radius" }));

    try b.finalize(&r);

    try expectEqual(16, r.sizeOf(b.getId(size)).?);
    try expectEqual(1, r.sizeOf(b.getId(flags)).?);
    try expect(r.isA(b.getId(round), b.getId(plate)));
}

test "a field with options" {
    var r: gom.Registry = .{};
    defer r.deinit(al);
    var b: gom.Builder = .init(al);
    defer b.deinit();

    const gear = b.addClass("Gear", .none);
    gear.addField(newField(u32, .{ .name = "teeth", .default = 12, .was = "count" }));
    gear.addField(newField(f64, .{ .name = "pitch", .default = 2.5, .alignment = 16 }));
    gear.addField(newField(u64, .{ .name = "drawn_at", .unsaved = true }));
    try b.finalize(&r);

    const g = try r.create(al, b.getId(gear));
    defer r.destroy(al, g);
    const teeth = r.fieldOf(g, "teeth").?;
    try expectEqual(12, r.number(teeth.ptr, teeth.type).?);
}

test "types that refer to each other" {
    var r: gom.Registry = .{};
    defer r.deinit(al);
    var b: gom.Builder = .init(al);
    defer b.deinit();

    const gear = b.addClass("Gear", .none);
    const train = b.addClass("Train", .none);
    gear.addField(newField(b.addRef(train.type), .{ .name = "train" }));
    train.addField(newField(b.addSlice(b.addRef(gear.type)), .{ .name = "gears" }));
    try b.finalize(&r);

    const g = try r.create(al, b.getId(gear));
    defer r.destroy(al, g);
    try expectEqual(b.getId(train), r.get(r.fieldOf(g, "train").?.type).?.type.ref);
}

// ------------------------------------------------------------ interfaces

const Shape = struct {
    pub const _interface = .{};
    pub const area = fn (gom.Obj) f64;
    pub const scale = fn (gom.Obj, f64) void;
};

/// A class of the program's own says so in its tag.
const Square = struct {
    pub const _class = .{ .implements = .{Shape} };
    side: f64 = 2,

    pub fn area(s: *const Square) f64 {
        return s.side * s.side;
    }
    pub fn scale(s: *Square, k: f64) void {
        s.side *= k;
    }
};

/// A Disc is made while the program runs: its functions take the object.
const disc = struct {
    var registry: *const gom.Registry = undefined;

    fn getRadius(o: gom.Obj) *f64 {
        return @ptrCast(@alignCast(registry.fieldOf(o, "radius").?.ptr));
    }
    fn getArea(o: gom.Obj) f64 {
        return 3 * getRadius(o).* * getRadius(o).*; // near enough
    }
    fn scaleBy(o: gom.Obj, k: f64) void {
        getRadius(o).* *= k;
    }
};

/// Knows neither class.
fn doubleAll(r: *const gom.Registry, objects: []const gom.Obj) !f64 {
    var total: f64 = 0;
    for (objects) |o| {
        const shape = gom.Dyn(Shape).of(r, o) orelse continue;
        try shape.call(.scale, .{2});
        total += try shape.call(.area, .{});
    }
    return total;
}

test "an interface, had by a Zig class and one made at run time" {
    var r: gom.Registry = .{};
    defer r.deinit(al);
    var b: gom.Builder = .init(al);
    defer b.deinit();

    const d = b.addClass("Disc", .none);
    d.addField(newField(f64, .{ .name = "radius", .default = 1 }));
    d.addInterface(Shape, .{ .area = disc.getArea, .scale = disc.scaleBy });
    try b.finalize(&r);
    disc.registry = &r;

    const square = try r.create(al, try r.class(al, Square));
    defer r.destroy(al, square);
    const round = try r.create(al, b.getId(d));
    defer r.destroy(al, round);

    try expectEqual(16 + 12, try doubleAll(&r, &.{ square, round }));
}

test "an interface made at run time too" {
    var r: gom.Registry = .{};
    defer r.deinit(al);
    var b: gom.Builder = .init(al);
    defer b.deinit();

    const shape = b.addInterface("Sized");
    shape.addFn(newFn(.{ .name = "area", .return_type = f64 }));
    shape.addFn(newFn(.{ .name = "scale", .param_types = .{f64} }));

    const d = b.addClass("Disc", .none);
    d.addField(newField(f64, .{ .name = "radius", .default = 1 }));
    d.addInterface(shape, .{ .area = disc.getArea, .scale = disc.scaleBy });
    const coin = b.addClass("Coin", d.type); // has it from Disc
    try b.finalize(&r);
    disc.registry = &r;

    const c = try r.create(al, b.getId(coin));
    defer r.destroy(al, c);
    var area: f64 = 0;
    try gom.fns.callInterface(&r, c, b.getId(shape), "area", &.{}, &.{}, &area);
    try expectEqual(3, area);
}

// ---------------------------------------------------------------- errors

test "an error from finalize says where, and the table is as it was" {
    var r: gom.Registry = .{};
    defer r.deinit(al);
    var b: gom.Builder = .init(al);
    defer b.deinit();

    const d = b.addClass("Disc", .none);
    d.addField(newField(f64, .{ .name = "radius" }));
    d.addInterface(Shape, .{ .area = disc.getArea }); // no scale

    try std.testing.expectError(error.MissingFunction, b.finalize(&r));
    try std.testing.expectEqualStrings("Disc", b.problem.?.type);
    try std.testing.expectEqualStrings("scale", b.problem.?.field);
    try expectEqual(0, r.count());
}

// ---------------------------------------------------------- compile time

/// The same steps while compiling: a constant, in the program's own table.
const parts = blk: {
    var b: gom.Builder = .{};
    const gear = b.addClass("Gear", .none);
    gear.addField(newField(u32, .{ .name = "teeth", .default = 12 }));
    const lid = b.addClass("Lid", .of(Square)); // a Shape, as Square is
    lid.addField(newField(f64, .{ .name = "lip" }));
    const d = b.addClass("Disc", .none);
    d.addField(newField(f64, .{ .name = "radius", .default = 1 }));
    d.addInterface(Shape, .{ .area = disc.getArea, .scale = disc.scaleBy });
    break :blk b.makeGroup();
};
const Types = gom.Static(.{ Square, parts });

test "the same steps at compile time" {
    var r = Types.registry();
    defer r.deinit(al);
    disc.registry = &r;
    var objects: [3]gom.Obj = undefined;
    inline for (&objects, .{ "Gear", "Lid", "Disc" }) |*o, name| o.* = try r.create(al, comptime Types.id(parts.get(name)));
    defer for (objects) |o| r.destroy(al, o);
    try expectEqual(16 + 12, try doubleAll(&r, &objects));
}
