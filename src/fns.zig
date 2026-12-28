// SPDX-License-Identifier: MIT
// Copyright (c) 2026 the Graven authors. MIT-licensed, as Zig's runtime is (Mnemopyx, 2026-12-19): see LICENSE.

//! Functions across the line between statically compiled code and code
//! made at run time (Mnemopyx, 2026-12-20; the canonical example is a
//! calculator calling `std.math`, `examples/calc`).
//!
//! - **Function types are types.** A Zig `fn` type goes into the table as
//!   a `.signature` (its parameters, its result, whether it may fail); a
//!   function as a value, `Fn(F)`, is a `.function` of that signature: a
//!   thunk and its context, two pointers. Its hash is the signature's
//!   shape (`serial.shapeHash`): code compiled elsewhere computes the same.
//! - **Exposing Zig functions.** Opt-in, as classes are: a namespace (a
//!   Zig struct, or a class) declares `pub const _fns = .all;` (every
//!   public non-generic function) or a list of names. `Functions.expose`
//!   reflects over it at compile time and generates, per function, a thunk
//!   with one uniform signature (`Thunk`) that unpacks the arguments by
//!   their static types and calls the function directly. Generic functions
//!   are instantiated first: `at(std.math.sqrt, .{f64})`.
//! - **Methods.** A function whose first parameter is `*C` or `*const C`
//!   (`C` a class) takes its receiver as an object: `Functions.callMethod`
//!   checks the object is a `C` (or extends it) and passes its `C` part.
//! - **Functions made at run time.** `Functions.define` adds one from a
//!   signature (`TypeDef`, `Registry.define`), a thunk and a context: a script's
//!   function. Zig code holding an `Fn(F)` calls it, typed, after `bind`
//!   has checked the hashes agree.
//! - **Interfaces.** `VTable(I)`: one `Fn` per function of interface `I`
//!   (a struct of `fn` types taking the receiver as an `Obj`); `Dyn(I)` is
//!   an object with its vtable. A Zig class fills one at compile time
//!   (`vtableOf`); code made at run time fills one by name, each checked.

const std = @import("std");
const Allocator = std.mem.Allocator;
const model = @import("model.zig");
const serial = @import("serial.zig");
const Registry = model.Registry;
const TypeId = model.TypeId;
const Obj = model.Obj;

/// The uniform call: `ctx` is the function's own (null for Zig
/// functions; a script's closure), `args[i]` points at argument i (of the
/// signature's i-th parameter type), the result is written to `ret` (its
/// result type; nothing for `void`). An error the function returns is
/// returned.
pub const Thunk = *const fn (ctx: ?*anyopaque, args: []const *const anyopaque, ret: *anyopaque) anyerror!void;

/// A function as run-time code sees it.
pub const Function = struct {
    name: []const u8,
    /// Where its name is: a namespace or class (`.none`: the root).
    scope: TypeId,
    /// Its type (a `.signature`).
    type: TypeId,
    /// Its signature's shape: callers compiled elsewhere check it.
    hash: u64,
    thunk: Thunk,
    ctx: ?*anyopaque = null,
    /// A method's class (its first parameter is that class's part).
    receiver: TypeId = .none,

    pub fn signature(f: *const Function, r: *const Registry) model.Signature {
        return r.get(f.type).?.type.signature;
    }
};

/// A constant as run-time code sees it.
pub const Constant = struct {
    name: []const u8,
    scope: TypeId,
    type: TypeId,
    ptr: *const anyopaque,
};

/// A function value of Zig function type `F` (`fn (f64) f64`): what a
/// struct field or a parameter holds to be handed a function, made in Zig
/// or at run time. In the type table: a `.function` of `F`'s signature.
pub fn Fn(comptime F: type) type {
    const info = @typeInfo(F).@"fn";
    const R = info.return_type.?;
    const Payload = if (@typeInfo(R) == .error_union) @typeInfo(R).error_union.payload else R;
    return struct {
        const Self = @This();
        pub const gom_fn = F;
        thunk: ?Thunk = null,
        ctx: ?*anyopaque = null,

        /// A Zig function of type `F`.
        pub fn of(comptime f: F) Self {
            return .{ .thunk = thunkOf(f) };
        }

        /// `f` (exposed or made at run time), if its signature is `F`'s:
        /// the hashes compared.
        pub fn bind(r: *Registry, al: Allocator, f: *const Function) !Self {
            const t = try r.zigType(al, F);
            if (serial.shapeHash(r, t) != f.hash) return error.SignatureMismatch;
            return .{ .thunk = f.thunk, .ctx = f.ctx };
        }

        pub fn isNull(self: Self) bool {
            return self.thunk == null;
        }

        /// Calls it with `args` (a tuple of `F`'s parameters).
        pub fn call(self: Self, args: std.meta.ArgsTuple(F)) anyerror!Payload {
            var ptrs: [info.param_types.len]*const anyopaque = undefined;
            inline for (0..info.param_types.len) |i| ptrs[i] = @ptrCast(&args[i]);
            var out: Payload = undefined;
            try (self.thunk orelse return error.NullFunction)(self.ctx, &ptrs, @ptrCast(&out));
            return out;
        }
    };
}

/// The functions and constants exposed.
pub const Functions = struct {
    list: std.ArrayList(Function) = .empty,
    constants: std.ArrayList(Constant) = .empty,

    pub fn deinit(fs: *Functions, al: Allocator) void {
        fs.list.deinit(al);
        fs.constants.deinit(al);
    }

    /// Exposes namespace `Ns` (tagged `_fns`) in scope `scope`. In a class
    /// (`scope` its type), functions taking the class first are methods.
    pub fn expose(fs: *Functions, r: *Registry, al: Allocator, scope: TypeId, comptime Ns: type) !void {
        if (!@hasDecl(Ns, "_fns")) @compileError(@typeName(Ns) ++ " does not expose functions (`pub const _fns = .all;`)");
        const all = comptime @TypeOf(Ns._fns) == @TypeOf(.all);
        const names = comptime if (all) @typeInfo(Ns).@"struct".decl_names else namesOf(Ns._fns);
        @setEvalBranchQuota(100_000);
        inline for (names) |name| {
            if (comptime std.mem.eql(u8, name, "_fns") or std.mem.eql(u8, name, "_class") or std.mem.eql(u8, name, "_fields")) continue;
            const v = @field(Ns, name);
            const V = @TypeOf(v);
            switch (@typeInfo(V)) {
                .@"fn" => |info| {
                    if (comptime info.is_generic) {
                        if (!all) @compileError(name ++ " is generic: expose an instance (`fns.at(f, .{f64})`)");
                    } else try fs.add(r, al, scope, name, v);
                },
                .comptime_float => try fs.constant(r, al, scope, name, f64, v),
                .comptime_int => try fs.constant(r, al, scope, name, i64, v),
                .float, .int, .bool => try fs.constant(r, al, scope, name, V, v),
                else => {},
            }
        }
    }

    fn constant(fs: *Functions, r: *Registry, al: Allocator, scope: TypeId, comptime name: []const u8, comptime T: type, comptime v: anytype) !void {
        const S = struct {
            const value: T = v;
        };
        try fs.constants.append(al, .{ .name = name, .scope = scope, .type = try r.zigType(al, T), .ptr = &S.value });
    }

    /// Exposes `f` (not generic) as `name` in `scope`.
    pub fn add(fs: *Functions, r: *Registry, al: Allocator, scope: TypeId, name: []const u8, comptime f: anytype) !void {
        const F = @TypeOf(f);
        const t = try r.zigType(al, F);
        try fs.list.append(al, .{
            .name = name,
            .scope = scope,
            .type = t,
            .hash = serial.shapeHash(r, t),
            .thunk = thunkOf(f),
            .receiver = try receiverOf(r, al, F),
        });
    }

    /// Adds a function made at run time: signature `sig`
    /// (`Registry.signature`), called through `thunk` with `ctx`.
    pub fn define(fs: *Functions, r: *const Registry, al: Allocator, scope: TypeId, name: []const u8, sig: TypeId, thunk: Thunk, ctx: ?*anyopaque) !*const Function {
        if (r.get(sig).?.type != .signature) return error.NotASignature;
        try fs.list.append(al, .{ .name = name, .scope = scope, .type = sig, .hash = serial.shapeHash(r, sig), .thunk = thunk, .ctx = ctx });
        return &fs.list.items[fs.list.items.len - 1];
    }

    /// The function `name` in `scope`, if there is one (the latest
    /// defined, where a name was defined again).
    pub fn find(fs: *const Functions, scope: TypeId, name: []const u8) ?*const Function {
        var i = fs.list.items.len;
        while (i > 0) {
            i -= 1;
            const f = &fs.list.items[i];
            if (f.scope == scope and std.mem.eql(u8, f.name, name)) return f;
        }
        return null;
    }

    /// The constant `name` in `scope`, if exposed.
    pub fn findConstant(fs: *const Functions, scope: TypeId, name: []const u8) ?*const Constant {
        for (fs.constants.items) |*c| if (c.scope == scope and std.mem.eql(u8, c.name, name)) return c;
        return null;
    }

    /// Calls `f` with `args` of types `arg_types` (checked against its
    /// signature).
    pub fn call(r: *const Registry, f: *const Function, arg_types: []const TypeId, args: []const *const anyopaque, ret: *anyopaque) anyerror!void {
        const sig = f.signature(r);
        if (args.len != sig.params.len or arg_types.len != sig.params.len) return error.WrongArgumentCount;
        for (arg_types, sig.params) |a, p| if (a != p) return error.WrongArgumentType;
        return f.thunk(f.ctx, args, ret);
    }

    /// Calls method `f` on `obj` (a `f.receiver`, or a class extending
    /// it) with the rest of its arguments.
    pub fn callMethod(r: *const Registry, f: *const Function, obj: Obj, arg_types: []const TypeId, args: []const *const anyopaque, ret: *anyopaque) anyerror!void {
        if (f.receiver == .none) return error.NotAMethod;
        const part = r.part(obj, f.receiver) orelse return error.WrongReceiver;
        const sig = f.signature(r);
        if (args.len + 1 != sig.params.len or arg_types.len != args.len) return error.WrongArgumentCount;
        for (arg_types, sig.params[1..]) |a, p| if (a != p) return error.WrongArgumentType;
        var all: [16]*const anyopaque = undefined;
        if (args.len + 1 > all.len) return error.WrongArgumentCount;
        const self: *const anyopaque = @ptrCast(part.ptr);
        all[0] = @ptrCast(&self);
        @memcpy(all[1 .. args.len + 1], args);
        return f.thunk(f.ctx, all[0 .. args.len + 1], ret);
    }
};

/// The class a function's first parameter is a part of (`*C`), if any.
fn receiverOf(r: *Registry, al: Allocator, comptime F: type) !TypeId {
    const ps = @typeInfo(F).@"fn".param_types;
    if (ps.len == 0) return .none;
    const P = ps[0].?;
    switch (@typeInfo(P)) {
        .pointer => |p| if (p.size == .one and comptime model.isClass(p.child)) return r.class(al, p.child),
        else => {},
    }
    return .none;
}

fn namesOf(comptime list: anytype) []const [:0]const u8 {
    comptime {
        var out: []const [:0]const u8 = &.{};
        for (list) |n| out = out ++ .{@as([:0]const u8, n ++ "")};
        return out;
    }
}

/// The thunk calling `f`: arguments unpacked by their static types.
pub fn thunkOf(comptime f: anytype) Thunk {
    const info = @typeInfo(@TypeOf(f)).@"fn";
    const R = info.return_type.?;
    return struct {
        fn call(_: ?*anyopaque, args: []const *const anyopaque, ret: *anyopaque) anyerror!void {
            var tuple: std.meta.ArgsTuple(@TypeOf(f)) = undefined;
            inline for (info.param_types, 0..) |T, i| tuple[i] = @as(*const T.?, @ptrCast(@alignCast(args[i]))).*;
            const r = @call(.auto, f, tuple);
            if (@typeInfo(R) == .error_union) {
                const v = try r;
                if (@TypeOf(v) != void) @as(*@TypeOf(v), @ptrCast(@alignCast(ret))).* = v;
            } else if (R != void) @as(*R, @ptrCast(@alignCast(ret))).* = r;
        }
    }.call;
}

/// Generic function `f` instantiated at parameter types `types` (each
/// `anytype` parameter given one): a plain function to expose.
pub fn at(comptime f: anytype, comptime types: anytype) At(f, types) {
    const A = types;
    return switch (A.len) {
        1 => struct {
            fn g(a: A[0]) @TypeOf(f(@as(A[0], undefined))) {
                return f(a);
            }
        }.g,
        2 => struct {
            fn g(a: A[0], b: A[1]) @TypeOf(f(@as(A[0], undefined), @as(A[1], undefined))) {
                return f(a, b);
            }
        }.g,
        3 => struct {
            fn g(a: A[0], b: A[1], c: A[2]) @TypeOf(f(@as(A[0], undefined), @as(A[1], undefined), @as(A[2], undefined))) {
                return f(a, b, c);
            }
        }.g,
        else => @compileError("fns.at: 1 to 3 parameters"),
    };
}

fn At(comptime f: anytype, comptime A: anytype) type {
    return switch (A.len) {
        1 => fn (A[0]) @TypeOf(f(@as(A[0], undefined))),
        2 => fn (A[0], A[1]) @TypeOf(f(@as(A[0], undefined), @as(A[1], undefined))),
        3 => fn (A[0], A[1], A[2]) @TypeOf(f(@as(A[0], undefined), @as(A[1], undefined), @as(A[2], undefined))),
        else => @compileError("fns.at: 1 to 3 parameters"),
    };
}

// ---------------------------------------------------------- interfaces

/// Interface `I`'s vtable: one `Fn` per declared function. `I` is a
/// struct tagged `pub const _interface = .{};` whose public declarations
/// are function types taking the receiver first as an `Obj`:
/// `pub const area = fn (Obj) f64;`.
pub fn VTable(comptime I: type) type {
    if (!@hasDecl(I, "_interface")) @compileError(@typeName(I) ++ " is not an interface (`pub const _interface = .{};`)");
    const names = comptime methodNames(I);
    var types: [names.len]type = undefined;
    var attrs: [names.len]std.builtin.Type.Struct.FieldAttributes = undefined;
    for (names, 0..) |n, i| {
        types[i] = Fn(@field(I, n));
        attrs[i] = .{ .default_value_ptr = &Fn(@field(I, n)){} };
    }
    return @Struct(.auto, null, names, &types, &attrs);
}

fn methodNames(comptime I: type) []const [:0]const u8 {
    comptime {
        var out: []const [:0]const u8 = &.{};
        for (@typeInfo(I).@"struct".decl_names) |n| {
            const v = @field(I, n);
            if (@TypeOf(v) == type and @typeInfo(v) == .@"fn") out = out ++ .{n};
        }
        return out;
    }
}

/// An object and its vtable for interface `I`: what Zig code calls
/// without knowing the object's class, or whether it was compiled with
/// it.
pub fn Dyn(comptime I: type) type {
    return struct {
        const Self = @This();
        obj: Obj,
        vtable: *const VTable(I),

        /// Calls `name` on the object with the rest of the arguments.
        pub fn call(d: Self, comptime name: []const u8, rest: anytype) anyerror!CallResult(I, name) {
            return @field(d.vtable, name).call(.{d.obj} ++ rest);
        }
    };
}

fn CallResult(comptime I: type, comptime name: []const u8) type {
    const R = @typeInfo(@field(I, name)).@"fn".return_type.?;
    return if (@typeInfo(R) == .error_union) @typeInfo(R).error_union.payload else R;
}

/// Class `C`'s vtable for interface `I`, made at compile time from `C`'s
/// functions of the same names (each taking `*C` or `*const C` first;
/// the object's `C` part is passed).
pub fn vtableOf(comptime I: type, comptime C: type) *const VTable(I) {
    const V = VTable(I);
    const S = struct {
        const table: V = blk: {
            var v: V = .{};
            for (methodNames(I)) |n| {
                const Sig = @field(I, n);
                @field(v, n) = Fn(Sig).of(adapt(Sig, C, @field(C, n)));
            }
            break :blk v;
        };
    };
    return &S.table;
}

/// `m` (taking `*C` first) as a function of type `Sig` (taking the
/// object first).
fn adapt(comptime Sig: type, comptime C: type, comptime m: anytype) Sig {
    const L = comptime model.layoutOf(C);
    const off = L.offsets[L.offsets.len - 1];
    const ps = @typeInfo(Sig).@"fn".param_types;
    const R = @typeInfo(Sig).@"fn".return_type.?;
    return switch (ps.len) {
        1 => struct {
            fn g(o: Obj) R {
                return m(@ptrCast(@alignCast(o.bytes() + off)));
            }
        }.g,
        2 => struct {
            fn g(o: Obj, a: ps[1].?) R {
                return m(@ptrCast(@alignCast(o.bytes() + off)), a);
            }
        }.g,
        3 => struct {
            fn g(o: Obj, a: ps[1].?, b: ps[2].?) R {
                return m(@ptrCast(@alignCast(o.bytes() + off)), a, b);
            }
        }.g,
        else => @compileError("interface functions: the receiver and up to 2 more parameters"),
    };
}

/// A vtable for `I` filled from functions found by name in `scope` (made
/// at run time, say), each one's signature checked against `I`'s.
pub fn vtableFrom(comptime I: type, r: *Registry, al: Allocator, fs: *const Functions, scope: TypeId) !VTable(I) {
    var v: VTable(I) = .{};
    inline for (comptime methodNames(I)) |n| {
        const f = fs.find(scope, n) orelse return error.MissingFunction;
        @field(v, n) = try Fn(@field(I, n)).bind(r, al, f);
    }
    return v;
}

// --------------------------------------------------------------- tests

test "functions exposed from a tagged namespace, called through their thunks" {
    const al = std.testing.allocator;
    var r: Registry = .{};
    defer r.deinit(al);
    var fs: Functions = .{};
    defer fs.deinit(al);
    const Math = struct {
        pub const _fns = .all;
        pub const pi = std.math.pi;
        pub const sqrt = at(std.math.sqrt, .{f64});
        pub fn pow(x: f64, y: f64) f64 {
            return std.math.pow(f64, x, y);
        }
        pub fn div(x: i64, y: i64) !i64 {
            return std.math.divExact(i64, x, y);
        }
        pub fn generic(x: anytype) @TypeOf(x) {
            return x;
        }
    };
    const ns = try r.define(al, &.{ .name = "math", .kind = .namespace });
    try fs.expose(&r, al, ns, Math);
    // The generic one is passed over; the rest are there.
    try std.testing.expect(fs.find(ns, "generic") == null);
    const f64_t = try r.zigType(al, f64);
    const sqrt = fs.find(ns, "sqrt").?;
    // Its type is a signature in the table.
    try std.testing.expectEqualSlices(TypeId, &.{f64_t}, sqrt.signature(&r).params);
    try std.testing.expectEqual(f64_t, sqrt.signature(&r).ret);
    var x: f64 = 2;
    var out: f64 = 0;
    try Functions.call(&r, sqrt, &.{f64_t}, &.{&x}, &out);
    try std.testing.expectEqual(@sqrt(2.0), out);
    var y: f64 = 10;
    try Functions.call(&r, fs.find(ns, "pow").?, &.{ f64_t, f64_t }, &.{ &x, &y }, &out);
    try std.testing.expectEqual(1024, out);
    // Types checked at the call.
    try std.testing.expectError(error.WrongArgumentCount, Functions.call(&r, sqrt, &.{}, &.{}, &out));
    const i64_t = try r.zigType(al, i64);
    try std.testing.expectError(error.WrongArgumentType, Functions.call(&r, sqrt, &.{i64_t}, &.{&x}, &out));
    // Errors come back as errors.
    const div = fs.find(ns, "div").?;
    try std.testing.expect(div.signature(&r).fallible and div.signature(&r).ret == i64_t);
    var a: i64 = 7;
    var b: i64 = 2;
    var q: i64 = 0;
    try std.testing.expectError(error.UnexpectedRemainder, Functions.call(&r, div, &.{ i64_t, i64_t }, &.{ &a, &b }, &q));
    // Constants.
    const pi = fs.findConstant(ns, "pi").?;
    try std.testing.expectEqual(f64_t, pi.type);
    try std.testing.expectEqual(std.math.pi, @as(*const f64, @ptrCast(@alignCast(pi.ptr))).*);
    // A signature made at run time hashes as the Zig one does.
    const made = try r.define(al, &.{ .kind = .{ .signature = .{ .params = &.{.{ .id = f64_t }}, .ret = .{ .id = f64_t } } } });
    try std.testing.expectEqual(sqrt.hash, serial.shapeHash(&r, made));
    // Typed from Zig: bound after the hashes are compared.
    const F = Fn(fn (f64) f64);
    const bound = try F.bind(&r, al, sqrt);
    try std.testing.expectEqual(@sqrt(9.0), try bound.call(.{9}));
    try std.testing.expectError(error.SignatureMismatch, F.bind(&r, al, fs.find(ns, "pow").?));
}

const Counter = struct {
    pub const _class = .{};
    pub const _fns = .all;
    n: i64 = 0,
    pub fn bump(c: *Counter, by: i64) i64 {
        c.n += by;
        return c.n;
    }
    pub fn get(c: *const Counter) i64 {
        return c.n;
    }
};
const Stepper = struct {
    pub const _class = .{ .extends = Counter };
    step: i64 = 5,
};
const Other = struct {
    pub const _class = .{};
    x: u8 = 0,
};

test "methods: the receiver an object, checked by class" {
    const al = std.testing.allocator;
    var r: Registry = .{};
    defer r.deinit(al);
    var fs: Functions = .{};
    defer fs.deinit(al);
    const counter = try r.class(al, Counter);
    try fs.expose(&r, al, counter, Counter);
    const bump = fs.find(counter, "bump").?;
    try std.testing.expectEqual(counter, bump.receiver);
    // An object of a class extending Counter is a Counter.
    const s = try r.create(al, try r.class(al, Stepper));
    defer r.destroy(al, s);
    const i64_t = try r.zigType(al, i64);
    var by: i64 = 3;
    var out: i64 = 0;
    try Functions.callMethod(&r, bump, s, &.{i64_t}, &.{&by}, &out);
    try Functions.callMethod(&r, bump, s, &.{i64_t}, &.{&by}, &out);
    try std.testing.expectEqual(6, out);
    try Functions.callMethod(&r, fs.find(counter, "get").?, s, &.{}, &.{}, &out);
    try std.testing.expectEqual(6, out);
    // Anything else is refused.
    const other = try r.create(al, try r.class(al, Other));
    defer r.destroy(al, other);
    try std.testing.expectError(error.WrongReceiver, Functions.callMethod(&r, bump, other, &.{i64_t}, &.{&by}, &out));
}

const Shape = struct {
    pub const _interface = .{};
    pub const area = fn (Obj) f64;
    pub const scale = fn (Obj, f64) void;
};
const Square = struct {
    pub const _class = .{};
    side: f64 = 2,
    pub fn area(s: *const Square) f64 {
        return s.side * s.side;
    }
    pub fn scale(s: *Square, k: f64) void {
        s.side *= k;
    }
};

test "interfaces: a Zig class's vtable, and one made at run time, called alike" {
    const al = std.testing.allocator;
    var r: Registry = .{};
    defer r.deinit(al);
    const sq = try r.create(al, try r.class(al, Square));
    defer r.destroy(al, sq);
    const d: Dyn(Shape) = .{ .obj = sq, .vtable = vtableOf(Shape, Square) };
    try std.testing.expectEqual(4, try d.call("area", .{}));
    try d.call("scale", .{3});
    try std.testing.expectEqual(36, try d.call("area", .{}));

    // Functions made at run time (as a script would), found by name and
    // checked against the interface's signatures.
    var fs: Functions = .{};
    defer fs.deinit(al);
    const obj_t = try r.zigType(al, Obj);
    const f64_t = try r.zigType(al, f64);
    const void_t = try r.zigType(al, void);
    const Script = struct {
        fn area(ctx: ?*anyopaque, args: []const *const anyopaque, ret: *anyopaque) anyerror!void {
            const k: *const f64 = @ptrCast(@alignCast(ctx.?));
            _ = args;
            @as(*f64, @ptrCast(@alignCast(ret))).* = k.*;
        }
        fn scale(_: ?*anyopaque, _: []const *const anyopaque, _: *anyopaque) anyerror!void {}
    };
    var fixed: f64 = 7;
    const ns = try r.define(al, &.{ .name = "script", .kind = .namespace });
    _ = try fs.define(&r, al, ns, "area", try r.define(al, &.{ .kind = .{ .signature = .{ .params = &.{.{ .id = obj_t }}, .ret = .{ .id = f64_t } } } }), Script.area, &fixed);
    // A wrong signature is caught when the vtable is filled.
    _ = try fs.define(&r, al, ns, "scale", try r.define(al, &.{ .kind = .{ .signature = .{ .params = &.{.{ .id = obj_t }}, .ret = .{ .id = void_t } } } }), Script.scale, null);
    try std.testing.expectError(error.SignatureMismatch, vtableFrom(Shape, &r, al, &fs, ns));
    _ = try fs.define(&r, al, ns, "scale", try r.define(al, &.{ .kind = .{ .signature = .{ .params = &.{ .{ .id = obj_t }, .{ .id = f64_t } }, .ret = .{ .id = void_t } } } }), Script.scale, null);
    const vt = try vtableFrom(Shape, &r, al, &fs, ns);
    const d2: Dyn(Shape) = .{ .obj = sq, .vtable = &vt };
    try std.testing.expectEqual(7, try d2.call("area", .{}));
}

const Holder = struct {
    pub const _class = .{};
    on_change: Fn(fn (f64) f64) = .{},
    k: f64 = 1,
};

test "a function value held in a struct field is a typed .function in the table" {
    const al = std.testing.allocator;
    var r: Registry = .{};
    defer r.deinit(al);
    const t = try r.class(al, Holder);
    const part = r.get(r.get(t).?.type.class.part).?.type.@"struct";
    const ft = r.get(part.fields[0].type).?;
    try std.testing.expect(ft.type == .function);
    try std.testing.expectEqual(@as(u32, 2 * @sizeOf(usize)), ft.size);
    const sig = r.get(ft.type.function).?.type.signature;
    try std.testing.expectEqual(1, sig.params.len);
    // Not saved: a function value means nothing in another process.
    try std.testing.expect(!serial.writable(&r, part.fields[0].type));
}
