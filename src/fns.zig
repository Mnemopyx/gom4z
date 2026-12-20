// SPDX-License-Identifier: MIT
// Copyright (c) 2026 the Graven authors. MIT-licensed, as Zig's runtime is (Mnemopyx, 2026-12-19): see LICENSE.

//! Functions exposed to run-time callers (Mnemopyx, 2026-12-20: calling
//! into statically compiled code at run time; the canonical example is a
//! calculator calling `std.math`, `examples/calc`).
//!
//! Opt-in, as classes are: a namespace (a Zig struct) joins by declaring
//! `pub const _fns = .all;` (every public non-generic function in it) or
//! `pub const _fns = .{ "sqrt", "pow" };` (those). `Functions.expose`
//! reflects over it at compile time: each function's parameter and return
//! types go into the type table (`Registry.zigType`), and a thunk is
//! generated with one uniform signature, `fn (args, ret) anyerror!void`,
//! which unpacks the arguments by their static types and calls the
//! function directly. Run-time code (a REPL, a script, an extension)
//! looks a function up by scoped name, checks the argument types against
//! its signature, and calls the thunk.
//!
//! Generic functions (`anytype`, `comptime` parameters, a return type
//! depending on them) have no single signature until instantiated: most of
//! `std.math` is generic. `at(f, .{f64})` instantiates one at the given
//! parameter types, so the wrapper exposing such code is a list of
//! one-liners: `pub const sqrt = fns.at(std.math.sqrt, .{f64});`.
//! Public constants of a namespace (`pi`) are exposed too.

const std = @import("std");
const Allocator = std.mem.Allocator;
const model = @import("model.zig");
const Registry = model.Registry;
const TypeId = model.TypeId;

/// The uniform call: `args[i]` points at argument i (of the function's
/// i-th parameter type), the result is written to `ret` (its return type;
/// nothing for `void`). An error the function returns is returned.
pub const Thunk = *const fn (args: []const *const anyopaque, ret: *anyopaque) anyerror!void;

/// A function as run-time code sees it.
pub const Function = struct {
    name: []const u8,
    /// The namespace it is in (`Registry.namespace`), `.none` for the root.
    scope: TypeId,
    params: []const TypeId,
    ret: TypeId,
    /// Whether it may return an error.
    fallible: bool,
    /// Its signature as a hash (parameter and return types by name): a
    /// caller compiled elsewhere checks it before binding.
    hash: u64,
    thunk: Thunk,
};

/// A constant as run-time code sees it.
pub const Constant = struct {
    name: []const u8,
    scope: TypeId,
    type: TypeId,
    ptr: *const anyopaque,
};

/// The functions and constants exposed.
pub const Functions = struct {
    list: std.ArrayList(Function) = .empty,
    constants: std.ArrayList(Constant) = .empty,

    pub fn deinit(fs: *Functions, al: Allocator) void {
        for (fs.list.items) |f| al.free(f.params);
        fs.list.deinit(al);
        fs.constants.deinit(al);
    }

    /// Exposes namespace `Ns` (tagged `_fns`) in scope `scope`.
    pub fn expose(fs: *Functions, r: *Registry, al: Allocator, scope: TypeId, comptime Ns: type) !void {
        if (!@hasDecl(Ns, "_fns")) @compileError(@typeName(Ns) ++ " does not expose functions (`pub const _fns = .all;`)");
        const all = comptime @TypeOf(Ns._fns) == @TypeOf(.all);
        const names = comptime if (all) @typeInfo(Ns).@"struct".decl_names else namesOf(Ns._fns);
        @setEvalBranchQuota(100_000);
        inline for (names) |name| {
            if (comptime std.mem.eql(u8, name, "_fns")) continue;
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
        const info = @typeInfo(@TypeOf(f)).@"fn";
        const R = info.return_type.?;
        const fallible = @typeInfo(R) == .error_union;
        const P = if (fallible) @typeInfo(R).error_union.payload else R;
        const params = try al.alloc(TypeId, info.param_types.len);
        errdefer al.free(params);
        var h = std.hash.Wyhash.init(0x6f6e);
        inline for (info.param_types, 0..) |T, i| {
            params[i] = try r.zigType(al, T.?);
            h.update(@typeName(T.?));
            h.update(",");
        }
        h.update("->");
        h.update(@typeName(R));
        try fs.list.append(al, .{
            .name = name,
            .scope = scope,
            .params = params,
            .ret = try r.zigType(al, P),
            .fallible = fallible,
            .hash = h.final(),
            .thunk = thunkOf(f),
        });
    }

    /// The function `name` in `scope`, if exposed.
    pub fn find(fs: *const Functions, scope: TypeId, name: []const u8) ?*const Function {
        for (fs.list.items) |*f| if (f.scope == scope and std.mem.eql(u8, f.name, name)) return f;
        return null;
    }

    /// The constant `name` in `scope`, if exposed.
    pub fn findConstant(fs: *const Functions, scope: TypeId, name: []const u8) ?*const Constant {
        for (fs.constants.items) |*c| if (c.scope == scope and std.mem.eql(u8, c.name, name)) return c;
        return null;
    }

    /// Calls `f` with `args` (their types checked against its parameters).
    pub fn call(f: *const Function, arg_types: []const TypeId, args: []const *const anyopaque, ret: *anyopaque) anyerror!void {
        if (args.len != f.params.len or arg_types.len != f.params.len) return error.WrongArgumentCount;
        for (arg_types, f.params) |a, p| if (a != p) return error.WrongArgumentType;
        return f.thunk(args, ret);
    }
};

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
        fn call(args: []const *const anyopaque, ret: *anyopaque) anyerror!void {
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
    const ns = try r.namespace(al, .none, "math");
    try fs.expose(&r, al, ns, Math);
    // The generic one is passed over; the rest are there.
    try std.testing.expect(fs.find(ns, "generic") == null);
    const f64_t = try r.zigType(al, f64);
    const sqrt = fs.find(ns, "sqrt").?;
    try std.testing.expectEqualSlices(TypeId, &.{f64_t}, sqrt.params);
    var x: f64 = 2;
    var out: f64 = 0;
    try Functions.call(sqrt, &.{f64_t}, &.{&x}, &out);
    try std.testing.expectEqual(@sqrt(2.0), out);
    var y: f64 = 10;
    try Functions.call(fs.find(ns, "pow").?, &.{ f64_t, f64_t }, &.{ &x, &y }, &out);
    try std.testing.expectEqual(1024, out);
    // Types checked at the call.
    try std.testing.expectError(error.WrongArgumentCount, Functions.call(sqrt, &.{}, &.{}, &out));
    const i64_t = try r.zigType(al, i64);
    try std.testing.expectError(error.WrongArgumentType, Functions.call(sqrt, &.{i64_t}, &.{&x}, &out));
    // Errors come back as errors.
    const div = fs.find(ns, "div").?;
    try std.testing.expect(div.fallible and div.ret == i64_t);
    var a: i64 = 7;
    var b: i64 = 2;
    var q: i64 = 0;
    try std.testing.expectError(error.UnexpectedRemainder, Functions.call(div, &.{ i64_t, i64_t }, &.{ &a, &b }, &q));
    // Constants.
    const pi = fs.findConstant(ns, "pi").?;
    try std.testing.expectEqual(f64_t, pi.type);
    try std.testing.expectEqual(std.math.pi, @as(*const f64, @ptrCast(@alignCast(pi.ptr))).*);
    // The same signature hashes the same.
    try std.testing.expectEqual(sqrt.hash, blk: {
        var fs2: Functions = .{};
        defer fs2.deinit(al);
        try fs2.add(&r, al, .none, "other", struct {
            fn g(v: f64) f64 {
                return v;
            }
        }.g);
        break :blk fs2.list.items[0].hash;
    });
}
