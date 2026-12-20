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

const std = @import("std");
const gom = @import("gom4z");
const Registry = gom.Registry;
const TypeId = gom.TypeId;
const Functions = gom.Functions;

pub const Calc = struct {
    al: std.mem.Allocator,
    r: Registry = .{},
    fs: Functions = .{},
    math: TypeId = .none,
    locals: std.StringArrayHashMapUnmanaged(f64) = .empty,

    pub fn init(c: *Calc) !void {
        c.math = try c.r.namespace(c.al, .none, "math");
        try c.fs.expose(&c.r, c.al, c.math, @import("math.zig"));
    }

    pub fn deinit(c: *Calc) void {
        for (c.locals.keys()) |k| c.al.free(k);
        c.locals.deinit(c.al);
        c.fs.deinit(c.al);
        c.r.deinit(c.al);
    }

    /// Evaluates one line: a value, or null (an assignment).
    pub fn eval(c: *Calc, line: []const u8) !?f64 {
        var p: Parser = .{ .c = c, .s = line };
        p.skip();
        // `name = expr`
        const save = p.i;
        if (p.name()) |n| {
            p.skip();
            if (p.peek() == '=') {
                p.i += 1;
                const v = try p.expr();
                try p.end();
                const gop = try c.locals.getOrPut(c.al, n);
                if (!gop.found_existing) gop.key_ptr.* = try c.al.dupe(u8, n);
                gop.value_ptr.* = v;
                return null;
            }
        }
        p.i = save;
        const v = try p.expr();
        try p.end();
        try c.setLocal("ans", v);
        return v;
    }

    fn setLocal(c: *Calc, n: []const u8, v: f64) !void {
        const gop = try c.locals.getOrPut(c.al, n);
        if (!gop.found_existing) gop.key_ptr.* = try c.al.dupe(u8, n);
        gop.value_ptr.* = v;
    }

    fn lookup(c: *Calc, n: []const u8) !f64 {
        if (c.locals.get(n)) |v| return v;
        const scope, const short = c.split(n);
        const k = c.fs.findConstant(scope, short) orelse return error.UnknownName;
        var buf: [16]u8 align(16) = undefined;
        @memcpy(buf[0..c.r.get(k.type).?.size], @as([*]const u8, @ptrCast(k.ptr)));
        return fromBytes(&c.r, k.type, &buf);
    }

    /// `math.sqrt` → (math, sqrt); `sqrt` → (math, sqrt) too.
    fn split(c: *Calc, n: []const u8) struct { TypeId, []const u8 } {
        if (std.mem.lastIndexOfScalar(u8, n, '.')) |d| {
            const scope = c.r.lookup(.none, n[0..d]) orelse return .{ .none, n };
            return .{ scope, n[d + 1 ..] };
        }
        return .{ c.math, n };
    }

    /// Calls the exposed function `n` with `args`, each converted to its
    /// parameter's type by the type table.
    fn call(c: *Calc, n: []const u8, args: []const f64) !f64 {
        const scope, const short = c.split(n);
        const f = c.fs.find(scope, short) orelse return error.UnknownFunction;
        if (args.len != f.params.len) return error.WrongArgumentCount;
        var bufs: [8][16]u8 align(16) = undefined;
        var ptrs: [8]*const anyopaque = undefined;
        if (args.len > bufs.len) return error.WrongArgumentCount;
        for (args, f.params, 0..) |a, t, i| {
            try toBytes(&c.r, t, a, &bufs[i]);
            ptrs[i] = &bufs[i];
        }
        var out: [16]u8 align(16) = undefined;
        try Functions.call(f, f.params, ptrs[0..args.len], &out);
        return fromBytes(&c.r, f.ret, &out);
    }

    /// Every exposed function and constant with its signature, from the
    /// type table.
    pub fn list(c: *Calc, w: *std.Io.Writer) !void {
        var b: [64]u8 = undefined;
        for (c.fs.list.items) |f| {
            try w.print("{s}(", .{f.name});
            for (f.params, 0..) |t, i| try w.print("{s}{s}", .{ if (i > 0) ", " else "", c.r.qualifiedName(t, &b) });
            try w.print(") {s}{s}\n", .{ if (f.fallible) "!" else "", c.r.qualifiedName(f.ret, &b) });
        }
        for (c.fs.constants.items) |k| try w.print("{s}: {s} = {d}\n", .{ k.name, c.r.qualifiedName(k.type, &b), try c.lookup(k.name) });
    }
};

const ints = .{ u8, u16, u32, u64, i8, i16, i32, i64 };

/// `v` as a value of type `t` (a float, a whole number, or a bool).
fn toBytes(r: *const Registry, t: TypeId, v: f64, buf: *[16]u8) !void {
    switch (r.get(t).?.type) {
        .float => |bits| switch (bits) {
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
        .float => |bits| return switch (bits) {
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

    fn expr(p: *Parser) anyerror!f64 {
        var v = try p.term();
        while (true) switch (p.peek()) {
            '+' => {
                p.i += 1;
                v += try p.term();
            },
            '-' => {
                p.i += 1;
                v -= try p.term();
            },
            else => return v,
        };
    }
    fn term(p: *Parser) anyerror!f64 {
        var v = try p.unary();
        while (true) switch (p.peek()) {
            '*' => {
                p.i += 1;
                v *= try p.unary();
            },
            '/' => {
                p.i += 1;
                v /= try p.unary();
            },
            '%' => {
                p.i += 1;
                v = @rem(v, try p.unary());
            },
            else => return v,
        };
    }
    fn unary(p: *Parser) anyerror!f64 {
        if (p.peek() == '-') {
            p.i += 1;
            return -(try p.unary());
        }
        return p.power();
    }
    fn power(p: *Parser) anyerror!f64 {
        const base = try p.atom();
        if (p.peek() == '^') {
            p.i += 1;
            return std.math.pow(f64, base, try p.unary());
        }
        return base;
    }
    fn atom(p: *Parser) anyerror!f64 {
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
            return std.fmt.parseFloat(f64, p.s[from..p.i]) catch error.BadNumber;
        }
        const n = p.name() orelse return error.ExpectedValue;
        if (p.peek() != '(') return p.c.lookup(n);
        p.i += 1;
        var args: [8]f64 = undefined;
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
        return p.c.call(n, args[0..k]);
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
