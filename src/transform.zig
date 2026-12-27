// SPDX-License-Identifier: MIT
// Copyright (c) 2026 the Graven authors. MIT-licensed, as Zig's runtime is (Mnemopyx, 2026-12-19): see LICENSE.

//! Transformation matrices as types (Mnemopyx, 2026-12-27: "I'd like to
//! bring transformation matrices into the GOM as types", "2D and 3D
//! matrices as types"): points, directions and affine transforms, in the
//! plane and in space.
//!
//! - A **point** is a place: its coordinates are lengths, each in the unit
//!   it was given in. A **direction** has numbers only. A transform moves
//!   a point; a direction it turns and scales, never moves.
//! - A **transform** is the matrix read as it is drawn: where the x axis
//!   goes, where the y axis goes (and z), and where the origin goes, `at`.
//!   So its move carries units and the rest cannot. A plane in space with
//!   an origin and axes is a `Transform3` as it stands.
//! - `a.mul(b)` is the matrix product `a * b`: **`b` first, then `a`**,
//!   as in `translate(60 mm, 0 mm) * rotate(30°)`, turned, then moved.
//! - Counter-clockwise angles; in space, right-handed about the axis.
//!
//! The types are the stored and the scripted form alike: plain extern
//! structs, their fields named in the type table. Work over many points
//! takes the numbers out once (`numbers`), in the unit it works in.
//!
//! A transform is a result: where an object was turned by a typed angle,
//! it is the angle that is kept, and the transform made from it.

const std = @import("std");
const units = @import("units.zig");
const Length = units.Length;
const Angle = units.Angle;
const Unit = units.Unit;

/// `x` in `u`. Every unit a Length can hold converts to every other.
fn num(x: Length, u: Unit) f64 {
    if (x.unit == u) return x.v;
    return x.in(u) catch std.math.nan(f64);
}

fn rad(a: Angle) f64 {
    return a.in(units.rad) catch std.math.nan(f64);
}

/// cos and sin, exact at the quarter turns.
fn turnOf(a: Angle) [2]f64 {
    const d = a.in(units.deg) catch return .{ std.math.nan(f64), std.math.nan(f64) };
    const q = d / 90;
    if (q == @round(q)) return switch (@as(u2, @trunc(@mod(q, 4)))) {
        0 => .{ 1, 0 },
        1 => .{ 0, 1 },
        2 => .{ -1, 0 },
        3 => .{ 0, -1 },
    };
    const r = rad(a);
    return .{ @cos(r), @sin(r) };
}

/// The names of the axes of `n` dimensions.
const axes = [_][]const u8{ "x", "y", "z" };

fn PointOf(comptime n: usize) type {
    return if (n == 2) Point2 else Point3;
}
fn DirectionOf(comptime n: usize) type {
    return if (n == 2) Direction2 else Direction3;
}
fn TransformOf(comptime n: usize) type {
    return if (n == 2) Transform2 else Transform3;
}

/// What points of either kind do.
fn PointMethods(comptime n: usize) type {
    return struct {
        const P = PointOf(n);
        /// The point at `v`, in `u`.
        pub fn of(v: [n]f64, u: Unit) P {
            var p: P = undefined;
            inline for (axes[0..n], v) |k, c| @field(p, k) = .of(c, u);
            return p;
        }
        /// Its coordinates, in `u`.
        pub fn in(p: P, u: Unit) [n]f64 {
            var v: [n]f64 = undefined;
            inline for (axes[0..n], 0..) |k, i| v[i] = num(@field(p, k), u);
            return v;
        }
        pub fn finite(p: P) bool {
            inline for (axes[0..n]) |k| if (!std.math.isFinite(num(@field(p, k), units.m))) return false;
            return true;
        }
    };
}

/// A place in the plane.
pub const Point2 = extern struct {
    x: Length = .{ .unit = units.mm },
    y: Length = .{ .unit = units.mm },

    const methods = PointMethods(2);
    pub const of = methods.of;
    pub const in = methods.in;
    pub const finite = methods.finite;
};

/// A place in space.
pub const Point3 = extern struct {
    x: Length = .{ .unit = units.mm },
    y: Length = .{ .unit = units.mm },
    z: Length = .{ .unit = units.mm },

    const methods = PointMethods(3);
    pub const of = methods.of;
    pub const in = methods.in;
    pub const finite = methods.finite;
};

/// What directions of either kind do.
fn DirectionMethods(comptime n: usize) type {
    return struct {
        const D = DirectionOf(n);
        pub fn of(v: [n]f64) D {
            var d: D = undefined;
            inline for (axes[0..n], v) |k, c| @field(d, k) = c;
            return d;
        }
        pub fn array(d: D) [n]f64 {
            var v: [n]f64 = undefined;
            inline for (axes[0..n], 0..) |k, i| v[i] = @field(d, k);
            return v;
        }
        pub fn dot(a: D, b: D) f64 {
            var s: f64 = 0;
            for (array(a), array(b)) |p, q| s += p * q;
            return s;
        }
        pub fn length(a: D) f64 {
            return @sqrt(dot(a, a));
        }
        /// The same way, 1 long; null for one that points nowhere.
        pub fn unit(a: D) ?D {
            const l = length(a);
            if (!(l > 1e-12) or !std.math.isFinite(l)) return null;
            var v = array(a);
            for (&v) |*c| c.* /= l;
            return of(v);
        }
    };
}

/// A direction in the plane: numbers, not a place.
pub const Direction2 = extern struct {
    x: f64 = 0,
    y: f64 = 0,

    const methods = DirectionMethods(2);
    pub const of = methods.of;
    pub const array = methods.array;
    pub const dot = methods.dot;
    pub const length = methods.length;
    pub const unit = methods.unit;
};

/// A direction in space.
pub const Direction3 = extern struct {
    x: f64 = 0,
    y: f64 = 0,
    z: f64 = 0,

    const methods = DirectionMethods(3);
    pub const of = methods.of;
    pub const array = methods.array;
    pub const dot = methods.dot;
    pub const length = methods.length;
    pub const unit = methods.unit;

    /// Square to both: x × y = z.
    pub fn cross(a: Direction3, b: Direction3) Direction3 {
        return .{ .x = a.y * b.z - a.z * b.y, .y = a.z * b.x - a.x * b.z, .z = a.x * b.y - a.y * b.x };
    }
};

/// What transforms of either kind do.
fn TransformMethods(comptime n: usize) type {
    return struct {
        const T = TransformOf(n);
        const P = PointOf(n);
        const D = DirectionOf(n);
        const L = if (n == 2) [2]Length else [3]Length;

        /// The matrix's columns: where each axis goes.
        fn cols(t: T) [n][n]f64 {
            var c: [n][n]f64 = undefined;
            inline for (axes[0..n], 0..) |k, i| c[i] = @field(t, k).array();
            return c;
        }
        fn made(c: [n][n]f64, at: P) T {
            var t: T = undefined;
            inline for (axes[0..n], 0..) |k, i| @field(t, k) = .of(c[i]);
            t.at = at;
            return t;
        }

        /// By its numbers: the columns one after the other, then the
        /// move, in `u`. (In the plane, the a b c d e f of SVG.)
        pub fn fromNumbers(v: [n * n + n]f64, u: Unit) T {
            var c: [n][n]f64 = undefined;
            for (&c, 0..) |*col, i| col.* = v[i * n ..][0..n].*;
            return made(c, .of(v[n * n ..][0..n].*, u));
        }
        /// Its numbers, the move in `u`: what work over many points uses.
        pub fn numbers(t: T, u: Unit) [n * n + n]f64 {
            var v: [n * n + n]f64 = undefined;
            for (cols(t), 0..) |col, i| v[i * n ..][0..n].* = col;
            v[n * n ..][0..n].* = t.at.in(u);
            return v;
        }

        /// `a * b`: `b` first, then `a`. The move is in `a`'s units.
        pub fn mul(a: T, b: T) T {
            var c: [n][n]f64 = undefined;
            inline for (axes[0..n], 0..) |k, i| c[i] = a.turn(@field(b, k)).array();
            return made(c, a.apply(b.at));
        }

        /// Where point `p` goes, in the units of the transform's move.
        pub fn apply(t: T, p: P) P {
            const c = cols(t);
            var out: P = undefined;
            inline for (axes[0..n], 0..) |k, i| {
                const u = @field(t.at, k).unit;
                var s = @field(t.at, k).v;
                inline for (axes[0..n], 0..) |j, col| s += c[col][i] * num(@field(p, j), u);
                @field(out, k) = .{ .v = s, .unit = u };
            }
            return out;
        }

        /// Where direction `d` points then: turned and scaled, not moved.
        pub fn turn(t: T, d: D) D {
            const c = cols(t);
            const v = d.array();
            var out: [n]f64 = @splat(0);
            for (&out, 0..) |*o, i| {
                for (0..n) |col| o.* += c[col][i] * v[col];
            }
            return .of(out);
        }

        /// How much it scales areas (in space, volumes): below 0 where it
        /// mirrors, 0 where it flattens.
        pub fn det(t: T) f64 {
            if (n == 2) return t.x.x * t.y.y - t.x.y * t.y.x;
            return t.x.cross(t.y).dot(t.z);
        }

        /// The transform that undoes it, or null for one that flattens.
        pub fn inverse(t: T) ?T {
            const d = det(t);
            // Beside its own size, so that a small scale is no flattening.
            var size: f64 = 1;
            inline for (axes[0..n]) |k| size *= @field(t, k).length();
            if (!std.math.isFinite(d) or !(@abs(d) > 1e-12 * size)) return null;
            var out: T = undefined;
            if (n == 2) {
                out = .{ .x = .of(.{ t.y.y / d, -t.x.y / d }), .y = .of(.{ -t.y.x / d, t.x.x / d }) };
            } else {
                // Its rows are the cross products of the columns.
                const r = [3][3]f64{ t.y.cross(t.z).array(), t.z.cross(t.x).array(), t.x.cross(t.y).array() };
                var c: [n][n]f64 = undefined;
                for (0..n) |i| for (0..n) |j| {
                    c[i][j] = r[j][i] / d;
                };
                out = made(c, .{});
            }
            // Moved back by where the origin went, in the same units.
            const back = blk: {
                var x = out;
                inline for (axes[0..n]) |k| @field(x.at, k) = .{ .v = 0, .unit = @field(t.at, k).unit };
                break :blk x.apply(t.at);
            };
            inline for (axes[0..n]) |k| @field(out.at, k) = .{ .v = 0 - @field(back, k).v, .unit = @field(back, k).unit };
            return out;
        }

        /// `t` about `p` instead of about the origin: `p` stays put.
        pub fn about(t: T, p: P) T {
            const to = moveTo(p);
            const from = to.inverse().?;
            return to.mul(t).mul(from);
        }

        fn moveTo(p: P) T {
            return .{ .at = p };
        }

        /// Whether it is one to use: finite, and not flattening.
        pub fn valid(t: T) bool {
            return t.at.finite() and inverse(t) != null;
        }

        /// Whether it turns and moves only: the axes 1 long, square to
        /// each other and not mirrored, to within `tol`.
        pub fn rigid(t: T, tol: f64) bool {
            inline for (axes[0..n], 0..) |k, i| {
                if (!(@abs(@field(t, k).length() - 1) <= tol)) return false;
                inline for (axes[0..i]) |j| if (!(@abs(@field(t, k).dot(@field(t, j))) <= tol)) return false;
            }
            return det(t) > 0;
        }

        /// The same map to within `tol` (the move compared in metres,
        /// whatever units either has).
        pub fn eql(a: T, b: T, tol: f64) bool {
            for (numbers(a, units.m), numbers(b, units.m)) |x, y| if (!(@abs(x - y) <= tol)) return false;
            return true;
        }
    };
}

/// An affine transform of the plane: x' = x.x·px + y.x·py + at.x,
/// y' = x.y·px + y.y·py + at.y.
pub const Transform2 = extern struct {
    /// Where the x axis goes, and the y axis: the matrix's columns.
    x: Direction2 = .{ .x = 1 },
    y: Direction2 = .{ .y = 1 },
    /// Where the origin goes.
    at: Point2 = .{},

    pub const identity: Transform2 = .{};
    const methods = TransformMethods(2);
    pub const fromNumbers = methods.fromNumbers;
    pub const numbers = methods.numbers;
    pub const mul = methods.mul;
    pub const apply = methods.apply;
    pub const turn = methods.turn;
    pub const det = methods.det;
    pub const inverse = methods.inverse;
    pub const about = methods.about;
    pub const valid = methods.valid;
    pub const rigid = methods.rigid;
    pub const eql = methods.eql;

    pub fn translate(x: Length, y: Length) Transform2 {
        return .{ .at = .{ .x = x, .y = y } };
    }
    /// Counter-clockwise (y up).
    pub fn rotate(a: Angle) Transform2 {
        const c, const s = turnOf(a);
        return .{ .x = .{ .x = c, .y = s }, .y = .{ .x = 0 - s, .y = c } };
    }
    pub fn scale(sx: f64, sy: f64) Transform2 {
        return .{ .x = .{ .x = sx }, .y = .{ .y = sy } };
    }
    /// x leaning by tan(ax) for each unit of y, y by tan(ay) for each of x.
    pub fn skew(ax: Angle, ay: Angle) Transform2 {
        return .{ .x = .{ .x = 1, .y = @tan(rad(ay)) }, .y = .{ .x = @tan(rad(ax)), .y = 1 } };
    }
    /// The same in space, z left as it is.
    pub fn in3(t: Transform2) Transform3 {
        return .{
            .x = .{ .x = t.x.x, .y = t.x.y },
            .y = .{ .x = t.y.x, .y = t.y.y },
            .at = .{ .x = t.at.x, .y = t.at.y, .z = .{ .v = 0, .unit = t.at.x.unit } },
        };
    }
};

/// An affine transform of space; with axes 1 long and square to each
/// other, a place to stand: an origin and three axes.
pub const Transform3 = extern struct {
    /// Where the axes go: the matrix's columns.
    x: Direction3 = .{ .x = 1 },
    y: Direction3 = .{ .y = 1 },
    z: Direction3 = .{ .z = 1 },
    /// Where the origin goes.
    at: Point3 = .{},

    pub const identity: Transform3 = .{};
    const methods = TransformMethods(3);
    pub const fromNumbers = methods.fromNumbers;
    pub const numbers = methods.numbers;
    pub const mul = methods.mul;
    pub const apply = methods.apply;
    pub const turn = methods.turn;
    pub const det = methods.det;
    pub const inverse = methods.inverse;
    pub const about = methods.about;
    pub const valid = methods.valid;
    pub const rigid = methods.rigid;
    pub const eql = methods.eql;

    pub fn translate(x: Length, y: Length, z: Length) Transform3 {
        return .{ .at = .{ .x = x, .y = y, .z = z } };
    }
    /// About `axis` through the origin, right-handed; null for an axis
    /// that points nowhere.
    pub fn rotate(axis: Direction3, a: Angle) ?Transform3 {
        const u = axis.unit() orelse return null;
        const c, const s = turnOf(a);
        const k = 1 - c;
        return .{
            .x = .{ .x = c + u.x * u.x * k, .y = u.y * u.x * k + u.z * s, .z = u.z * u.x * k - u.y * s },
            .y = .{ .x = u.x * u.y * k - u.z * s, .y = c + u.y * u.y * k, .z = u.z * u.y * k + u.x * s },
            .z = .{ .x = u.x * u.z * k + u.y * s, .y = u.y * u.z * k - u.x * s, .z = c + u.z * u.z * k },
        };
    }
    pub fn scale(sx: f64, sy: f64, sz: f64) Transform3 {
        return .{ .x = .{ .x = sx }, .y = .{ .y = sy }, .z = .{ .z = sz } };
    }
    /// Standing at `at` with x along `along` and z along `up`, both made
    /// 1 long, `along` made square to `up`; null where they are one line.
    pub fn frame(at: Point3, along: Direction3, up: Direction3) ?Transform3 {
        const z = up.unit() orelse return null;
        const y = z.cross(along.unit() orelse return null).unit() orelse return null;
        return .{ .x = y.cross(z), .y = y, .z = z, .at = at };
    }
};

// ----------------------------------------------------------------- tests

const testing = std.testing;
const mm = units.mm;

fn nearAll(want: []const f64, got: []const f64) !void {
    for (want, got) |w, g| try testing.expectApproxEqAbs(w, g, 1e-9);
}

test "in the plane: the right one first, points moved, directions not" {
    const t = Transform2.translate(.of(60, mm), .of(0, mm)).mul(.rotate(.of(90, units.deg)));
    try nearAll(&.{ 60, 10 }, &t.apply(.of(.{ 10, 0 }, mm)).in(mm));
    // The other way round it is turned about the origin after its move.
    const o = Transform2.rotate(.of(90, units.deg)).mul(.translate(.of(60, mm), .of(0, mm)));
    try nearAll(&.{ 0, 70 }, &o.apply(.of(.{ 10, 0 }, mm)).in(mm));
    try nearAll(&.{ 0, 1 }, &t.turn(.{ .x = 1 }).array());
    // Quarter turns are exact.
    try testing.expectEqual([6]f64{ 0, 1, -1, 0, 60, 0 }, t.numbers(mm));
}

test "lengths keep their units: a move in inches over points in millimetres" {
    const t = Transform2.translate(.of(1, units.inch), .of(0, mm));
    const p = t.apply(.of(.{ 25.4, 3 }, mm));
    try testing.expectEqual(units.inch, p.x.unit);
    try testing.expectApproxEqAbs(@as(f64, 2), p.x.v, 1e-12);
    try testing.expectEqual(mm, p.y.unit);
    try nearAll(&.{ 50.8, 3 }, &p.in(mm));
}

test "undone, about a point, mirrored, flattened" {
    const t = Transform2.translate(.of(3, mm), .of(-7, mm)).mul(.rotate(.of(30, units.deg))).mul(.skew(.of(20, units.deg), .of(0, units.deg))).mul(.scale(2, -0.5));
    try testing.expect(t.mul(t.inverse().?).eql(.identity, 1e-12));
    try testing.expect(t.inverse().?.mul(t).eql(.identity, 1e-12));
    try testing.expectApproxEqAbs(@as(f64, -1), t.det(), 1e-12);
    const p: Point2 = .of(.{ 5, 6 }, mm);
    try nearAll(&.{ 5, 6 }, &Transform2.rotate(.of(77, units.deg)).about(p).apply(p).in(mm));
    try testing.expect(Transform2.scale(1, 0).inverse() == null);
    try testing.expect(!Transform2.scale(1, 0).valid());
    // Small is not flat.
    try testing.expect(Transform2.scale(1e-8, 1e-8).inverse() != null);
}

test "made at compile time" {
    const t: Transform3 = comptime .translate(.of(1, units.inch), .of(0, mm), .of(8, mm));
    try testing.expectEqual(units.inch, t.at.x.unit);
}

test "in space: right-handed turns, undone, frames" {
    const q = Transform3.rotate(.{ .z = 2 }, .of(90, units.deg)).?;
    try nearAll(&.{ 0, 1, 0 }, &q.turn(.{ .x = 1 }).array());
    const x = Transform3.rotate(.{ .x = 1 }, .of(90, units.deg)).?;
    try nearAll(&.{ 0, 0, 1 }, &x.turn(.{ .y = 1 }).array());
    // x first, then z.
    try nearAll(&.{ 0, 0, 1 }, &q.mul(x).turn(.{ .y = 1 }).array());
    try nearAll(&.{ -1, 0, 0 }, &x.mul(q).mul(q).turn(.{ .x = 1 }).array());
    const t = Transform3.translate(.of(1, mm), .of(2, units.cm), .of(3, mm)).mul(Transform3.rotate(.{ .x = 1, .y = 2, .z = -3 }, .of(41, units.deg)).?).mul(.scale(1, 2, 3));
    try testing.expect(t.mul(t.inverse().?).eql(.identity, 1e-12));
    try testing.expectApproxEqAbs(@as(f64, 6), t.det(), 1e-12);
    try testing.expect(!t.rigid(1e-9));
    const f = Transform3.frame(.of(.{ 0, 0, 8 }, mm), .{ .x = 1, .z = 1 }, .{ .z = 5 }).?;
    try testing.expect(f.rigid(1e-12));
    try nearAll(&.{ 1, 0, 0, 0, 1, 0, 0, 0, 1, 0, 0, 8 }, &f.numbers(mm));
    try testing.expect(Transform3.frame(.{}, .{ .z = 1 }, .{ .z = 1 }) == null);
    // The plane's is the same map in space.
    const p2 = Transform2.translate(.of(4, mm), .of(5, mm)).mul(.rotate(.of(30, units.deg)));
    const flat = p2.apply(.of(.{ 7, 8 }, mm)).in(mm);
    const p3 = p2.in3().apply(.of(.{ 7, 8, 9 }, mm)).in(mm);
    try nearAll(&.{ flat[0], flat[1], 9 }, &p3);
}

const Holder = struct {
    pub const _class = .{};
    place: Transform3 = .{},
    moved: Transform2 = .{},
};

test "in files and in the type table: axes and lengths by name" {
    const model = @import("model.zig");
    const serial = @import("serial.zig");
    const al = testing.allocator;
    const S = model.Static(.{Holder});
    var r: model.Registry = .{};
    defer r.deinit(al);
    try S.register(&r, al);
    const h = try S.create(&r, al, Holder);
    defer r.destroy(al, h);
    S.partAs(&r, Holder, h).?.* = .{
        .place = Transform3.frame(.of(.{ 1, 2, 0.5 }, units.inch), .{ .y = 1 }, .{ .x = 1 }).?,
        .moved = .rotate(.of(30, units.deg)),
    };
    var buf: std.Io.Writer.Allocating = .init(al);
    defer buf.deinit();
    try serial.writeJson(&r, al, &.{h}, &buf.writer);

    var r2: model.Registry = .{};
    defer r2.deinit(al);
    try S.register(&r2, al);
    var data: std.heap.ArenaAllocator = .init(al);
    defer data.deinit();
    const tree = try serial.read(&r2, al, data.allocator(), buf.written());
    defer tree.deinit(&r2, al);
    const back = S.partAs(&r2, Holder, tree.roots[0]).?;
    try testing.expectEqual(S.partAs(&r, Holder, h).?.*, back.*);
}
