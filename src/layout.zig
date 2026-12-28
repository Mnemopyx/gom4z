// SPDX-License-Identifier: MIT
// Copyright (c) 2026 the Graven authors. MIT-licensed, as Zig's runtime is (Mnemopyx, 2026-12-19): see LICENSE.

//! Layout rules: a type's size and alignment worked out from what it is
//! made of, the way the Zig compiler lays it out (Mnemopyx, 2026-12-19:
//! "with Zig @sizeOf a builtin, we can have a runtime sizeOf() and compare
//! the two for native Zig types").
//!
//! The same rules run twice. At compile time, `native(T)` works out a Zig
//! type's layout from `@typeInfo` and its parts' sizes, and `check(T)`
//! refuses to compile where that differs from `@sizeOf` / `@alignOf`
//! (every native type the registry takes in is checked so). At run time,
//! `Registry.sizeOf`, `alignOf` and `offsetOf` work out the same from the
//! type table alone, which is all a type defined at run time has; the
//! tests and `Registry.checkLayouts` compare those with the sizes Zig gave.
//!
//! Only the target's own constants come from the compiler: the size of a
//! pointer, the alignment of 64-bit and wider integers and floats (4 for
//! `u64` and `f64` on 32-bit x86, say), and `f80`'s and `f128`'s size.

const std = @import("std");

pub const Layout = struct {
    size: u64,
    alignment: u64,

    pub fn eql(a: Layout, b: Layout) bool {
        return a.size == b.size and a.alignment == b.alignment;
    }
};

pub const zero: Layout = .{ .size = 0, .alignment = 1 };
pub const @"bool": Layout = .{ .size = 1, .alignment = 1 };
/// A single, many or C pointer (and a function pointer).
pub const pointer: Layout = .{ .size = @sizeOf(usize), .alignment = @alignOf(usize) };
pub const slice: Layout = .{ .size = 2 * @sizeOf(usize), .alignment = @alignOf(usize) };
/// A reference: an address and the type of what is there (a fat
/// reference; objects carry no type of their own).
pub const ref: Layout = structOf(&.{ 0, @sizeOf(usize) }, &.{ pointer, int(32) });

/// An integer of `bits`: up to 8 bytes, the next power of two; wider, the
/// target's alignment for wide integers.
pub fn int(bits: u16) Layout {
    if (bits == 0) return zero;
    const bytes: u64 = (@as(u64, bits) + 7) / 8;
    if (bytes <= 8) {
        const s = std.math.ceilPowerOfTwoAssert(u64, bytes);
        return .{ .size = s, .alignment = @min(s, @alignOf(u64)) };
    }
    const a: u64 = @alignOf(u128);
    return .{ .size = std.mem.alignForward(u64, bytes, a), .alignment = a };
}

pub fn float(bits: u16) Layout {
    return switch (bits) {
        16 => .{ .size = 2, .alignment = 2 },
        32 => .{ .size = 4, .alignment = 4 },
        64 => .{ .size = 8, .alignment = @alignOf(f64) },
        80 => .{ .size = @sizeOf(f80), .alignment = @alignOf(f80) },
        else => .{ .size = @sizeOf(f128), .alignment = @alignOf(f128) },
    };
}

/// `len` elements (and a sentinel's place after them).
pub fn array(child: Layout, len: u64, sentinel: bool) Layout {
    const n = len + @intFromBool(sentinel);
    return .{ .size = child.size * n, .alignment = child.alignment };
}

/// An optional: a pointer's or slice's uses the null address; any other
/// payload is followed by a flag byte.
pub fn optional(child: Layout, pointer_like: bool) Layout {
    if (pointer_like) return child;
    if (child.size == 0) return .{ .size = 1, .alignment = 1 };
    return .{ .size = std.mem.alignForward(u64, child.size + 1, child.alignment), .alignment = child.alignment };
}

/// A struct whose fields lie at known offsets: as aligned as its most
/// aligned field, as long as its furthest field's end, padded to that.
pub fn structOf(offsets: []const u64, fields: []const Layout) Layout {
    var a: u64 = 1;
    var end: u64 = 0;
    for (offsets, fields) |o, f| {
        a = @max(a, f.alignment);
        end = @max(end, o + f.size);
    }
    return .{ .size = std.mem.alignForward(u64, end, a), .alignment = a };
}

/// A union: the largest payload, and the tag (if any) before it when the
/// tag is at least as aligned, after it otherwise.
pub fn unionOf(payloads: []const Layout, tag: ?Layout) Layout {
    var pa: u64 = 1;
    var ps: u64 = 0;
    for (payloads) |p| {
        pa = @max(pa, p.alignment);
        ps = @max(ps, p.size);
    }
    // The payloads' area is the largest payload's size: a tag placed after
    // it may sit in the padding the union's alignment adds (a payload of
    // 152 bytes aligned 8 beside one aligned 16: the tag at 152, 160 in all).
    const whole = std.mem.alignForward(u64, ps, pa);
    const t = tag orelse return .{ .size = whole, .alignment = pa };
    if (t.size == 0) return .{ .size = whole, .alignment = pa };
    const a = @max(pa, t.alignment);
    var size: u64 = undefined;
    if (t.alignment >= pa) {
        size = std.mem.alignForward(u64, t.size, pa) + ps;
    } else {
        size = std.mem.alignForward(u64, ps, t.alignment) + t.size;
    }
    return .{ .size = std.mem.alignForward(u64, size, a), .alignment = a };
}

/// Where a class's part starts and the class's layout, its base's layout
/// (`null` for a root: `start`, empty: objects carry no header) and the
/// part's.
pub fn classOf(start: Layout, base: ?Layout, part: Layout) struct { part_offset: u64, layout: Layout } {
    const b = base orelse start;
    const offset = std.mem.alignForward(u64, b.size, part.alignment);
    const a = @max(b.alignment, part.alignment);
    return .{ .part_offset = offset, .layout = .{ .size = std.mem.alignForward(u64, offset + part.size, a), .alignment = a } };
}

/// Whether this build gives an untagged union a hidden tag, to catch a
/// read of a field that is not the active one.
pub const hidden_tags = @sizeOf(union { a: u8, b: u8 }) > 1;

/// The hidden tag of an untagged union of `n` fields, if it has one.
pub fn getHiddenTag(n: usize) ?Layout {
    if (!hidden_tags) return null;
    return int(if (n > 1) @intCast(std.math.log2_int_ceil(usize, n)) else 0);
}

/// Whether `?T`'s null is `T`'s zero value (no flag byte): a pointer that
/// cannot be zero, an error set.
pub fn zeroNull(comptime T: type) bool {
    return switch (@typeInfo(T)) {
        .pointer => |p| !p.attrs.@"allowzero",
        .error_set => true,
        else => false,
    };
}

/// Whether the rules can say: not for opaque types and functions.
pub fn knows(comptime T: type) bool {
    return switch (@typeInfo(T)) {
        .void, .bool, .int, .float, .@"enum", .array, .pointer, .optional, .@"struct", .@"union" => true,
        else => false,
    };
}

fn zig(comptime T: type) Layout {
    return .{ .size = @sizeOf(T), .alignment = @alignOf(T) };
}

/// A Zig type's layout by the rules, from what it is made of (its parts'
/// layouts as Zig gives them); `null` where the rules cannot say.
pub fn native(comptime T: type) ?Layout {
    return comptime nativeOf(T);
}

fn nativeOf(comptime T: type) ?Layout {
    {
        if (!knows(T)) return null;
        return switch (@typeInfo(T)) {
            .void => zero,
            .bool => @"bool",
            .int => |i| int(i.bits),
            .float => |f| float(f.bits),
            .@"enum" => |e| zig(e.tag_type),
            .array => |a| array(zig(a.child), a.len, a.sentinel_ptr != null),
            .pointer => |p| if (p.size == .slice) slice else pointer,
            .optional => |o| optional(zig(o.child), zeroNull(o.child)),
            .@"struct" => |s| blk: {
                if (s.layout == .@"packed") break :blk int(@bitSizeOf(T));
                var offsets: [s.field_names.len]u64 = undefined;
                var fields: [s.field_names.len]Layout = undefined;
                for (s.field_names, s.field_types, s.field_attrs, 0..) |n, t, at, i| {
                    offsets[i] = if (@sizeOf(t) == 0) 0 else @offsetOf(T, n);
                    fields[i] = zig(t);
                    // A field aligned explicitly (`x: u8 align(4)`).
                    if (at.@"align") |a| fields[i].alignment = @max(fields[i].alignment, a);
                }
                break :blk structOf(&offsets, &fields);
            },
            .@"union" => |u| blk: {
                if (u.layout == .@"packed") break :blk int(@bitSizeOf(T));
                var payloads: [u.field_types.len]Layout = undefined;
                for (u.field_types, 0..) |t, i| payloads[i] = zig(t);
                break :blk unionOf(&payloads, if (u.tag_type) |Tag| zig(Tag) else if (u.layout == .auto) getHiddenTag(u.field_types.len) else null);
            },
            else => null,
        };
    }
}

/// Refuses to compile where the rules and the compiler disagree on `T`.
pub fn check(comptime T: type) void {
    comptime {
        const l = native(T) orelse return;
        const z = zig(T);
        if (!l.eql(z)) @compileError(std.fmt.comptimePrint("gom4z layout rules: {s} is {d} bytes aligned {d} by the rules, {d} aligned {d} by Zig", .{ @typeName(T), l.size, l.alignment, z.size, z.alignment }));
    }
}

test "the rules agree with Zig" {
    const E = enum(u3) { a, b };
    const S = struct { a: u8, b: u64, c: u16, d: void, e: [3]u8 };
    const U = union(enum) { a: u8, b: u64, c: [3]u16 };
    const W = union(enum(u64)) { a: u8, b: u16 };
    const A = struct { a: u8 align(4) };
    const P = struct { a: u64, b: [144]u8 };
    const Q = struct { a: u128 };
    const Un = union(enum) { p: P, q: Q };
    const Bits = packed struct { a: bool, b: u3, c: E, d: u20 };
    const Bare = union { a: u8, b: u64, c: void };
    const Bare16 = union { a: u16, b: [3]u16 };
    const Shared = extern union { a: u8, b: u32 };
    const Over = packed union { a: u7, b: packed struct(u7) { x: u3, y: u4 } };
    inline for (.{
        Bits, Bare, Bare16, Shared, Over, union { a: u32 },
        void,             bool,            u0,          u1,           u7,             u8,             u24,       i33,   u64,  u65,  u128, u200,
        f16,              f32,             f64,         f80,          f128,           E,              S,         U,     W,    [5]u16,
        [4:0]u8,          [0]u64,          *u8,         []const u8,   [*]u32,         ?*u8,           ?[]u8,     ?u8,   ?u64, ?S,
        ?void,            ?[3]u8,          struct {},   struct { x: f32 }, A, Un,
    }) |T| {
        check(T);
        try std.testing.expect(native(T) != null);
    }
}
