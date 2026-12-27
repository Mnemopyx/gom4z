// SPDX-License-Identifier: MIT
// Copyright (c) 2026 the Graven authors. MIT-licensed, as Zig's runtime is (Mnemopyx, 2026-12-19): see LICENSE.

//! Units: an optional layer over `f64` (Mnemopyx, 2026-12-20).
//!
//! - **A unit is a type of its own**, not a value in an enum: millimetre,
//!   inch and degree are each declared, with what one of them is worth in
//!   coherent SI (Numbat's `unit inch: Length = 2.54 cm`). New ones are
//!   declared at run time (`declare`), by extensions and users alike.
//! - **Length, Angle … are interfaces a unit implements.** An interface
//!   has dimension exponents underneath (the seven SI bases and angle, its
//!   own dimension with honest exponents), so `Length × Length` is an
//!   `Area` and `Length / Time` a `Speed` without anyone declaring it.
//!   Interfaces with the same exponents stay apart by name: a unit that
//!   declares one (joule: energy) is refused by another (torque); a unit
//!   that declares none (N·m as a product) fits either.
//! - **A value keeps the unit it was given** (`Quantity`: the number and
//!   its unit): `1 in` stays exactly 1 in. It is converted only when it is
//!   combined, shown in another unit or read in a working unit (`in`).
//! - **Results:** `+`, `-` and comparisons convert the right side to the
//!   left's unit (`20 mm + 1 in = 45.4 mm`); `*` and `/` convert a right
//!   factor sharing a dimension with a left one to the left's unit
//!   (`20 mm * 1 in = 508 mm²`) and keep the others as written
//!   (`300 mm / 2 min = 150 mm/min`). A unit made so (`mm²`, `mm/min`) is
//!   itself a unit, made the first time it is needed.
//! - **STEP's units are always there** (Mnemopyx, 2026-12-20): the SI
//!   units with their 24 prefixes (`km`, `µm`, `ms`, …: prefixes apply
//!   only to units marked SI, never by guessing: `mm` is a millimetre,
//!   `min` a minute, `mil` a thousandth of an inch), inch, foot, yard,
//!   mile, mil, microinch, degree, plus point, pica, percent, minute and
//!   hour. No unit's size depends on context (a layout's `u`, a font's em):
//!   such a size is a value a formula reads (Mnemopyx, 2026-12-20:
//!   "scaling is code").
//! - **Saved** as the number and its unit's symbol (`Quantity.File`), so a
//!   file names every unit it uses and another program reads it with no
//!   table of ids.

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Error = error{ DimensionMismatch, UnknownUnit, BadNumber, TooManyUnits, OutOfMemory };

// ---------------------------------------------------------------- dimensions

/// Exponents of the seven SI base dimensions and angle, packed in one
/// word: it compares and hashes as a `u64`.
pub const Dim = packed struct(u64) {
    m: i8 = 0,
    kg: i8 = 0,
    s: i8 = 0,
    A: i8 = 0,
    K: i8 = 0,
    mol: i8 = 0,
    cd: i8 = 0,
    angle: i8 = 0,

    pub const none: Dim = .{};
    const names = [_][]const u8{ "m", "kg", "s", "A", "K", "mol", "cd", "angle" };

    pub fn eql(a: Dim, b: Dim) bool {
        return @as(u64, @bitCast(a)) == @as(u64, @bitCast(b));
    }
    pub fn plus(a: Dim, b: Dim) Dim {
        var r: Dim = .{};
        inline for (names) |n| @field(r, n) = @field(a, n) + @field(b, n);
        return r;
    }
    pub fn times(a: Dim, k: i8) Dim {
        var r: Dim = .{};
        inline for (names) |n| @field(r, n) = @field(a, n) * k;
        return r;
    }
    pub fn minus(a: Dim, b: Dim) Dim {
        return a.plus(b.times(-1));
    }
    pub fn isNone(a: Dim) bool {
        return a.eql(.none);
    }
};

// ---------------------------------------------------------------- interfaces

/// An interface a unit implements: a name over dimension exponents.
pub const Iface = enum(u32) {
    ratio,
    length,
    mass,
    time,
    current,
    temperature,
    amount,
    luminous_intensity,
    angle,
    solid_angle,
    area,
    volume,
    speed,
    acceleration,
    frequency,
    angular_speed,
    force,
    pressure,
    energy,
    torque,
    power,
    charge,
    voltage,
    resistance,
    capacitance,
    conductance,
    magnetic_flux,
    flux_density,
    inductance,
    luminous_flux,
    illuminance,
    density,
    _,

    pub fn def(i: Iface) IfaceDef {
        return ifaces.get(@intFromEnum(i)).*;
    }
    pub fn dim(i: Iface) Dim {
        return i.def().dim;
    }
    pub fn name(i: Iface) []const u8 {
        return i.def().name;
    }
};

pub const IfaceDef = struct { name: []const u8, dim: Dim };

const L: Dim = .{ .m = 1 };
const M: Dim = .{ .kg = 1 };
const T: Dim = .{ .s = 1 };
const I: Dim = .{ .A = 1 };
const force_dim: Dim = .{ .kg = 1, .m = 1, .s = -2 };
const energy_dim: Dim = .{ .kg = 1, .m = 2, .s = -2 };
const power_dim: Dim = .{ .kg = 1, .m = 2, .s = -3 };
const voltage_dim: Dim = .{ .kg = 1, .m = 2, .s = -3, .A = -1 };

const builtin_ifaces = [_]IfaceDef{
    .{ .name = "Ratio", .dim = .none },
    .{ .name = "Length", .dim = L },
    .{ .name = "Mass", .dim = M },
    .{ .name = "Time", .dim = T },
    .{ .name = "Current", .dim = I },
    .{ .name = "Temperature", .dim = .{ .K = 1 } },
    .{ .name = "Amount", .dim = .{ .mol = 1 } },
    .{ .name = "LuminousIntensity", .dim = .{ .cd = 1 } },
    .{ .name = "Angle", .dim = .{ .angle = 1 } },
    .{ .name = "SolidAngle", .dim = .{ .angle = 2 } },
    .{ .name = "Area", .dim = .{ .m = 2 } },
    .{ .name = "Volume", .dim = .{ .m = 3 } },
    .{ .name = "Speed", .dim = .{ .m = 1, .s = -1 } },
    .{ .name = "Acceleration", .dim = .{ .m = 1, .s = -2 } },
    .{ .name = "Frequency", .dim = .{ .s = -1 } },
    .{ .name = "AngularSpeed", .dim = .{ .angle = 1, .s = -1 } },
    .{ .name = "Force", .dim = force_dim },
    .{ .name = "Pressure", .dim = .{ .kg = 1, .m = -1, .s = -2 } },
    .{ .name = "Energy", .dim = energy_dim },
    .{ .name = "Torque", .dim = energy_dim },
    .{ .name = "Power", .dim = power_dim },
    .{ .name = "Charge", .dim = .{ .A = 1, .s = 1 } },
    .{ .name = "Voltage", .dim = voltage_dim },
    .{ .name = "Resistance", .dim = .{ .kg = 1, .m = 2, .s = -3, .A = -2 } },
    .{ .name = "Capacitance", .dim = .{ .kg = -1, .m = -2, .s = 4, .A = 2 } },
    .{ .name = "Conductance", .dim = .{ .kg = -1, .m = -2, .s = 3, .A = 2 } },
    .{ .name = "MagneticFlux", .dim = .{ .kg = 1, .m = 2, .s = -2, .A = -1 } },
    .{ .name = "FluxDensity", .dim = .{ .kg = 1, .s = -2, .A = -1 } },
    .{ .name = "Inductance", .dim = .{ .kg = 1, .m = 2, .s = -2, .A = -2 } },
    .{ .name = "LuminousFlux", .dim = .{ .cd = 1, .angle = 2 } },
    .{ .name = "Illuminance", .dim = .{ .cd = 1, .angle = 2, .m = -2 } },
    .{ .name = "Density", .dim = .{ .kg = 1, .m = -3 } },
};

/// Declares an interface at run time (an extension's): its name and
/// exponents. Declaring a name again with the same exponents returns it.
pub fn declareIface(name: []const u8, dim: Dim) Error!Iface {
    for (0..ifaces.len()) |i| if (std.mem.eql(u8, ifaces.get(i).name, name)) {
        const d = ifaces.get(i).*;
        return if (d.dim.eql(dim)) @enumFromInt(i) else error.DimensionMismatch;
    };
    lock();
    defer unlock();
    const owned = try gpa.dupe(u8, name);
    return @enumFromInt(try ifaces.append(.{ .name = owned, .dim = dim }));
}

pub fn ifaceByName(name: []const u8) ?Iface {
    for (0..ifaces.len()) |i| if (std.mem.eql(u8, ifaces.get(i).name, name)) return @enumFromInt(i);
    return null;
}

// ---------------------------------------------------------------- units

/// A unit: its declaration is at `def()`.
pub const Unit = enum(u32) {
    /// A plain number (dimensionless, factor 1).
    one,
    _,

    pub fn def(x: Unit) *const UnitDef {
        return units.get(@intFromEnum(x));
    }
    pub fn dim(x: Unit) Dim {
        return x.def().dim;
    }
    pub fn symbol(x: Unit) []const u8 {
        return x.def().symbol;
    }
    /// Whether a value in `u` may be used where `i` is wanted: the same
    /// exponents, and `u` declares no other interface.
    pub fn implements(x: Unit, i: Iface) bool {
        const d = x.def();
        if (!d.dim.eql(i.dim())) return false;
        return if (d.iface) |own| own == i else true;
    }
    /// The interface `u` declares, else the first built-in one with its
    /// exponents (what a pop-up of "units like this one" lists).
    pub fn iface(x: Unit) ?Iface {
        const d = x.def();
        if (d.iface) |i| return i;
        for (0..ifaces.len()) |i| if (ifaces.get(i).dim.eql(d.dim)) return @enumFromInt(i);
        return null;
    }
};

pub const Factor = struct { unit: Unit, exp: i8 };

pub const UnitDef = struct {
    /// "millimetre"; a made unit's is its symbol.
    name: []const u8,
    /// How it is printed: "mm", "in", "mm/min".
    symbol: []const u8,
    /// Other ways it may be typed: "″", "\"", "inch".
    aliases: []const []const u8 = &.{},
    dim: Dim,
    /// One of it in coherent SI (metres, kilograms, seconds, radians …).
    factor: f64,
    /// For affine units (°C, °F): SI = value × factor + offset.
    offset: f64 = 0,
    /// SI prefixes may be put in front of its symbol (m, g, s, rad …).
    si: bool = false,
    /// The interface it declares (nominal), if any.
    iface: ?Iface = null,
    /// A unit made from others (mm², mm/min): its factors; empty for a
    /// named unit.
    factors: []const Factor = &.{},
};

/// Built-in units, at fixed places so Zig can name them.
pub const mm: Unit = @enumFromInt(1);
pub const cm: Unit = @enumFromInt(2);
pub const m: Unit = @enumFromInt(3);
pub const km: Unit = @enumFromInt(4);
pub const um: Unit = @enumFromInt(5);
pub const inch: Unit = @enumFromInt(6);
pub const ft: Unit = @enumFromInt(7);
pub const yd: Unit = @enumFromInt(8);
pub const mi: Unit = @enumFromInt(9);
pub const mil: Unit = @enumFromInt(10);
pub const uin: Unit = @enumFromInt(11);
pub const pt: Unit = @enumFromInt(12);
pub const pc: Unit = @enumFromInt(13);
pub const deg: Unit = @enumFromInt(14);
pub const rad: Unit = @enumFromInt(15);
pub const mrad: Unit = @enumFromInt(16);
pub const urad: Unit = @enumFromInt(17);
pub const percent: Unit = @enumFromInt(18);
pub const g: Unit = @enumFromInt(19);
pub const kg: Unit = @enumFromInt(20);
pub const s: Unit = @enumFromInt(21);
pub const min: Unit = @enumFromInt(22);
pub const h: Unit = @enumFromInt(23);
/// Multiples of π radians: shown and typed as "π/2", "3π/4", "2π".
pub const pirad: Unit = blk: {
    for (builtin_units, 0..) |d, i| if (std.mem.eql(u8, d.name, "pi radian")) break :blk @enumFromInt(i);
    unreachable;
};

const pi = std.math.pi;

const builtin_units = [_]UnitDef{
    .{ .name = "one", .symbol = "", .dim = .none, .factor = 1 },
    .{ .name = "millimetre", .symbol = "mm", .dim = L, .factor = 1e-3 },
    .{ .name = "centimetre", .symbol = "cm", .dim = L, .factor = 1e-2 },
    .{ .name = "metre", .symbol = "m", .aliases = &.{ "metre", "meter" }, .dim = L, .factor = 1, .si = true },
    .{ .name = "kilometre", .symbol = "km", .dim = L, .factor = 1e3 },
    .{ .name = "micrometre", .symbol = "µm", .aliases = &.{"um"}, .dim = L, .factor = 1e-6 },
    .{ .name = "inch", .symbol = "in", .aliases = &.{ "″", "\"", "inch" }, .dim = L, .factor = 0.0254 },
    .{ .name = "foot", .symbol = "ft", .aliases = &.{ "′", "foot" }, .dim = L, .factor = 0.3048 },
    .{ .name = "yard", .symbol = "yd", .dim = L, .factor = 0.9144 },
    .{ .name = "mile", .symbol = "mi", .aliases = &.{"mile"}, .dim = L, .factor = 1609.344 },
    .{ .name = "mil", .symbol = "mil", .aliases = &.{"thou"}, .dim = L, .factor = 0.0254e-3 },
    .{ .name = "microinch", .symbol = "µin", .aliases = &.{"uin"}, .dim = L, .factor = 0.0254e-6 },
    .{ .name = "point", .symbol = "pt", .dim = L, .factor = 0.0254 / 72.0 },
    .{ .name = "pica", .symbol = "pc", .dim = L, .factor = 0.0254 / 6.0 },
    .{ .name = "degree", .symbol = "°", .aliases = &.{ "deg", "degree" }, .dim = .{ .angle = 1 }, .factor = pi / 180.0 },
    .{ .name = "radian", .symbol = "rad", .dim = .{ .angle = 1 }, .factor = 1, .si = true },
    .{ .name = "milliradian", .symbol = "mrad", .dim = .{ .angle = 1 }, .factor = 1e-3 },
    .{ .name = "microradian", .symbol = "µrad", .aliases = &.{"urad"}, .dim = .{ .angle = 1 }, .factor = 1e-6 },
    .{ .name = "percent", .symbol = "%", .aliases = &.{"percent"}, .dim = .none, .factor = 0.01 },
    .{ .name = "gram", .symbol = "g", .dim = M, .factor = 1e-3, .si = true },
    .{ .name = "kilogram", .symbol = "kg", .dim = M, .factor = 1 },
    .{ .name = "second", .symbol = "s", .aliases = &.{"sec"}, .dim = T, .factor = 1, .si = true },
    .{ .name = "minute", .symbol = "min", .dim = T, .factor = 60 },
    .{ .name = "hour", .symbol = "h", .aliases = &.{"hr"}, .dim = T, .factor = 3600 },
    // STEP's other SI units (si_unit_name), prefixes allowed.
    .{ .name = "ampere", .symbol = "A", .dim = I, .factor = 1, .si = true },
    .{ .name = "kelvin", .symbol = "K", .dim = .{ .K = 1 }, .factor = 1, .si = true },
    .{ .name = "mole", .symbol = "mol", .dim = .{ .mol = 1 }, .factor = 1, .si = true },
    .{ .name = "candela", .symbol = "cd", .dim = .{ .cd = 1 }, .factor = 1, .si = true },
    .{ .name = "steradian", .symbol = "sr", .dim = .{ .angle = 2 }, .factor = 1, .si = true },
    .{ .name = "hertz", .symbol = "Hz", .dim = .{ .s = -1 }, .factor = 1, .si = true, .iface = .frequency },
    .{ .name = "newton", .symbol = "N", .dim = force_dim, .factor = 1, .si = true },
    .{ .name = "pascal", .symbol = "Pa", .dim = .{ .kg = 1, .m = -1, .s = -2 }, .factor = 1, .si = true },
    .{ .name = "joule", .symbol = "J", .dim = energy_dim, .factor = 1, .si = true, .iface = .energy },
    .{ .name = "watt", .symbol = "W", .dim = power_dim, .factor = 1, .si = true },
    .{ .name = "coulomb", .symbol = "C", .dim = .{ .A = 1, .s = 1 }, .factor = 1, .si = true },
    .{ .name = "volt", .symbol = "V", .dim = voltage_dim, .factor = 1, .si = true },
    .{ .name = "farad", .symbol = "F", .dim = .{ .kg = -1, .m = -2, .s = 4, .A = 2 }, .factor = 1, .si = true },
    .{ .name = "ohm", .symbol = "Ω", .aliases = &.{"ohm"}, .dim = .{ .kg = 1, .m = 2, .s = -3, .A = -2 }, .factor = 1, .si = true },
    .{ .name = "siemens", .symbol = "S", .dim = .{ .kg = -1, .m = -2, .s = 3, .A = 2 }, .factor = 1, .si = true },
    .{ .name = "weber", .symbol = "Wb", .dim = .{ .kg = 1, .m = 2, .s = -2, .A = -1 }, .factor = 1, .si = true },
    .{ .name = "tesla", .symbol = "T", .dim = .{ .kg = 1, .s = -2, .A = -1 }, .factor = 1, .si = true },
    .{ .name = "henry", .symbol = "H", .dim = .{ .kg = 1, .m = 2, .s = -2, .A = -2 }, .factor = 1, .si = true },
    .{ .name = "degree Celsius", .symbol = "°C", .aliases = &.{"degC"}, .dim = .{ .K = 1 }, .factor = 1, .offset = 273.15 },
    .{ .name = "degree Fahrenheit", .symbol = "°F", .aliases = &.{"degF"}, .dim = .{ .K = 1 }, .factor = 5.0 / 9.0, .offset = 273.15 - 32.0 * 5.0 / 9.0 },
    .{ .name = "lumen", .symbol = "lm", .dim = .{ .cd = 1, .angle = 2 }, .factor = 1, .si = true },
    .{ .name = "lux", .symbol = "lx", .dim = .{ .cd = 1, .angle = 2, .m = -2 }, .factor = 1, .si = true },
    .{ .name = "becquerel", .symbol = "Bq", .dim = .{ .s = -1 }, .factor = 1, .si = true },
    .{ .name = "gray", .symbol = "Gy", .dim = .{ .m = 2, .s = -2 }, .factor = 1, .si = true },
    .{ .name = "sievert", .symbol = "Sv", .dim = .{ .m = 2, .s = -2 }, .factor = 1, .si = true },
    .{ .name = "litre", .symbol = "L", .aliases = &.{ "l", "litre", "liter" }, .dim = .{ .m = 3 }, .factor = 1e-3, .si = true },
    .{ .name = "turn", .symbol = "turn", .dim = .{ .angle = 1 }, .factor = 2 * pi },
    // Multiples of π radians (Mnemopyx, 2026-12-20): 0.5 πrad is shown
    // and typed as "π/2", so a radian angle is held exactly.
    .{ .name = "pi radian", .symbol = "πrad", .aliases = &.{ "pirad", "π rad", "pi rad" }, .dim = .{ .angle = 1 }, .factor = pi },
};

/// The 24 SI prefixes, longest symbol first where one is another's start.
const prefixes = [_]struct { sym: []const u8, f: f64 }{
    .{ .sym = "da", .f = 1e1 }, .{ .sym = "Q", .f = 1e30 },  .{ .sym = "R", .f = 1e27 },  .{ .sym = "Y", .f = 1e24 },
    .{ .sym = "Z", .f = 1e21 }, .{ .sym = "E", .f = 1e18 },  .{ .sym = "P", .f = 1e15 },  .{ .sym = "T", .f = 1e12 },
    .{ .sym = "G", .f = 1e9 },  .{ .sym = "M", .f = 1e6 },   .{ .sym = "k", .f = 1e3 },   .{ .sym = "h", .f = 1e2 },
    .{ .sym = "d", .f = 1e-1 }, .{ .sym = "c", .f = 1e-2 },  .{ .sym = "m", .f = 1e-3 },  .{ .sym = "µ", .f = 1e-6 },
    .{ .sym = "u", .f = 1e-6 }, .{ .sym = "n", .f = 1e-9 },  .{ .sym = "p", .f = 1e-12 }, .{ .sym = "f", .f = 1e-15 },
    .{ .sym = "a", .f = 1e-18 }, .{ .sym = "z", .f = 1e-21 }, .{ .sym = "y", .f = 1e-24 }, .{ .sym = "r", .f = 1e-27 },
    .{ .sym = "q", .f = 1e-30 },
};

/// Declares a unit at run time (an extension's or a user's: `unit hand:
/// Length = 4 in`). Its symbol must be new; aliases are optional.
pub fn declare(d: UnitDef) Error!Unit {
    if (lookup(d.symbol) != null) return error.DimensionMismatch;
    lock();
    defer unlock();
    var o = d;
    o.name = try gpa.dupe(u8, d.name);
    o.symbol = try gpa.dupe(u8, d.symbol);
    const al = try gpa.alloc([]const u8, d.aliases.len);
    for (d.aliases, al) |x, *y| y.* = try gpa.dupe(u8, x);
    o.aliases = al;
    o.factors = &.{};
    return @enumFromInt(try units.append(o));
}

/// A unit by symbol, alias or name, exactly (no prefixes).
pub fn lookup(sym: []const u8) ?Unit {
    for (1..units.len()) |i| {
        const d = units.get(i);
        if (std.mem.eql(u8, d.symbol, sym)) return @enumFromInt(i);
        for (d.aliases) |a| if (std.mem.eql(u8, a, sym)) return @enumFromInt(i);
    }
    for (1..units.len()) |i| if (std.mem.eql(u8, units.get(i).name, sym)) return @enumFromInt(i);
    return null;
}

/// A unit by symbol: exact first, then an SI prefix on a unit marked SI
/// (made the first time: `nm`, `kN`, `ms`).
pub fn bySymbol(sym: []const u8) Error!Unit {
    if (lookup(sym)) |x| return x;
    for (prefixes) |p| {
        if (sym.len <= p.sym.len or !std.mem.startsWith(u8, sym, p.sym)) continue;
        const base = lookup(sym[p.sym.len..]) orelse continue;
        const bd = base.def();
        if (!bd.si or !std.mem.eql(u8, bd.symbol, sym[p.sym.len..])) continue;
        lock();
        defer unlock();
        if (lookupLocked(sym)) |x| return x;
        const owned = try gpa.dupe(u8, sym);
        return @enumFromInt(try units.append(.{ .name = owned, .symbol = owned, .dim = bd.dim, .factor = p.f * bd.factor, .iface = bd.iface }));
    }
    return error.UnknownUnit;
}

fn lookupLocked(sym: []const u8) ?Unit {
    for (1..units.len()) |i| if (std.mem.eql(u8, units.get(i).symbol, sym)) return @enumFromInt(i);
    return null;
}

/// The units a pop-up beside a value of interface `i` lists: the named
/// built-in ones that implement it, in table order.
pub fn unitsOf(i: Iface, buf: []Unit) []Unit {
    var n: usize = 0;
    for (builtin_units, 0..) |_, k| {
        if (k == 0 or n == buf.len) continue;
        const x: Unit = @enumFromInt(k);
        if (x.implements(i)) {
            buf[n] = x;
            n += 1;
        }
    }
    return buf[0..n];
}

// ---------------------------------------------------------------- made units

/// The unit with these factors (after merging): one already made, a named
/// unit when it is a single factor to the first power, else a new one.
fn ofFactors(fs: []const Factor) Error!Unit {
    if (fs.len == 0) return .one;
    if (fs.len == 1 and fs[0].exp == 1) return fs[0].unit;
    for (0..units.len()) |i| if (units.get(i).factors.len == fs.len and sameFactors(units.get(i).factors, fs)) return @enumFromInt(i);
    lock();
    defer unlock();
    for (0..units.len()) |i| if (units.get(i).factors.len == fs.len and sameFactors(units.get(i).factors, fs)) return @enumFromInt(i);
    var dim: Dim = .none;
    var f: f64 = 1;
    for (fs) |x| {
        const d = x.unit.def();
        dim = dim.plus(d.dim.times(x.exp));
        f *= std.math.pow(f64, d.factor, @floatFromInt(x.exp));
    }
    const owned = try gpa.dupe(Factor, fs);
    const sym = try symbolOf(owned);
    return @enumFromInt(try units.append(.{ .name = sym, .symbol = sym, .dim = dim, .factor = f, .factors = owned }));
}

fn sameFactors(a: []const Factor, b: []const Factor) bool {
    for (a, b) |x, y| if (x.unit != y.unit or x.exp != y.exp) return false;
    return true;
}

/// "mm²", "mm/min", "N·m", "kg/m³", "1/s".
fn symbolOf(fs: []const Factor) Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    var any_pos = false;
    for (fs) |f| if (f.exp > 0) {
        if (any_pos) try out.appendSlice(gpa, "·");
        try out.appendSlice(gpa, f.unit.symbol());
        try power(&out, f.exp);
        any_pos = true;
    };
    var negs: usize = 0;
    for (fs) |f| {
        if (f.exp < 0) negs += 1;
    }
    if (negs > 0) {
        if (!any_pos) try out.appendSlice(gpa, "1");
        try out.appendSlice(gpa, "/");
        if (negs > 1) try out.appendSlice(gpa, "(");
        var first = true;
        for (fs) |f| if (f.exp < 0) {
            if (!first) try out.appendSlice(gpa, "·");
            try out.appendSlice(gpa, f.unit.symbol());
            try power(&out, -f.exp);
            first = false;
        };
        if (negs > 1) try out.appendSlice(gpa, ")");
    }
    return out.toOwnedSlice(gpa);
}

const supers = [_][]const u8{ "⁰", "¹", "²", "³", "⁴", "⁵", "⁶", "⁷", "⁸", "⁹" };

fn power(out: *std.ArrayList(u8), e: i8) Error!void {
    if (e == 1) return;
    var buf: [4]u8 = undefined;
    const t = std.fmt.bufPrint(&buf, "{d}", .{e}) catch unreachable;
    for (t) |c| try out.appendSlice(gpa, if (c == '-') "⁻" else supers[c - '0']);
}

/// A unit's factors: its own when made, else itself to the first power.
fn factorsOf(x: Unit, buf: *[1]Factor) []const Factor {
    const d = x.def();
    if (d.factors.len > 0) return d.factors;
    if (x == .one) return &.{};
    buf[0] = .{ .unit = x, .exp = 1 };
    return buf;
}

/// Multiplies `a`'s factors by `b`'s raised to `sign`, merging a factor of
/// `b` into one of `a` with the same unit, or the same dimension (it is
/// then converted: the scale it brings is returned).
fn combine(a: Unit, b: Unit, sign: i8, out: *std.ArrayList(Factor)) Error!f64 {
    var ba: [1]Factor = undefined;
    var bb: [1]Factor = undefined;
    try out.appendSlice(gpa, factorsOf(a, &ba));
    var scale: f64 = 1;
    for (factorsOf(b, &bb)) |fb| {
        const e = fb.exp * sign;
        const db = fb.unit.def();
        var merged = false;
        for (out.items) |*fa| {
            if (fa.unit == fb.unit) {
                fa.exp += e;
                merged = true;
                break;
            }
            const da = fa.unit.def();
            if (da.dim.eql(db.dim) and da.offset == 0 and db.offset == 0) {
                scale *= std.math.pow(f64, db.factor / da.factor, @floatFromInt(e));
                fa.exp += e;
                merged = true;
                break;
            }
        }
        if (!merged) try out.append(gpa, .{ .unit = fb.unit, .exp = e });
    }
    var i: usize = 0;
    while (i < out.items.len) {
        if (out.items[i].exp == 0) _ = out.orderedRemove(i) else i += 1;
    }
    return scale;
}

// ---------------------------------------------------------------- values

/// A number and the unit it was given in.
pub const Quantity = extern struct {
    v: f64,
    unit: Unit = .one,

    pub fn of(v: f64, unit: Unit) Quantity {
        return .{ .v = v, .unit = unit };
    }
    pub fn dim(q: Quantity) Dim {
        return q.unit.dim();
    }

    /// Its size in coherent SI.
    pub fn si(q: Quantity) Error!f64 {
        const d = q.unit.def();
        const f = try factorIn(q.unit);
        return q.v * f + d.offset;
    }

    /// The same quantity in `to` (`x -> in`).
    pub fn convert(q: Quantity, to: Unit) Error!Quantity {
        if (q.unit == to) return q;
        if (!q.dim().eql(to.dim())) return error.DimensionMismatch;
        const x = try q.si();
        return .{ .v = (x - to.def().offset) / try factorIn(to), .unit = to };
    }
    /// Its number in `to` (what geometry reads: `q.in(units.mm)`).
    pub fn in(q: Quantity, to: Unit) Error!f64 {
        return (try q.convert(to)).v;
    }

    /// `a + b` in `a`'s unit. For affine units the right side is taken as
    /// a difference (20 °C + 5 K = 25 °C).
    pub fn add(a: Quantity, b: Quantity) Error!Quantity {
        return .{ .v = a.v + try diffIn(b, a.unit), .unit = a.unit };
    }
    pub fn sub(a: Quantity, b: Quantity) Error!Quantity {
        return .{ .v = a.v - try diffIn(b, a.unit), .unit = a.unit };
    }
    pub fn neg(a: Quantity) Quantity {
        return .{ .v = -a.v, .unit = a.unit };
    }
    pub fn mul(a: Quantity, b: Quantity) Error!Quantity {
        return product(a, b, 1);
    }
    pub fn div(a: Quantity, b: Quantity) Error!Quantity {
        return product(a, b, -1);
    }
    pub fn scale(a: Quantity, k: f64) Quantity {
        return .{ .v = a.v * k, .unit = a.unit };
    }
    pub fn pow(a: Quantity, e: i8) Error!Quantity {
        if (e == 0) return .{ .v = 1, .unit = .one };
        var fs: std.ArrayList(Factor) = .empty;
        defer fs.deinit(gpa);
        var b1: [1]Factor = undefined;
        for (factorsOf(a.unit, &b1)) |f| try fs.append(gpa, .{ .unit = f.unit, .exp = f.exp * e });
        return .{ .v = std.math.pow(f64, a.v, @floatFromInt(e)), .unit = try ofFactors(fs.items) };
    }
    /// Compares in `a`'s unit.
    pub fn order(a: Quantity, b: Quantity) Error!std.math.Order {
        return std.math.order(a.v, try b.in(a.unit));
    }
    /// Whether `a` may be stored where interface `i` is wanted.
    pub fn fits(a: Quantity, i: Iface) bool {
        return a.unit.implements(i);
    }

    /// "25.4 mm", "45°", "120%", "150 mm/min": up to six significant
    /// digits, trailing zeros dropped.
    pub fn format(q: Quantity, buf: []u8) []const u8 {
        if (q.unit == pirad) return piText(q.v, buf);
        const n = number(q.v, buf);
        const sym = q.unit.symbol();
        if (sym.len == 0) return n;
        const tight = std.mem.startsWith(u8, sym, "°") or std.mem.eql(u8, sym, "%") or std.mem.eql(u8, sym, "″") or std.mem.eql(u8, sym, "′");
        const rest = buf[n.len..];
        const t = std.fmt.bufPrint(rest, "{s}{s}", .{ if (tight) "" else " ", sym }) catch return n;
        return buf[0 .. n.len + t.len];
    }

    /// "2 in", "2in", "25.4", "150 mm/min", "1.5 kN", "3 m^2", "-0.5mm".
    /// A bare number is in `default`.
    pub fn parse(text: []const u8, default: Unit) Error!Quantity {
        const t = std.mem.trim(u8, text, " \t");
        if (piParse(t)) |v| return .{ .v = v, .unit = pirad };
        var i: usize = 0;
        if (i < t.len and (t[i] == '-' or t[i] == '+')) i += 1;
        while (i < t.len and (std.ascii.isDigit(t[i]) or t[i] == '.')) i += 1;
        if (i < t.len and (t[i] == 'e' or t[i] == 'E') and i + 1 < t.len and (std.ascii.isDigit(t[i + 1]) or t[i + 1] == '-' or t[i + 1] == '+')) {
            i += 2;
            while (i < t.len and std.ascii.isDigit(t[i])) i += 1;
        }
        const v = std.fmt.parseFloat(f64, t[0..i]) catch return error.BadNumber;
        const rest = std.mem.trim(u8, t[i..], " \t");
        if (rest.len == 0) return .{ .v = v, .unit = default };
        return .{ .v = v, .unit = try parseUnit(rest) };
    }

    // GOM: saved as its number and its unit's symbol.
    pub const File = struct { v: f64 = 0, unit: []const u8 = "" };
    pub fn toFile(q: Quantity, _: Allocator) Allocator.Error!File {
        return .{ .v = q.v, .unit = q.unit.symbol() };
    }
    pub fn fromFile(f: File, _: Allocator) Error!Quantity {
        return .{ .v = f.v, .unit = if (f.unit.len == 0) .one else try parseUnit(f.unit) };
    }
};

fn factorIn(x: Unit) Error!f64 {
    const d = x.def();
    if (d.factors.len > 0) {
        var f: f64 = 1;
        for (d.factors) |k| f *= std.math.pow(f64, try factorIn(k.unit), @floatFromInt(k.exp));
        return f;
    }
    return d.factor;
}

/// `b` as a difference in unit `to` (offsets ignored).
fn diffIn(b: Quantity, to: Unit) Error!f64 {
    if (b.unit == to) return b.v;
    if (!b.dim().eql(to.dim())) return error.DimensionMismatch;
    return b.v * try factorIn(b.unit) / try factorIn(to);
}

fn product(a: Quantity, b: Quantity, sign: i8) Error!Quantity {
    var fs: std.ArrayList(Factor) = .empty;
    defer fs.deinit(gpa);
    const k = try combine(a.unit, b.unit, sign, &fs);
    const bv = if (sign > 0) b.v else 1.0 / b.v;
    return .{ .v = a.v * bv * k, .unit = try ofFactors(fs.items) };
}

/// A multiple of π as text: "π/2", "-3π/4", "2π", "0", else "0.318π".
fn piText(v: f64, buf: []u8) []const u8 {
    if (v == 0) return std.fmt.bufPrint(buf, "0", .{}) catch buf[0..0];
    var den: i64 = 1;
    while (den <= 12) : (den += 1) {
        const x = v * @as(f64, @floatFromInt(den));
        const r = @round(x);
        if (@abs(x - r) > 1e-9 * @max(1.0, @abs(x))) continue;
        const num: i64 = @intFromFloat(r);
        const sign: []const u8 = if (num < 0) "-" else "";
        const a = @abs(num);
        var nb: [24]u8 = undefined;
        const ns: []const u8 = if (a == 1) "" else std.fmt.bufPrint(&nb, "{d}", .{a}) catch "";
        if (den == 1) return std.fmt.bufPrint(buf, "{s}{s}π", .{ sign, ns }) catch buf[0..0];
        return std.fmt.bufPrint(buf, "{s}{s}π/{d}", .{ sign, ns, den }) catch buf[0..0];
    }
    const n = number(v, buf);
    const t = std.fmt.bufPrint(buf[n.len..], "π", .{}) catch return n;
    return buf[0 .. n.len + t.len];
}

/// "π", "-π/2", "3π/4", "2π", "0.5π", "pi/2", "3*pi/4", "0.5 πrad": the
/// multiple of π, or null when the text is not of that shape.
fn piParse(t: []const u8) ?f64 {
    var i: usize = 0;
    var sign: f64 = 1;
    if (i < t.len and (t[i] == '-' or t[i] == '+')) {
        if (t[i] == '-') sign = -1;
        i += 1;
    }
    const n0 = i;
    while (i < t.len and (std.ascii.isDigit(t[i]) or t[i] == '.')) i += 1;
    const k: f64 = if (i == n0) 1 else std.fmt.parseFloat(f64, t[n0..i]) catch return null;
    while (i < t.len and (t[i] == ' ' or t[i] == '*')) i += 1;
    if (std.mem.startsWith(u8, t[i..], "·")) i += "·".len;
    while (i < t.len and t[i] == ' ') i += 1;
    if (std.mem.startsWith(u8, t[i..], "π")) {
        i += "π".len;
    } else if (std.mem.startsWith(u8, t[i..], "pi")) {
        i += 2;
    } else return null;
    // "πrad", "π rad", "pi rad" after the multiple.
    var rest = std.mem.trim(u8, t[i..], " ");
    if (std.mem.startsWith(u8, rest, "rad")) rest = std.mem.trim(u8, rest[3..], " ");
    if (rest.len == 0) return sign * k;
    if (rest[0] != '/') return null;
    const d = std.mem.trim(u8, rest[1..], " ");
    const den = std.fmt.parseFloat(f64, d) catch return null;
    if (den == 0) return null;
    return sign * k / den;
}

fn number(v: f64, buf: []u8) []const u8 {
    if (v == 0) return std.fmt.bufPrint(buf, "0", .{}) catch buf[0..0];
    const mag: i32 = @intFromFloat(@floor(std.math.log10(@abs(v))));
    const decimals: usize = @intCast(std.math.clamp(5 - mag, 0, 12));
    var t: []const u8 = std.fmt.bufPrint(buf, "{d:.[1]}", .{ v, decimals }) catch return buf[0..0];
    if (std.mem.indexOfScalar(u8, t, '.') != null) {
        t = std.mem.trimEnd(u8, t, "0");
        t = std.mem.trimEnd(u8, t, ".");
    }
    if (std.mem.eql(u8, t, "-0")) return buf[1..2];
    return t;
}

/// "mm", "mm/min", "kg/m^3", "N·m", "N*m", "m²", "1/s", "mm/(s·s)".
pub fn parseUnit(text: []const u8) Error!Unit {
    var fs: std.ArrayList(Factor) = .empty;
    defer fs.deinit(gpa);
    var i: usize = 0;
    var sign: i8 = 1;
    var group = false;
    const t = std.mem.trim(u8, text, " ");
    if (std.mem.startsWith(u8, t, "1/")) {
        i = 2;
        sign = -1;
    }
    while (i < t.len) {
        if (t[i] == ' ' or t[i] == '*') {
            i += 1;
            continue;
        }
        if (std.mem.startsWith(u8, t[i..], "·")) {
            i += "·".len;
            continue;
        }
        if (t[i] == '/') {
            sign = -1;
            i += 1;
            if (i < t.len and t[i] == '(') {
                group = true;
                i += 1;
            }
            continue;
        }
        if (t[i] == ')') {
            group = false;
            sign = 1;
            i += 1;
            continue;
        }
        const start = i;
        while (i < t.len and atomByte(t, i)) i += std.unicode.utf8ByteSequenceLength(t[i]) catch 1;
        if (i == start) return error.UnknownUnit;
        const x = try bySymbol(t[start..i]);
        var e: i8 = 1;
        if (i < t.len and t[i] == '^') {
            i += 1;
            var j = i;
            if (j < t.len and t[j] == '-') j += 1;
            while (j < t.len and std.ascii.isDigit(t[j])) j += 1;
            e = std.fmt.parseInt(i8, t[i..j], 10) catch return error.UnknownUnit;
            i = j;
        } else if (superscript(t[i..])) |sp| {
            e = sp.e;
            i += sp.len;
        }
        var b1: [1]Factor = undefined;
        for (factorsOf(x, &b1)) |f| try fs.append(gpa, .{ .unit = f.unit, .exp = f.exp * e * sign });
        if (!group) sign = 1;
    }
    // Same units merged (no conversion: a typed unit is kept as typed).
    var k: usize = 0;
    while (k < fs.items.len) : (k += 1) {
        var j = k + 1;
        while (j < fs.items.len) {
            if (fs.items[j].unit == fs.items[k].unit) {
                fs.items[k].exp += fs.items[j].exp;
                _ = fs.orderedRemove(j);
            } else j += 1;
        }
    }
    k = 0;
    while (k < fs.items.len) {
        if (fs.items[k].exp == 0) _ = fs.orderedRemove(k) else k += 1;
    }
    return ofFactors(fs.items);
}

fn atomByte(t: []const u8, i: usize) bool {
    const c = t[i];
    if (c == ' ' or c == '*' or c == '/' or c == '^' or c == '(' or c == ')') return false;
    if (std.ascii.isDigit(c)) return false;
    if (std.mem.startsWith(u8, t[i..], "·")) return false;
    if (superscript(t[i..]) != null) return false;
    return true;
}

fn superscript(t: []const u8) ?struct { e: i8, len: usize } {
    var i: usize = 0;
    var neg = false;
    if (std.mem.startsWith(u8, t, "⁻")) {
        neg = true;
        i += "⁻".len;
    }
    var e: i8 = 0;
    var any = false;
    outer: while (i < t.len) {
        for (supers, 0..) |sp, d| if (std.mem.startsWith(u8, t[i..], sp)) {
            e = e * 10 + @as(i8, @intCast(d));
            i += sp.len;
            any = true;
            continue :outer;
        };
        break;
    }
    if (!any) return null;
    return .{ .e = if (neg) -e else e, .len = i };
}

// ---------------------------------------------------------------- typed fields

/// A field that holds any unit implementing interface `i`
/// (`width: units.Length`): the number and its unit, checked on the way
/// in.
pub fn Measure(comptime i: Iface) type {
    return extern struct {
        v: f64 = 0,
        unit: Unit = .one,

        const Self = @This();
        pub const interface = i;

        pub fn of(v: f64, x: Unit) Self {
            std.debug.assert(x.implements(i));
            return .{ .v = v, .unit = x };
        }
        pub fn from(q: Quantity) Error!Self {
            if (!q.unit.implements(i)) return error.DimensionMismatch;
            return .{ .v = q.v, .unit = q.unit };
        }
        pub fn quantity(x: Self) Quantity {
            return .{ .v = x.v, .unit = x.unit };
        }
        pub fn in(x: Self, to: Unit) Error!f64 {
            return x.quantity().in(to);
        }
        pub fn format(x: Self, buf: []u8) []const u8 {
            return x.quantity().format(buf);
        }
        /// Typed text; a bare number in `default`.
        pub fn parse(text: []const u8, default: Unit) Error!Self {
            return from(try Quantity.parse(text, default));
        }

        /// A bare number a file held where this was a plain float before:
        /// in the unit the host says such numbers were in (`setBareUnit`;
        /// none set: the interface's first built-in unit).
        pub fn fromNumber(v: f64) Self {
            return .{ .v = v, .unit = bareUnit(i) };
        }

        /// JSON (scripts, extensions, MCP): written `{"v": 3.2, "unit":
        /// "in"}`; read from that, from text (`"3.2 in"`, a bare number
        /// in the bare unit) or from a bare number (`fromNumber`).
        pub fn jsonStringify(x: Self, w: anytype) !void {
            try w.write(.{ .v = x.v, .unit = x.unit.symbol() });
        }
        pub fn jsonParse(a: Allocator, source: anytype, options: std.json.ParseOptions) !Self {
            const v = try std.json.innerParse(std.json.Value, a, source, options);
            return jsonParseFromValue(a, v, options);
        }
        pub fn jsonParseFromValue(a: Allocator, v: std.json.Value, options: std.json.ParseOptions) !Self {
            _ = options;
            _ = a;
            return switch (v) {
                .integer => |n| fromNumber(@floatFromInt(n)),
                .float => |n| fromNumber(n),
                .number_string, .string => |t| parse(t, bareUnit(i)) catch error.InvalidNumber,
                .object => |o| blk: {
                    const n: f64 = switch (o.get("v") orelse return error.MissingField) {
                        .integer => |k| @floatFromInt(k),
                        .float => |k| k,
                        else => return error.UnexpectedToken,
                    };
                    const x: Unit = switch (o.get("unit") orelse break :blk fromNumber(n)) {
                        .string => |t| parseUnit(t) catch return error.InvalidEnumTag,
                        else => return error.UnexpectedToken,
                    };
                    break :blk from(.{ .v = n, .unit = x }) catch error.InvalidEnumTag;
                },
                else => error.UnexpectedToken,
            };
        }

        pub const File = Quantity.File;
        pub fn toFile(x: Self, a: Allocator) Allocator.Error!File {
            return x.quantity().toFile(a);
        }
        pub fn fromFile(f: File, a: Allocator) Error!Self {
            return from(try Quantity.fromFile(f, a));
        }
    };
}

var bare_units: [64]Unit = @splat(.one);

/// The unit a bare number read where a measure is now (a file from before
/// it kept its unit) is taken to be in, for interface `i`: Graven's are
/// millimetres and degrees.
pub fn setBareUnit(i: Iface, x: Unit) void {
    const k = @intFromEnum(i);
    if (k < bare_units.len) bare_units[k] = x;
}

pub fn bareUnit(i: Iface) Unit {
    const k = @intFromEnum(i);
    if (k < bare_units.len and bare_units[k] != .one) return bare_units[k];
    for (1..builtin_units.len) |n| {
        const x: Unit = @enumFromInt(n);
        if (x.implements(i)) return x;
    }
    return .one;
}

pub const Length = Measure(.length);
pub const Angle = Measure(.angle);
pub const Ratio = Measure(.ratio);
pub const Area = Measure(.area);
pub const Time = Measure(.time);
pub const Speed = Measure(.speed);
pub const Mass = Measure(.mass);

/// A number whose unit is part of its type: `Number(f64, "mm")` is an f64
/// in memory and in a call, and another type than `f64` or
/// `Number(f64, "in")` wherever types are compared (the type table, the
/// shape of a function's type). For signatures that name their units,
/// `fn (Number(f64, "mm"), Number(f64, "mm")) Number(f64, "mm²")`.
/// Nothing converts one by itself: `from` and `quantity` do.
pub fn Number(comptime V: type, comptime symbol: []const u8) type {
    return extern struct {
        v: V,

        const Self = @This();
        pub const Plain = V;
        /// As `parseUnit` reads it.
        pub const unit_symbol = symbol;

        pub fn of(v: V) Self {
            return .{ .v = v };
        }
        pub fn unit() Error!Unit {
            return parseUnit(symbol);
        }
        pub fn quantity(x: Self) Error!Quantity {
            return .of(if (@typeInfo(V) == .float) x.v else @floatFromInt(x.v), try unit());
        }
        /// `q` in this unit; an error where it is of another kind, or no
        /// number `V` has.
        pub fn from(q: Quantity) Error!Self {
            const v = try q.in(try unit());
            if (@typeInfo(V) == .float) return .{ .v = @floatCast(v) };
            // The largest itself may not be a float: what is above it is.
            const over = std.math.ldexp(@as(f64, 1), @typeInfo(V).int.bits - @intFromBool(@typeInfo(V).int.signedness == .signed));
            if (@trunc(v) != v or v < @as(f64, @floatFromInt(std.math.minInt(V))) or v >= over) return error.BadNumber;
            return .{ .v = @trunc(v) };
        }
    };
}

// ---------------------------------------------------------------- the tables

/// A table that grows without moving what it holds (readers take no
/// lock): fixed blocks, published by count; the built-ins in the first.
fn Table(comptime E: type, comptime builtins: []const E) type {
    return struct {
        const block = 256;
        const max_blocks = 64;
        var first: [block]E = init: {
            var x: [block]E = undefined;
            for (builtins, 0..) |e, k| x[k] = e;
            break :init x;
        };
        blocks: [max_blocks]?*[block]E = init: {
            var x: [max_blocks]?*[block]E = @splat(null);
            x[0] = &first;
            break :init x;
        },
        count: usize = builtins.len,

        fn len(t: *const @This()) usize {
            return @atomicLoad(usize, &t.count, .acquire);
        }
        fn get(t: *const @This(), i: usize) *const E {
            // At compile time only the built-in ones are there.
            if (@inComptime()) return &builtins[i];
            return &t.blocks[i / block].?[i % block];
        }
        /// Under the lock.
        fn append(t: *@This(), e: E) Error!u32 {
            const n = t.count;
            if (n >= block * max_blocks) return error.TooManyUnits;
            const bi = n / block;
            if (t.blocks[bi] == null) t.blocks[bi] = try gpa.create([block]E);
            t.blocks[bi].?[n % block] = e;
            @atomicStore(usize, &t.count, n + 1, .release);
            return @intCast(n);
        }
    };
}

var units: Table(UnitDef, &builtin_units) = .{};
var ifaces: Table(IfaceDef, &builtin_ifaces) = .{};
const gpa = std.heap.page_allocator;
var spin: std.atomic.Value(bool) = .init(false);

fn lock() void {
    while (spin.cmpxchgWeak(false, true, .acquire, .monotonic) != null) std.atomic.spinLoopHint();
}
fn unlock() void {
    spin.store(false, .release);
}

comptime {
    std.debug.assert(@sizeOf(Quantity) == 16);
    std.debug.assert(@sizeOf(Length) == 16);
}

// ---------------------------------------------------------------- tests

const testing = std.testing;

fn expectQ(want_v: f64, want_unit: []const u8, q: Quantity) !void {
    try testing.expectApproxEqRel(want_v, q.v, 1e-12);
    try testing.expectEqualStrings(want_unit, q.unit.symbol());
}

test "built-in places" {
    try testing.expectEqualStrings("mm", mm.symbol());
    try testing.expectEqualStrings("in", inch.symbol());
    try testing.expectEqualStrings("pc", pc.symbol());
    try testing.expectError(error.UnknownUnit, bySymbol("u"));
    try testing.expectEqualStrings("°", deg.symbol());
    try testing.expectEqualStrings("%", percent.symbol());
    try testing.expectEqualStrings("h", h.symbol());
    try testing.expectEqualStrings("Length", Iface.length.name());
    try testing.expectEqualStrings("Density", Iface.density.name());
}

test "a value keeps its unit; sums convert the right side" {
    const a = Quantity.of(20, mm);
    const b = Quantity.of(1, inch);
    try expectQ(1, "in", b);
    try expectQ(45.4, "mm", try a.add(b));
    try expectQ(1.0 + 20.0 / 25.4, "in", try b.add(a));
    try testing.expectError(error.DimensionMismatch, a.add(Quantity.of(30, deg)));
    try testing.expectEqual(std.math.Order.lt, try a.order(b));
}

test "products: same dimension in the left's unit, others kept" {
    try expectQ(508, "mm²", try Quantity.of(20, mm).mul(Quantity.of(1, inch)));
    try expectQ(150, "mm/min", try Quantity.of(300, mm).div(Quantity.of(2, min)));
    const area = try Quantity.of(20, mm).mul(Quantity.of(1, inch));
    try testing.expect(area.fits(.area));
    // Laser time: a path length over a speed is a time.
    const t = try Quantity.of(600, mm).div(try Quantity.of(300, mm).div(Quantity.of(2, min)));
    try expectQ(4, "min", t);
    try testing.expect(t.fits(.time));
    // A length over a length is a plain number.
    try expectQ(20.0 / 25.4, "", try Quantity.of(20, mm).div(Quantity.of(1, inch)));
}

test "filament mass: volume times density" {
    const vol = try Quantity.of(10, cm).pow(3);
    try expectQ(1000, "cm³", vol);
    const dens = try Quantity.of(1.24, g).div(try Quantity.of(1, cm).pow(3));
    try testing.expectEqualStrings("g/cm³", dens.unit.symbol());
    try testing.expect(dens.fits(.density));
    const mass = try dens.mul(vol);
    try expectQ(1240, "g", mass);
    try testing.expect(mass.fits(.mass));
}

test "interfaces sharing exponents stay apart by name" {
    const j = try bySymbol("J");
    try testing.expect(j.implements(.energy));
    try testing.expect(!j.implements(.torque));
    const nm_ = try parseUnit("N·m");
    try testing.expect(nm_.implements(.torque));
    try testing.expect(nm_.implements(.energy));
    try testing.expectError(error.DimensionMismatch, Measure(.torque).from(Quantity.of(3, j)));
}

test "SI prefixes only on SI units, never by guessing" {
    try testing.expectEqual(mm, try bySymbol("mm"));
    try testing.expectEqual(min, try bySymbol("min"));
    try testing.expectEqual(mil, try bySymbol("mil"));
    const nm_ = try bySymbol("nm");
    try testing.expectApproxEqRel(1e-9, nm_.def().factor, 1e-12);
    try testing.expectEqual(nm_, try bySymbol("nm"));
    const ms = try bySymbol("ms");
    try testing.expect(ms.implements(.time));
    try testing.expectError(error.UnknownUnit, bySymbol("kin")); // inch is not SI
    try testing.expectError(error.UnknownUnit, bySymbol("kft"));
    try expectQ(1.5, "kN", try Quantity.parse("1.5 kN", .one));
}

test "parse and format" {
    try expectQ(2, "in", try Quantity.parse("2in", mm));
    try expectQ(2, "in", try Quantity.parse("2″", mm));
    try expectQ(2, "in", try Quantity.parse("2 \"", mm));
    try expectQ(25.4, "mm", try Quantity.parse(" 25.4 ", mm));
    try expectQ(-0.5, "mm", try Quantity.parse("-0.5mm", mm));
    try expectQ(3, "m²", try Quantity.parse("3 m^2", mm));
    try expectQ(1.24, "g/cm³", try Quantity.parse("1.24 g/cm³", mm));
    try expectQ(9.81, "m/s²", try Quantity.parse("9.81 m/s^2", mm));
    try expectQ(5, "1/s", try Quantity.parse("5 1/s", mm));
    try testing.expectError(error.UnknownUnit, Quantity.parse("3 furlongs", mm));
    try testing.expectError(error.BadNumber, Quantity.parse("mm", mm));
    var buf: [64]u8 = undefined;
    try testing.expectEqualStrings("25.4 mm", Quantity.of(25.4, mm).format(&buf));
    try testing.expectEqualStrings("45°", Quantity.of(45, deg).format(&buf));
    try testing.expectEqualStrings("120%", Quantity.of(120, percent).format(&buf));
    try testing.expectEqualStrings("0.333333 in", Quantity.of(1.0 / 3.0, inch).format(&buf));
    try testing.expectEqualStrings("150 mm/min", (try Quantity.of(300, mm).div(Quantity.of(2, min))).format(&buf));
    try testing.expectEqualStrings("12", Quantity.of(12, .one).format(&buf));
}

test "conversion, angles and affine units" {
    try testing.expectApproxEqRel(25.4, try Quantity.of(1, inch).in(mm), 1e-12);
    try testing.expectApproxEqRel(pi, try Quantity.of(180, deg).in(rad), 1e-12);
    try testing.expectApproxEqRel(72, try Quantity.of(1, inch).in(pt), 1e-12);
    try testing.expectError(error.DimensionMismatch, Quantity.of(1, inch).in(deg));
    // Angle is a dimension of its own: angle × length is not a length.
    const al = try Quantity.of(30, deg).mul(Quantity.of(3, mm));
    try testing.expect(!al.fits(.length));
    const c = try bySymbol("°C");
    try testing.expectApproxEqRel(212, try Quantity.of(100, c).in(try bySymbol("°F")), 1e-12);
    try expectQ(25, "°C", try Quantity.of(20, c).add(Quantity.of(5, try bySymbol("K"))));
}

test "units and interfaces declared at run time" {
    const hand = try declare(.{ .name = "hand", .symbol = "hh", .dim = L, .factor = 4 * 0.0254 });
    try testing.expectEqual(hand, try bySymbol("hh"));
    try testing.expectApproxEqRel(4, try Quantity.of(1, hand).in(inch), 1e-12);
    try testing.expect(hand.implements(.length));
    const wear = try declareIface("Wear", .{ .m = 3, .kg = -1, .s = 2 });
    try testing.expectEqual(wear, try declareIface("Wear", .{ .m = 3, .kg = -1, .s = 2 }));
    try testing.expectEqual(wear, ifaceByName("Wear").?);
    try testing.expectError(error.DimensionMismatch, declareIface("Wear", L));
}

test "typed fields and the saved form" {
    const w = try Length.parse("2 in", mm);
    try testing.expectApproxEqRel(50.8, try w.in(mm), 1e-12);
    try testing.expectError(error.DimensionMismatch, Length.parse("30 deg", mm));
    const f = try w.toFile(testing.allocator);
    try testing.expectEqualStrings("in", f.unit);
    const back = try Length.fromFile(f, testing.allocator);
    try testing.expectEqual(w, back);
    const sp = try Speed.fromFile(.{ .v = 150, .unit = "mm/min" }, testing.allocator);
    try testing.expectApproxEqRel(2.5, try sp.in(try parseUnit("mm/s")), 1e-12);
    var buf: [8]Unit = undefined;
    const ls = unitsOf(.length, &buf);
    try testing.expectEqual(mm, ls[0]);
}

const Panel = struct {
    pub const _class = .{ .name = "UnitsPanel" };
    width: Length = .{ .v = 10, .unit = mm },
    turn: Angle = .{ .v = 0, .unit = deg },
    feed: Speed = .{ .v = 1, .unit = .one },
};

const OldPanel = struct {
    pub const _class = .{ .name = "UnitsPanel" };
    width: f64 = 0,
};

test "a bare number from before a field kept its unit: the host's unit" {
    const model = @import("model.zig");
    const serial = @import("serial.zig");
    const al = testing.allocator;
    var arena = std.heap.ArenaAllocator.init(al);
    defer arena.deinit();
    const a = arena.allocator();
    var old: model.Registry = .{ .track = false };
    defer old.deinit(al);
    _ = try old.class(al, OldPanel);
    const o = try old.create(a, old.idOf(OldPanel).?);
    old.partAs(OldPanel, o).?.* = .{ .width = 12.5 };
    var json: std.Io.Writer.Allocating = .init(al);
    defer json.deinit();
    try serial.writeJson(&old, al, &.{o}, &json.writer);
    var bin: std.Io.Writer.Allocating = .init(al);
    defer bin.deinit();
    try serial.binary.write(&old, al, &.{o}, &bin.writer);
    var now: model.Registry = .{ .track = false };
    defer now.deinit(al);
    _ = try now.class(al, Panel);
    setBareUnit(.length, mm);
    const j = now.partAs(Panel, (try serial.read(&now, a, a, json.written())).roots[0]).?;
    try testing.expectEqual(Length{ .v = 12.5, .unit = mm }, j.width);
    const b = now.partAs(Panel, (try serial.binary.read(&now, a, a, bin.written())).roots[0]).?;
    try testing.expectEqual(Length{ .v = 12.5, .unit = mm }, b.width);
}

test "quantity fields through the GOM's JSON and binary files" {
    const model = @import("model.zig");
    const serial = @import("serial.zig");
    const al = testing.allocator;
    var r: model.Registry = .{ .track = false };
    defer r.deinit(al);
    _ = try r.class(al, Panel);
    var arena = std.heap.ArenaAllocator.init(al);
    defer arena.deinit();
    const a = arena.allocator();
    const o = try r.create(a, r.idOf(Panel).?);
    const feed = try Speed.parse("150 mm/min", mm);
    r.partAs(Panel, o).?.* = .{ .width = .of(2, inch), .turn = .of(30, deg), .feed = feed };
    var out: std.Io.Writer.Allocating = .init(al);
    defer out.deinit();
    try serial.writeJson(&r, al, &.{o}, &out.writer);
    try testing.expect(std.mem.indexOf(u8, out.written(), "mm/min") != null);
    const back = r.partAs(Panel, (try serial.read(&r, a, a, out.written())).roots[0]).?;
    try testing.expectEqual(Length.of(2, inch), back.width);
    try testing.expectEqual(feed, back.feed);
    var bin: std.Io.Writer.Allocating = .init(al);
    defer bin.deinit();
    try serial.binary.write(&r, al, &.{o}, &bin.writer);
    const bb = r.partAs(Panel, (try serial.binary.read(&r, a, a, bin.written())).roots[0]).?;
    try testing.expectEqual(Angle.of(30, deg), bb.turn);
    try testing.expectEqual(feed, bb.feed);
}

test "a measure through JSON: with its unit, as text, or a bare number" {
    const a = std.testing.allocator;
    var out: std.Io.Writer.Allocating = .init(a);
    defer out.deinit();
    try std.json.Stringify.value(Length.of(3.2, inch), .{}, &out.writer);
    try std.testing.expectEqualStrings("{\"v\":3.2,\"unit\":\"in\"}", out.written());
    const P = struct { w: Length, h: Length, d: Length };
    const p = try std.json.parseFromSlice(P, a, "{\"w\": {\"v\": 3.2, \"unit\": \"in\"}, \"h\": \"25 cm\", \"d\": 40}", .{});
    defer p.deinit();
    try std.testing.expectEqual(Length.of(3.2, inch), p.value.w);
    try std.testing.expectEqual(Length.of(25, cm), p.value.h);
    try std.testing.expectEqual(Length.of(40, bareUnit(.length)), p.value.d);
    try std.testing.expectError(error.InvalidNumber, std.json.parseFromSlice(P, a, "{\"w\": \"30 deg\", \"h\": 1, \"d\": 1}", .{}));
}

test "π radians: typed and shown as multiples of π, held exactly" {
    var buf: [64]u8 = undefined;
    const cases = [_]struct { in: []const u8, v: f64, out: []const u8 }{
        .{ .in = "π/2", .v = 0.5, .out = "π/2" },
        .{ .in = "-3π/4", .v = -0.75, .out = "-3π/4" },
        .{ .in = "2π", .v = 2, .out = "2π" },
        .{ .in = "pi", .v = 1, .out = "π" },
        .{ .in = "3*pi/4", .v = 0.75, .out = "3π/4" },
        .{ .in = "0.5 πrad", .v = 0.5, .out = "π/2" },
        .{ .in = "π/6", .v = 1.0 / 6.0, .out = "π/6" },
        .{ .in = "0.1234π", .v = 0.1234, .out = "0.1234π" },
    };
    for (cases) |c| {
        const q = try Quantity.parse(c.in, deg);
        try testing.expectEqual(pirad, q.unit);
        try testing.expectApproxEqRel(c.v, q.v, 1e-15);
        try testing.expectEqualStrings(c.out, q.format(&buf));
    }
    try testing.expectApproxEqRel(90, try Quantity.of(0.5, pirad).in(deg), 1e-12);
    try testing.expectEqual(pirad, try parseUnit("πrad"));
    try testing.expect(pirad.implements(.angle));
    const a = try Angle.parse("π/2", deg);
    try testing.expectEqual(pirad, a.unit);
    // Not π: other units are untouched.
    try testing.expectEqual(pt, (try Quantity.parse("2 pt", mm)).unit);
}

test "numbers whose type says their unit" {
    const Mm = Number(f64, "mm");
    const In = Number(f64, "in");
    try std.testing.expectEqual(@sizeOf(f64), @sizeOf(Mm));
    const x: Mm = try .from(.of(2, inch));
    try std.testing.expectApproxEqAbs(50.8, x.v, 1e-12);
    try std.testing.expectEqual(mm, (try x.quantity()).unit);
    try std.testing.expectError(error.DimensionMismatch, Mm.from(.of(2, .one)));
    try std.testing.expectEqual(3, (try Number(u8, "mm").from(.of(3, mm))).v);
    for ([_]f64{ 2.5, 256, -1, std.math.nan(f64) }) |bad| try std.testing.expectError(error.BadNumber, Number(u8, "mm").from(.of(bad, mm)));

    // Types of functions that differ only by units are not the same.
    const a = std.testing.allocator;
    var r: @import("model.zig").Registry = .{};
    defer r.deinit(a);
    const hash = @import("serial.zig").shapeHash;
    const plain = hash(&r, try r.zigType(a, fn (f64) f64));
    const in_mm = hash(&r, try r.zigType(a, fn (Mm) f64));
    const in_inches = hash(&r, try r.zigType(a, fn (In) f64));
    try std.testing.expect(plain != in_mm and in_mm != in_inches and plain != in_inches);
}
