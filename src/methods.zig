// SPDX-License-Identifier: MIT
// Copyright (c) 2026 the Graven authors. MIT-licensed, as Zig's runtime is (Mnemopyx, 2026-12-19): see LICENSE.

//! Methods with inheritance, in Zig's own style (design.md, "Methods and
//! dispatch"; Mnemopyx chose it 2026-12-21, composites first).
//!
//! Data follows type extension: a class's part is appended to its base's.
//! Behaviour follows generic functions: an operation is listed once, on
//! the base class that introduces it, and each class implementing it does
//! so with an ordinary method of the same name. No object and no class
//! holds a vtable: the registry keeps implementations keyed by (class,
//! operation), and a call finds one from the type its holder already has.
//!
//! ```zig
//! pub const Composite = struct {
//!     pub const _class = .{ .generics = .{ "validate", "build" } };
//!     pub fn validate(self: *const Composite) bool { … }      // default
//!     pub const build = fn (self: *Composite, s: *Sketch) anyerror!void; // abstract
//! };
//! pub const Polygon = struct {
//!     pub const _class = .{ .extends = Composite };
//!     pub fn validate(self: *const Polygon) bool { … }        // overrides
//!     pub fn build(self: *Polygon, s: *Sketch) anyerror!void { … }
//! };
//! ```
//!
//! - **Static:** `poly.build(s)` is plain Zig. `methods.call(poly,
//!   .validate, .{})` reaches the nearest implementation up the chain at
//!   compile time (Zig's `x.f()` looks only in `x`'s own struct).
//! - **A base's fields:** `methods.base(self, Composite)`, at an offset
//!   known at compile time.
//! - **Dynamic:** `ref.call(r, .build, .{s})` on a `Ref(C)`, or
//!   `methods.callOn(r, obj, Composite, .build, .{s})` on an `Obj`. The name
//!   is checked at compile time against the operation's signature; the
//!   implementation is looked up from the object's class, walking up.
//! - **Registration:** when a Zig class enters the type table
//!   (`Registry.class`), each operation its chain lists that the class
//!   implements is entered, its signature checked at compile time (a
//!   same-named method with another signature is a compile error). A class
//!   defined at run time implements one with `implement`.

const std = @import("std");
const model = @import("model.zig");
const Registry = model.Registry;
const TypeDef = model.TypeDef;
const Obj = model.Obj;
const TypeId = model.TypeId;
const Allocator = std.mem.Allocator;

/// An operation: the class introducing it and its name's hash.
pub const Op = struct { base: TypeId, name: u64 };

/// One implementation's place in the registry: a class and an operation.
pub const Key = struct { type: TypeId, op: Op };

/// An implementation, its function pointer erased (`Generic(..).Ptr`).
pub const Impl = *const anyopaque;

/// What a dynamic call can fail with besides the operation's own errors.
pub const Error = error{
    /// The object's class and every class above it lack an implementation
    /// (an abstract operation, or a class known only from a file).
    NoMethod,
    /// A null reference, or an object that is not of the class named.
    NotApplicable,
};

pub fn nameHash(comptime name: []const u8) u64 {
    return comptime std.hash.Wyhash.hash(0, name);
}

/// The chain from the root class to `C`, root first.
fn chainOf(comptime C: type) []const type {
    return model.layoutOf(C).chain;
}

/// The class in `C`'s chain whose `_class.generics` lists `name`.
pub fn declaringBase(comptime C: type, comptime name: []const u8) ?type {
    comptime {
        for (chainOf(C)) |T| {
            if (!@hasField(@TypeOf(T._class), "generics")) continue;
            for (T._class.generics) |g| if (std.mem.eql(u8, g, name)) return T;
        }
        return null;
    }
}

fn baseOrError(comptime C: type, comptime name: []const u8) type {
    return declaringBase(C, name) orelse
        @compileError("no class from " ++ @typeName(C) ++ " up lists \"" ++ name ++ "\" in `_class.generics`");
}

/// Whether `C` itself has a method `name` (not an abstract declaration,
/// which is a `fn` type, and not one it inherits).
pub fn implements(comptime C: type, comptime name: []const u8) bool {
    comptime {
        if (!@hasDecl(C, name)) return false;
        const D = @TypeOf(@field(C, name));
        return D != type and @typeInfo(D) == .@"fn";
    }
}

/// Operation `name` introduced by class `B`: its signature, from `B`'s
/// method (a default) or its `fn` type declaration (abstract).
pub fn Generic(comptime B: type, comptime name: []const u8) type {
    if (!@hasDecl(B, name)) @compileError(@typeName(B) ++ " lists \"" ++ name ++ "\" in `_class.generics` but declares no method or `fn` type of that name");
    const decl = @field(B, name);
    const F = if (@TypeOf(decl) == type) decl else @TypeOf(decl);
    if (@typeInfo(F) != .@"fn") @compileError(@typeName(B) ++ "." ++ name ++ " is not a function");
    const info = @typeInfo(F).@"fn";
    if (info.param_types.len == 0) @compileError(@typeName(B) ++ "." ++ name ++ " takes no receiver");
    const recv = info.param_types[0].?;
    const rp = switch (@typeInfo(recv)) {
        .pointer => |p| p,
        else => @compileError(@typeName(B) ++ "." ++ name ++ ": the receiver must be *" ++ @typeName(B) ++ " or *const " ++ @typeName(B)),
    };
    if (rp.child != B or rp.size != .one) @compileError(@typeName(B) ++ "." ++ name ++ ": the receiver must be *" ++ @typeName(B) ++ " or *const " ++ @typeName(B));
    var rest: [info.param_types.len - 1]type = undefined;
    for (info.param_types[1..], 0..) |p, i| rest[i] = p orelse @compileError(@typeName(B) ++ "." ++ name ++ " is generic: operations take concrete types");
    const rest_final = rest;
    return struct {
        pub const Base = B;
        pub const op_name = name;
        pub const Fn = F;
        pub const is_const = rp.attrs.@"const";
        pub const Ret = info.return_type orelse @compileError(@typeName(B) ++ "." ++ name ++ " has a generic result");
        pub const Params: []const type = &rest_final;
        /// The arguments after the receiver.
        pub const Args = @Tuple(&rest_final);
        /// An implementation as the registry holds it: the whole object
        /// and the arguments after the receiver.
        pub const Ptr = *const fn (Obj, Args) Ret;
        /// A dynamic call's result: the operation's own, and `Error`.
        pub const DynRet = switch (@typeInfo(Ret)) {
            .error_union => |eu| (eu.error_set || Error)!eu.payload,
            else => Error!Ret,
        };
    };
}

/// Checks at compile time that `C.name` fits operation `G`.
fn checkImpl(comptime C: type, comptime G: type) void {
    comptime {
        const where = @typeName(C) ++ "." ++ G.op_name;
        const info = @typeInfo(@TypeOf(@field(C, G.op_name))).@"fn";
        if (info.param_types.len != G.Params.len + 1)
            @compileError(where ++ " overrides " ++ @typeName(G.Base) ++ "." ++ G.op_name ++ " but takes another number of parameters");
        const want_recv = if (G.is_const) *const C else *C;
        if (info.param_types[0] != want_recv)
            @compileError(where ++ ": the receiver must be " ++ @typeName(want_recv) ++ " (as " ++ @typeName(G.Base) ++ "." ++ G.op_name ++ "'s is " ++ (if (G.is_const) "const" else "mutable") ++ ")");
        for (G.Params, info.param_types[1..], 1..) |want, got, i| {
            if (got != want) @compileError(std.fmt.comptimePrint("{s}: parameter {d} is {s}, {s}.{s} takes {s}", .{ where, i, if (got) |g| @typeName(g) else "anytype", @typeName(G.Base), G.op_name, @typeName(want) }));
        }
        if (info.return_type != G.Ret)
            @compileError(where ++ " returns another type than " ++ @typeName(G.Base) ++ "." ++ G.op_name ++ " (" ++ @typeName(G.Ret) ++ ")");
    }
}

/// The offset of class `P`'s part in an object of class `C` (`C` or a
/// class extending `P`): the same in every class extending `P`.
fn partOffset(comptime C: type, comptime P: type) usize {
    comptime {
        const L = model.layoutOf(C);
        for (L.chain, L.offsets) |Q, off| if (Q == P) return off;
        @compileError(@typeName(P) ++ " is not " ++ @typeName(C) ++ " or above it");
    }
}

/// The implementation of `G` by class `C`, as the registry holds it.
fn thunkOf(comptime C: type, comptime G: type) G.Ptr {
    checkImpl(C, G);
    return &struct {
        fn call(o: Obj, args: G.Args) G.Ret {
            const p: *C = @ptrCast(@alignCast(o.bytes() + comptime partOffset(C, C)));
            var full: std.meta.ArgsTuple(@TypeOf(@field(C, G.op_name))) = undefined;
            full[0] = p;
            inline for (0..G.Params.len) |i| full[i + 1] = args[i];
            return @call(.auto, @field(C, G.op_name), full);
        }
    }.call;
}

/// What class `C` implements of the operations its chain lists: entered
/// with it in the type table.
pub fn ownOf(comptime C: type) []const TypeDef.Method {
    var out: []const TypeDef.Method = &.{};
    for (chainOf(C)) |A| {
        if (!@hasField(@TypeOf(A._class), "generics")) continue;
        for (A._class.generics) |gname| {
            if (implements(C, gname)) {
                const G = Generic(A, gname);
                out = out ++ &[_]TypeDef.Method{.{ .base = .of(A), .name = nameHash(gname), .impl = @ptrCast(thunkOf(C, G)) }};
            }
        }
    }
    return out;
}

/// The implementation of operation `G` for class `t`: its own, else the
/// nearest class above it that has one.
pub fn find(r: *const Registry, t: TypeId, comptime G: type) ?G.Ptr {
    const base_id = r.idOf(G.Base) orelse return null;
    const op: Op = .{ .base = base_id, .name = nameHash(G.op_name) };
    var at = t;
    while (at != .none) {
        if (r.method(.{ .type = at, .op = op })) |f| return @ptrCast(@alignCast(f));
        const inf = r.get(at) orelse return null;
        at = switch (inf.type) {
            .class => |c| c.parent,
            else => return null,
        };
    }
    return null;
}

/// Whether class `t` (or a class above it) implements `B`'s operation
/// `name`: a class known only from a file may not, and is then read-only
/// for what needs it.
pub fn respondsTo(r: *const Registry, t: TypeId, comptime B: type, comptime name: @EnumLiteral()) bool {
    const G = Generic(baseOrError(B, @tagName(name)), @tagName(name));
    return find(r, t, G) != null;
}

/// Calls operation `name` (listed by `B` or a class above it) on `obj`,
/// dispatching on its class.
pub fn callOn(r: *const Registry, obj: Obj, comptime B: type, comptime name: @EnumLiteral(), args: anytype) Generic(baseOrError(B, @tagName(name)), @tagName(name)).DynRet {
    const G = Generic(baseOrError(B, @tagName(name)), @tagName(name));
    const b = r.idOf(B) orelse return error.NotApplicable;
    if (!r.isA(obj.type, b)) return error.NotApplicable;
    const f = find(r, obj.type, G) orelse return error.NoMethod;
    return f(obj, args);
}

/// Operation `name` of `B` implemented by `f`, which takes the whole
/// object: one of a definition's methods (`TypeDef.Class.methods`).
pub fn makeMethod(comptime B: type, comptime name: @EnumLiteral(), comptime f: Generic(baseOrError(B, @tagName(name)), @tagName(name)).Ptr) TypeDef.Method {
    const D = comptime baseOrError(B, @tagName(name));
    return .{ .base = .of(D), .name = nameHash(@tagName(name)), .impl = @ptrCast(f) };
}

/// A class defined at run time (or any class) implements operation
/// `name` of `B` with `f`, which takes the whole object.
pub fn implement(r: *Registry, al: Allocator, t: TypeId, comptime B: type, comptime name: @EnumLiteral(), f: Generic(baseOrError(B, @tagName(name)), @tagName(name)).Ptr) (Allocator.Error || Error)!void {
    const D = comptime baseOrError(B, @tagName(name));
    const d = r.idOf(D) orelse return error.NotApplicable;
    if (!r.isA(t, d)) return error.NotApplicable;
    try r.methods.put(al, .{ .type = t, .op = .{ .base = d, .name = nameHash(@tagName(name)) } }, @ptrCast(f));
}

fn Child(comptime P: type) type {
    return switch (@typeInfo(P)) {
        .pointer => |p| p.child,
        else => @compileError("expected a pointer to a class's part, got " ++ @typeName(P)),
    };
}

fn isConstPtr(comptime P: type) bool {
    return @typeInfo(P).pointer.attrs.@"const";
}

/// Class `P`'s part of the object whose `C` part `self` is (`P` is `C` or
/// a class above it): at an offset known at compile time, as
/// `@fieldParentPtr` reaches a container.
pub fn base(self: anytype, comptime P: type) if (isConstPtr(@TypeOf(self))) *const P else *P {
    const C = Child(@TypeOf(self));
    const off_c = comptime partOffset(C, C);
    const off_p = comptime partOffset(C, P);
    return @ptrFromInt(@intFromPtr(self) - off_c + off_p);
}

/// The class from `C` up that has method `name` itself (the nearest).
fn nearestWith(comptime C: type, comptime name: []const u8) type {
    comptime {
        const chain = chainOf(C);
        var i = chain.len;
        while (i > 0) {
            i -= 1;
            if (implements(chain[i], name)) return chain[i];
        }
        @compileError("neither " ++ @typeName(C) ++ " nor a class above it has a method \"" ++ name ++ "\"");
    }
}

fn StaticRet(comptime C: type, comptime name: []const u8) type {
    const T = nearestWith(C, name);
    return @typeInfo(@TypeOf(@field(T, name))).@"fn".return_type.?;
}

/// Calls the nearest method `name` from `self`'s class up, resolved at
/// compile time (no lookup): how Zig code calls an inherited method.
pub fn call(self: anytype, comptime name: @EnumLiteral(), args: anytype) StaticRet(Child(@TypeOf(self)), @tagName(name)) {
    const C = Child(@TypeOf(self));
    const T = comptime nearestWith(C, @tagName(name));
    return @call(.auto, @field(T, @tagName(name)), .{base(self, T)} ++ args);
}

// ------------------------------------------------------------- tests

const testing = std.testing;

const Shape = struct {
    pub const _class = .{ .generics = .{ "area", "scale", "describe" } };
    sides: u32 = 0,
    /// The default.
    pub fn describe(self: *const Shape, buf: []u8) []const u8 {
        return std.fmt.bufPrint(buf, "{d} sides", .{self.sides}) catch buf[0..0];
    }
    /// Abstract.
    pub const area = fn (self: *const Shape) f64;
    pub const scale = fn (self: *Shape, k: f64) error{Negative}!void;
    pub fn sideCount(self: *const Shape) u32 {
        return self.sides;
    }
};

const Rect = struct {
    pub const _class = .{ .extends = Shape };
    w: f64 = 0,
    h: f64 = 0,
    pub fn area(self: *const Rect) f64 {
        return self.w * self.h;
    }
    pub fn scale(self: *Rect, k: f64) error{Negative}!void {
        if (k < 0) return error.Negative;
        self.w *= k;
        self.h *= k;
    }
};

const Square = struct {
    pub const _class = .{ .extends = Rect };
    label: u8 = 'S',
    pub fn describe(self: *const Square, buf: []u8) []const u8 {
        const r = base(self, Rect);
        return std.fmt.bufPrint(buf, "square {d}", .{r.w}) catch buf[0..0];
    }
};

/// Implements nothing: `area` stays abstract for it.
const Blob = struct {
    pub const _class = .{ .extends = Shape };
    mass: f32 = 0,
};

test "operations dispatch on the object's class, walking up to the nearest implementation" {
    const al = testing.allocator;
    var r: Registry = .{};
    defer r.deinit(al);
    const sq_t = try r.class(al, Square);
    const blob_t = try r.class(al, Blob);

    const o = try r.create(al, sq_t);
    defer r.destroy(al, o);
    const rect = r.partAs(Rect, o).?;
    rect.* = .{ .w = 3, .h = 3 };
    r.partAs(Shape, o).?.sides = 4;

    // Inherited from Rect.
    try testing.expectEqual(@as(f64, 9), try callOn(&r, o, Shape, .area, .{}));
    try callOn(&r, o, Shape, .scale, .{2});
    try testing.expectEqual(@as(f64, 6), rect.w);
    try testing.expectError(error.Negative, callOn(&r, o, Shape, .scale, .{-1}));
    // Square's own override, reaching Rect's fields through `base`.
    var buf: [32]u8 = undefined;
    try testing.expectEqualStrings("square 6", try callOn(&r, o, Shape, .describe, .{&buf}));
    // Through a typed reference.
    const ref: model.Ref(Shape) = .of(o);
    try testing.expectEqual(@as(f64, 36), try ref.call(&r, .area, .{}));

    // A class with no implementation: the default where there is one,
    // NoMethod where the operation is abstract.
    const b = try r.create(al, blob_t);
    defer r.destroy(al, b);
    r.partAs(Shape, b).?.sides = 7;
    try testing.expectEqualStrings("7 sides", try callOn(&r, b, Shape, .describe, .{&buf}));
    try testing.expectError(error.NoMethod, callOn(&r, b, Shape, .area, .{}));
    try testing.expect(!respondsTo(&r, blob_t, Shape, .area));
    try testing.expect(respondsTo(&r, sq_t, Shape, .area));
    // Not a Rect.
    try testing.expectError(error.NotApplicable, callOn(&r, b, Rect, .area, .{}));
}

test "static calls: plain Zig, inherited methods resolved at compile time" {
    var sq: model.Instance(Square) = .init(.{ Shape{ .sides = 4 }, Rect{ .w = 2, .h = 2 }, Square{} });
    const s = sq.part(Square);
    // Inherited from Rect and from Shape, no lookup.
    try testing.expectEqual(@as(f64, 4), call(s, .area, .{}));
    try testing.expectEqual(@as(u32, 4), call(s, .sideCount, .{}));
    try call(s, .scale, .{1.5});
    try testing.expectEqual(@as(f64, 3), sq.part(Rect).w);
    // `base` from a part to the parts above it, and back to itself.
    try testing.expectEqual(sq.part(Shape), base(s, Shape));
    try testing.expectEqual(s, base(s, Square));
    const cs: *const Square = s;
    try testing.expectEqual(@as(u32, 4), base(cs, Shape).sides);
}

test "a class defined at run time implements an operation" {
    const al = testing.allocator;
    var r: Registry = .{};
    defer r.deinit(al);
    const shape_t = try r.class(al, Shape);
    const circle_t = try r.define(al, &.{ .name = "Circle", .kind = .{ .class = .{ .parent = .{ .id = shape_t }, .fields = &.{.{ .name = "radius", .type = .of(f64) }} } } });
    try testing.expect(!respondsTo(&r, circle_t, Shape, .area));
    try implement(&r, al, circle_t, Shape, .area, &CircleArea.area);
    CircleArea.reg = &r;
    const o = try r.create(al, circle_t);
    defer r.destroy(al, o);
    const rad: *f64 = @ptrCast(@alignCast(r.fieldOf(o, "radius").?.ptr));
    rad.* = 2;
    try testing.expectApproxEqAbs(4 * std.math.pi, try callOn(&r, o, Shape, .area, .{}), 1e-12);
    // Its default from Shape still applies.
    var buf: [16]u8 = undefined;
    try testing.expectEqualStrings("0 sides", try callOn(&r, o, Shape, .describe, .{&buf}));
}

/// A run-time class's implementation (a script's or an extension's would
/// come through a thunk): the whole object, the arguments after it.
const CircleArea = struct {
    var reg: *const Registry = undefined;
    fn area(o: Obj, _: Generic(Shape, "area").Args) f64 {
        const v: *const f64 = @ptrCast(@alignCast(reg.fieldOf(o, "radius").?.ptr));
        return std.math.pi * v.* * v.*;
    }
};

test "ancestors make isA constant time" {
    const al = testing.allocator;
    var r: Registry = .{};
    defer r.deinit(al);
    const sq = try r.class(al, Square);
    const shape = r.idOf(Shape).?;
    const rect = r.idOf(Rect).?;
    const blob = try r.class(al, Blob);
    try testing.expect(r.isA(sq, shape));
    try testing.expect(r.isA(sq, rect));
    try testing.expect(r.isA(sq, sq));
    try testing.expect(!r.isA(rect, sq));
    try testing.expect(!r.isA(blob, rect));
    const anc = r.get(sq).?.type.class.ancestors;
    try testing.expectEqualSlices(TypeId, &.{ shape, rect, sq }, anc);
}
