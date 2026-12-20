// SPDX-License-Identifier: MIT
//! The whole Zig side of the calculator's functions: std.math, exposed.
//! `_fns = .all` opts the namespace in; generic functions are
//! instantiated at `f64` by `at`; Zig builtins (`@sin`) and the
//! functions taking a type first get one-liners; constants come as they are.

const std = @import("std");
const at = @import("gom4z").fns.at;

pub const _fns = .all;

pub const pi = std.math.pi;
pub const e = std.math.e;
pub const tau = std.math.tau;
pub const phi = std.math.phi;

pub const sqrt = at(std.math.sqrt, .{f64});
pub const cbrt = at(std.math.cbrt, .{f64});
pub fn exp(x: f64) f64 {
    return @exp(x);
}
pub fn ln(x: f64) f64 {
    return @log(x);
}
pub const log2 = at(std.math.log2, .{f64});
pub const log10 = at(std.math.log10, .{f64});
pub fn sin(x: f64) f64 {
    return @sin(x);
}
pub fn cos(x: f64) f64 {
    return @cos(x);
}
pub fn tan(x: f64) f64 {
    return @tan(x);
}
pub const asin = at(std.math.asin, .{f64});
pub const acos = at(std.math.acos, .{f64});
pub const atan = at(std.math.atan, .{f64});
pub const atan2 = at(std.math.atan2, .{ f64, f64 });
pub const sinh = at(std.math.sinh, .{f64});
pub const cosh = at(std.math.cosh, .{f64});
pub const tanh = at(std.math.tanh, .{f64});
pub const hypot = at(std.math.hypot, .{ f64, f64 });
pub fn floor(x: f64) f64 {
    return @floor(x);
}
pub fn ceil(x: f64) f64 {
    return @ceil(x);
}
pub fn round(x: f64) f64 {
    return @round(x);
}
pub fn abs(x: f64) f64 {
    return @abs(x);
}
pub const deg = at(std.math.radiansToDegrees, .{f64});
pub const rad = at(std.math.degreesToRadians, .{f64});

pub fn pow(x: f64, y: f64) f64 {
    return std.math.pow(f64, x, y);
}
pub fn log(base: f64, x: f64) f64 {
    return std.math.log(f64, base, x);
}
pub fn min(a: f64, b: f64) f64 {
    return @min(a, b);
}
pub fn max(a: f64, b: f64) f64 {
    return @max(a, b);
}
/// Integer functions: the calculator converts whole numbers to them.
pub fn gcd(a: u64, b: u64) u64 {
    return std.math.gcd(a, b);
}
pub fn fact(n: u64) !u64 {
    var r: u64 = 1;
    for (2..n + 1) |i| r = try std.math.mul(u64, r, i);
    return r;
}
pub fn isPrime(n: u64) bool {
    if (n < 2) return false;
    var d: u64 = 2;
    while (d * d <= n) : (d += 1) if (n % d == 0) return false;
    return true;
}
