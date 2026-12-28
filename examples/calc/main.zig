// SPDX-License-Identifier: MIT
//! A calculator REPL: the canonical gom4z example (Mnemopyx, 2026-12-20).
//! It knows no function at compile time. `math.zig` exposes std.math
//! (`_fns = .all`); gom4z reflects over it, putting each function's
//! signature in the type table and generating a thunk; the REPL looks
//! names up at run time, converts its numbers to each parameter's type as
//! the table says, and calls through the thunk.
//!
//!     > r = 3
//!     > area = pi * r ^ 2
//!     28.274333882308138
//!     > sqrt(area / pi)
//!     3
//!     > fact(20)
//!     2432902008176640000
//!     > :fns
//!
//! Locals are assigned with `=`; `ans` is the last result. Names are
//! looked up among the locals, then the `math` namespace (`math.sqrt`
//! names it whole).
//!
//! Functions are defined at the prompt too, `f(x) = x^2 + 1`: a signature
//! made at run time in the type table, a thunk and a context, called like
//! a Zig function. Zig functions taking a function (`integrate(f: Fn(fn
//! (f64) f64), a, b)`) are handed either kind and call back through the
//! thunk; the signatures are compared by hash first.
//!
//!     > f(x) = x^2 + 1
//!     > integrate(f, 0, 3)
//!     12
//!     > root(h, 0, 2)

const std = @import("std");
const gom = @import("gom4z");
const Registry = gom.Registry;
const TypeId = gom.TypeId;
const Functions = gom.Functions;

/// A value at the prompt: a number, or a function (exposed or defined).
const Val = union(enum) {
    num: f64,
    func: *const gom.fns.Function,

    fn number(v: Val) !f64 {
        return switch (v) {
            .num => |x| x,
            .func => error.FunctionNotNumber,
        };
    }
};

/// A function typed at the prompt: `f(x, y) = body`.
const UserFn = struct {
    c: *Calc,
    params: []const []const u8,
    body: []const u8,
    depth: u32 = 0,

    /// Its thunk: the uniform call, as a Zig function's. Its arguments
    /// (all `f64`, its signature says) bound as locals while the body is
    /// evaluated, their old values put back after.
    fn thunk(ctx: ?*anyopaque, args: []const *const anyopaque, ret: *anyopaque) anyerror!void {
        const u: *UserFn = @ptrCast(@alignCast(ctx.?));
        if (u.depth > 200) return error.TooDeep;
        u.depth += 1;
        defer u.depth -= 1;
        const c = u.c;
        var saved: [8]?f64 = undefined;
        for (u.params, args, 0..) |n, a, i| {
            saved[i] = c.locals.get(n);
            try c.setLocal(n, @as(*const f64, @ptrCast(@alignCast(a))).*);
        }
        defer for (u.params, 0..) |n, i| {
            if (saved[i]) |old| c.setLocal(n, old) catch {} else if (c.locals.fetchOrderedRemove(n)) |kv| c.al.free(kv.key);
        };
        var p: Parser = .{ .c = c, .s = u.body };
        const v = try (try p.expr()).number();
        try p.end();
        @as(*f64, @ptrCast(@alignCast(ret))).* = v;
    }
};

pub const Calc = struct {
    al: std.mem.Allocator,
    r: Registry = .{},
    fs: Functions = .{},
    math: TypeId = .none,
    /// Where functions typed at the prompt are named.
    user: TypeId = .none,
    locals: std.StringArrayHashMapUnmanaged(f64) = .empty,
    defined: std.ArrayList(*UserFn) = .empty,

    pub fn init(c: *Calc) !void {
        c.math = try c.r.define(c.al, &.{ .name = "math", .kind = .namespace });
        c.user = try c.r.define(c.al, &.{ .name = "user", .kind = .namespace });
        try c.fs.expose(&c.r, c.al, c.math, @import("math.zig"));
    }

    pub fn deinit(c: *Calc) void {
        for (c.locals.keys()) |k| c.al.free(k);
        c.locals.deinit(c.al);
        for (c.defined.items) |u| {
            for (u.params) |n| c.al.free(n);
            c.al.free(u.params);
            c.al.free(u.body);
            c.al.destroy(u);
        }
        c.defined.deinit(c.al);
        for (c.fs.list.items) |f| if (f.scope == c.user) c.al.free(f.name);
        c.fs.deinit(c.al);
        c.r.deinit(c.al);
    }

    /// Evaluates one line: a value, or null (an assignment or a
    /// definition).
    pub fn eval(c: *Calc, line: []const u8) !?f64 {
        var p: Parser = .{ .c = c, .s = line };
        p.skip();
        const save = p.i;
        if (p.name()) |n| {
            // `name = expr`
            if (p.peek() == '=') {
                p.i += 1;
                const v = try (try p.expr()).number();
                try p.end();
                try c.setLocal(n, v);
                return null;
            }
            // `name(a, b) = expr`: a function defined.
            if (p.peek() == '(') {
                p.i += 1;
                var params: [8][]const u8 = undefined;
                var k: usize = 0;
                const ok = while (true) {
                    p.skip();
                    const pn = p.name() orelse break false;
                    if (k == params.len) break false;
                    params[k] = pn;
                    k += 1;
                    switch (p.peek()) {
                        ',' => p.i += 1,
                        ')' => {
                            p.i += 1;
                            break true;
                        },
                        else => break false,
                    }
                } else false;
                if (ok and p.peek() == '=') {
                    p.i += 1;
                    p.skip();
                    try c.define(n, params[0..k], p.s[p.i..]);
                    return null;
                }
            }
        }
        p.i = save;
        const v = try (try p.expr()).number();
        try p.end();
        try c.setLocal("ans", v);
        return v;
    }

    /// Defines `name(params) = body`: a signature made at run time (every
    /// parameter and the result `f64`), a thunk and its context.
    fn define(c: *Calc, name: []const u8, params: []const []const u8, body: []const u8) !void {
        const ps: [8]gom.TypeDef.Use = @splat(.of(f64));
        const sig = try c.r.define(c.al, &.{ .kind = .{ .@"fn" = .{ .param_types = ps[0..params.len], .return_type = .of(f64), .fallible = true } } });
        const u = try c.al.create(UserFn);
        const names = try c.al.alloc([]const u8, params.len);
        for (names, params) |*d, s| d.* = try c.al.dupe(u8, s);
        u.* = .{ .c = c, .params = names, .body = try c.al.dupe(u8, body) };
        try c.defined.append(c.al, u);
        _ = try c.fs.define(&c.r, c.al, c.user, try c.al.dupe(u8, name), sig, UserFn.thunk, u);
    }

    fn setLocal(c: *Calc, n: []const u8, v: f64) !void {
        const gop = try c.locals.getOrPut(c.al, n);
        if (!gop.found_existing) gop.key_ptr.* = try c.al.dupe(u8, n);
        gop.value_ptr.* = v;
    }

    /// A name's value: a local, an exposed constant, or a function.
    fn lookup(c: *Calc, n: []const u8) !Val {
        if (c.locals.get(n)) |v| return .{ .num = v };
        if (c.function(n)) |f| return .{ .func = f };
        const scope, const short = c.split(n);
        const k = c.fs.findConstant(scope, short) orelse return error.UnknownName;
        var buf: [16]u8 align(16) = undefined;
        @memcpy(buf[0..c.r.get(k.type).?.size], @as([*]const u8, @ptrCast(k.ptr)));
        return .{ .num = try fromBytes(&c.r, k.type, &buf) };
    }

    /// `math.sqrt` → (math, sqrt); `sqrt` → (math, sqrt) too.
    fn split(c: *Calc, n: []const u8) struct { TypeId, []const u8 } {
        if (std.mem.lastIndexOfScalar(u8, n, '.')) |d| {
            const scope = c.r.lookup(.none, n[0..d]) orelse return .{ .none, n };
            return .{ scope, n[d + 1 ..] };
        }
        return .{ c.math, n };
    }

    /// The function named `n`: one typed at the prompt first, else std.math.
    fn function(c: *Calc, n: []const u8) ?*const gom.fns.Function {
        if (std.mem.indexOfScalar(u8, n, '.') == null) if (c.fs.find(c.user, n)) |f| return f;
        const scope, const short = c.split(n);
        return c.fs.find(scope, short);
    }

    /// Calls the function `n` with `args`, each converted to its
    /// parameter's type by the type table (a function handed over only
    /// where the parameter's signature is its own: the hashes compared).
    fn call(c: *Calc, n: []const u8, args: []const Val) !f64 {
        const f = c.function(n) orelse return error.UnknownFunction;
        const sig = f.signature(&c.r);
        if (args.len != sig.param_types.len) return error.WrongArgumentCount;
        var bufs: [8][16]u8 align(16) = undefined;
        var ptrs: [8]*const anyopaque = undefined;
        if (args.len > bufs.len) return error.WrongArgumentCount;
        for (args, sig.param_types, 0..) |a, t, i| {
            switch (c.r.get(t).?.type) {
                .function => |want| {
                    const g = switch (a) {
                        .func => |g| g,
                        .num => return error.NumberNotFunction,
                    };
                    if (gom.serial.shapeHash(&c.r, want) != g.hash) return error.SignatureMismatch;
                    std.mem.bytesAsValue(gom.fns.Fn(fn (f64) f64), &bufs[i]).* = .{ .thunk = g.thunk, .ctx = g.ctx };
                },
                else => try toBytes(&c.r, t, try a.number(), &bufs[i]),
            }
            ptrs[i] = &bufs[i];
        }
        var out: [16]u8 align(16) = undefined;
        try Functions.call(&c.r, f, sig.param_types, ptrs[0..args.len], &out);
        return fromBytes(&c.r, sig.return_type, &out);
    }

    /// Every function and constant with its signature, from the type
    /// table.
    pub fn list(c: *Calc, w: *std.Io.Writer) !void {
        var b: [64]u8 = undefined;
        for (c.fs.list.items) |f| {
            const sig = f.signature(&c.r);
            try w.print("{s}{s}(", .{ if (f.scope == c.user) "user." else "", f.name });
            for (sig.param_types, 0..) |t, i| try w.print("{s}{s}", .{ if (i > 0) ", " else "", c.typeName(t, &b) });
            try w.print(") {s}{s}\n", .{ if (sig.fallible) "!" else "", c.typeName(sig.return_type, &b) });
        }
        for (c.fs.constants.items) |k| try w.print("{s}: {s} = {d}\n", .{ k.name, c.r.qualifiedName(k.type, &b), try (try c.lookup(k.name)).number() });
    }

    fn typeName(c: *Calc, t: TypeId, b: []u8) []const u8 {
        return switch (c.r.get(t).?.type) {
            .function => |s| blk: {
                const sig = c.r.get(s).?.type.@"fn";
                var w: std.Io.Writer = .fixed(b);
                w.writeAll("fn (") catch {};
                var nb: [32]u8 = undefined;
                for (sig.param_types, 0..) |p, i| w.print("{s}{s}", .{ if (i > 0) ", " else "", c.r.qualifiedName(p, &nb) }) catch {};
                w.print(") {s}", .{c.r.qualifiedName(sig.return_type, &nb)}) catch {};
                break :blk w.buffered();
            },
            else => c.r.qualifiedName(t, b),
        };
    }
};
const ints = .{ u8, u16, u32, u64, i8, i16, i32, i64 };

/// `v` as a value of type `t` (a float, a whole number, or a bool).
fn toBytes(r: *const Registry, t: TypeId, v: f64, buf: *[16]u8) !void {
    switch (r.get(t).?.type) {
        .float => |fl| switch (fl.bits) {
            32 => std.mem.bytesAsValue(f32, buf).* = @floatCast(v),
            64 => std.mem.bytesAsValue(f64, buf).* = v,
            else => return error.UnsupportedType,
        },
        .bool => buf[0] = @intFromBool(v != 0),
        .int => |i| {
            if (v != @trunc(v)) return error.NotAWholeNumber;
            inline for (ints) |T| if (@typeInfo(T).int.bits == i.bits and @typeInfo(T).int.signedness == i.signedness) {
                const signed = i.signedness == .signed;
                const top = std.math.ldexp(@as(f64, 1), if (signed) i.bits - 1 else i.bits);
                if (v >= top or v < (if (signed) -top else 0)) return error.OutOfRange;
                std.mem.bytesAsValue(T, buf).* = @intFromFloat(v);
                return;
            };
            return error.UnsupportedType;
        },
        else => return error.UnsupportedType,
    }
}

/// A value of type `t` as a number.
fn fromBytes(r: *const Registry, t: TypeId, buf: *const [16]u8) !f64 {
    switch (r.get(t).?.type) {
        .float => |fl| return switch (fl.bits) {
            32 => std.mem.bytesAsValue(f32, buf).*,
            64 => std.mem.bytesAsValue(f64, buf).*,
            else => error.UnsupportedType,
        },
        .bool => return @floatFromInt(buf[0]),
        .int => |i| {
            inline for (ints) |T| if (@typeInfo(T).int.bits == i.bits and @typeInfo(T).int.signedness == i.signedness)
                return @floatFromInt(std.mem.bytesAsValue(T, buf).*);
            return error.UnsupportedType;
        },
        else => return error.UnsupportedType,
    }
}

/// Expressions: + - * / % ^ (right to left), unary -, parentheses,
/// numbers, names, calls.
const Parser = struct {
    c: *Calc,
    s: []const u8,
    i: usize = 0,

    fn skip(p: *Parser) void {
        while (p.i < p.s.len and std.ascii.isWhitespace(p.s[p.i])) p.i += 1;
    }
    fn peek(p: *Parser) u8 {
        p.skip();
        return if (p.i < p.s.len) p.s[p.i] else 0;
    }
    fn end(p: *Parser) !void {
        if (p.peek() != 0) return error.UnexpectedText;
    }
    fn name(p: *Parser) ?[]const u8 {
        const from = p.i;
        if (p.i >= p.s.len or !(std.ascii.isAlphabetic(p.s[p.i]) or p.s[p.i] == '_')) return null;
        while (p.i < p.s.len and (std.ascii.isAlphanumeric(p.s[p.i]) or p.s[p.i] == '_' or p.s[p.i] == '.')) p.i += 1;
        return p.s[from..p.i];
    }

    fn expr(p: *Parser) anyerror!Val {
        const first = try p.term();
        if (p.peek() != '+' and p.peek() != '-') return first;
        var v = try first.number();
        while (true) switch (p.peek()) {
            '+' => {
                p.i += 1;
                v += try p.num(.term);
            },
            '-' => {
                p.i += 1;
                v -= try p.num(.term);
            },
            else => return .{ .num = v },
        };
    }

    fn num(p: *Parser, comptime which: enum { term, unary }) anyerror!f64 {
        const v = switch (which) {
            .term => try p.term(),
            .unary => try p.unary(),
        };
        return v.number();
    }
    fn term(p: *Parser) anyerror!Val {
        const first = try p.unary();
        const ch = p.peek();
        if (ch != '*' and ch != '/' and ch != '%') return first;
        var v = try first.number();
        while (true) switch (p.peek()) {
            '*' => {
                p.i += 1;
                v *= try p.num(.unary);
            },
            '/' => {
                p.i += 1;
                v /= try p.num(.unary);
            },
            '%' => {
                p.i += 1;
                v = @rem(v, try p.num(.unary));
            },
            else => return .{ .num = v },
        };
    }
    fn unary(p: *Parser) anyerror!Val {
        if (p.peek() == '-') {
            p.i += 1;
            return .{ .num = -(try p.num(.unary)) };
        }
        return p.power();
    }
    fn power(p: *Parser) anyerror!Val {
        const base = try p.atom();
        if (p.peek() == '^') {
            p.i += 1;
            return .{ .num = std.math.pow(f64, try base.number(), try p.num(.unary)) };
        }
        return base;
    }
    fn atom(p: *Parser) anyerror!Val {
        const ch = p.peek();
        if (ch == '(') {
            p.i += 1;
            const v = try p.expr();
            if (p.peek() != ')') return error.MissingParenthesis;
            p.i += 1;
            return v;
        }
        if (std.ascii.isDigit(ch) or ch == '.') {
            const from = p.i;
            while (p.i < p.s.len and (std.ascii.isDigit(p.s[p.i]) or p.s[p.i] == '.' or
                ((p.s[p.i] == 'e' or p.s[p.i] == 'E') and p.i + 1 < p.s.len and (std.ascii.isDigit(p.s[p.i + 1]) or p.s[p.i + 1] == '-'))))
            {
                if (p.s[p.i] == 'e' or p.s[p.i] == 'E') p.i += 1;
                p.i += 1;
            }
            return .{ .num = std.fmt.parseFloat(f64, p.s[from..p.i]) catch return error.BadNumber };
        }
        const n = p.name() orelse return error.ExpectedValue;
        if (p.peek() != '(') return p.c.lookup(n);
        p.i += 1;
        var args: [8]Val = undefined;
        var k: usize = 0;
        if (p.peek() != ')') while (true) {
            if (k == args.len) return error.WrongArgumentCount;
            args[k] = try p.expr();
            k += 1;
            switch (p.peek()) {
                ',' => p.i += 1,
                ')' => break,
                else => return error.MissingParenthesis,
            }
        };
        p.i += 1;
        return .{ .num = try p.c.call(n, args[0..k]) };
    }
};

pub fn main(init: std.process.Init) !void {
    var c: Calc = .{ .al = init.gpa };
    defer c.deinit();
    try c.init();

    var in_buf: [4096]u8 = undefined;
    var in = std.Io.File.stdin().reader(init.io, &in_buf);
    var out_buf: [4096]u8 = undefined;
    var out = std.Io.File.stdout().writer(init.io, &out_buf);
    const w = &out.interface;
    try w.print("gom4z calculator: {d} functions from std.math, called at run time. :fns lists them, :q quits.\n", .{c.fs.list.items.len});
    while (true) {
        try w.writeAll("> ");
        try w.flush();
        const line = in.interface.takeDelimiter('\n') catch break orelse break;
        const t = std.mem.trim(u8, line, " \t\r");
        if (t.len == 0) continue;
        if (std.mem.eql(u8, t, ":q")) break;
        if (std.mem.eql(u8, t, ":fns")) {
            try c.list(w);
            continue;
        }
        if (std.mem.eql(u8, t, ":vars")) {
            for (c.locals.keys(), c.locals.values()) |k, v| try w.print("{s} = {d}\n", .{ k, v });
            continue;
        }
        if (c.eval(t)) |v| {
            if (v) |x| try w.print("{d}\n", .{x});
        } else |e| try w.print("error: {t}\n", .{e});
    }
    try w.flush();
}

test "the calculator: locals, constants, std.math through thunks, typed parameters" {
    var c: Calc = .{ .al = std.testing.allocator };
    defer c.deinit();
    try c.init();
    try std.testing.expectEqual(null, try c.eval("r = 3"));
    const area = (try c.eval("area = pi * r ^ 2")) orelse try c.eval("area");
    try std.testing.expectApproxEqAbs(std.math.pi * 9, area.?, 1e-12);
    try std.testing.expectApproxEqAbs(3, (try c.eval("sqrt(area / pi)")).?, 1e-12);
    try std.testing.expectEqual(1024, (try c.eval("pow(2, 10)")).?);
    try std.testing.expectEqual(1024, (try c.eval("math.pow(2, 10)")).?);
    try std.testing.expectEqual(3, (try c.eval("log(2, 8)")).?);
    try std.testing.expectEqual(2432902008176640000, (try c.eval("fact(20)")).?);
    try std.testing.expectEqual(6, (try c.eval("gcd(12, 18)")).?);
    try std.testing.expectEqual(1, (try c.eval("isPrime(97)")).?);
    try std.testing.expectEqual(2, (try c.eval("ans + 1")).?);
    try std.testing.expectEqual(-8, (try c.eval("-2 ^ 3")).?);
    try std.testing.expectApproxEqAbs(5, (try c.eval("hypot(3, 4)")).?, 1e-12);
    // Errors the type table catches, and an error the function returns.
    try std.testing.expectError(error.NotAWholeNumber, c.eval("gcd(1.5, 2)"));
    try std.testing.expectError(error.OutOfRange, c.eval("fact(-1)"));
    try std.testing.expectError(error.Overflow, c.eval("fact(30)"));
    try std.testing.expectError(error.WrongArgumentCount, c.eval("sqrt(1, 2)"));
    try std.testing.expectError(error.UnknownFunction, c.eval("nope(1)"));
    try std.testing.expectError(error.UnknownName, c.eval("x + 1"));
}

test "the calculator: functions typed at the prompt, handed to Zig functions taking a function" {
    var c: Calc = .{ .al = std.testing.allocator };
    defer c.deinit();
    try c.init();
    // Defined at run time: a signature made then, a thunk with a context.
    try std.testing.expectEqual(null, try c.eval("f(x) = x^2 + 1"));
    try std.testing.expectEqual(10, (try c.eval("f(3)")).?);
    try std.testing.expectEqual(null, try c.eval("k = 2"));
    try std.testing.expectEqual(null, try c.eval("g(x, y) = k * x + y"));
    try std.testing.expectEqual(7, (try c.eval("g(2, 3)")).?);
    // The parameter shadows a local only while the body runs.
    try std.testing.expectEqual(null, try c.eval("x = 100"));
    try std.testing.expectEqual(5, (try c.eval("f(2)")).?);
    try std.testing.expectEqual(100, (try c.eval("x")).?);
    // Handed to Zig: integrate(f: Fn(fn (f64) f64), a, b) calls it back.
    try std.testing.expectApproxEqAbs(12, (try c.eval("integrate(f, 0, 3)")).?, 1e-9);
    try std.testing.expectApproxEqAbs(2, (try c.eval("integrate(sin, 0, pi)")).?, 1e-9);
    try std.testing.expectEqual(null, try c.eval("h(x) = x^3 - 2"));
    try std.testing.expectApproxEqAbs(std.math.cbrt(@as(f64, 2)), (try c.eval("root(h, 0, 2)")).?, 1e-12);
    try std.testing.expectApproxEqAbs(6, (try c.eval("slope(f, 3)")).?, 1e-6);
    // Signatures checked by hash: g takes two numbers, not one.
    try std.testing.expectError(error.SignatureMismatch, c.eval("integrate(g, 0, 1)"));
    try std.testing.expectError(error.SignatureMismatch, c.eval("integrate(pow, 0, 1)"));
    try std.testing.expectError(error.NumberNotFunction, c.eval("integrate(3, 0, 1)"));
    try std.testing.expectError(error.FunctionNotNumber, c.eval("f + 1"));
    // An error inside a function typed at the prompt comes back out
    // through Zig's call.
    try std.testing.expectEqual(null, try c.eval("bad(x) = x + nope"));
    try std.testing.expectError(error.UnknownName, c.eval("integrate(bad, 0, 1)"));
}
