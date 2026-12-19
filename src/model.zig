//! Typed objects with single inheritance (Mnemopyx, 2026-12-19: "inheritance
//! polymorphism where the initial struct is fields in the base class and
//! this may be extended in memory by adding contiguous structs for each
//! inheriting class. Single-inheritance only." And: "Each instance struct
//! needs to store a type-id that may reference into type definitions. So
//! the size of each object is recorded per-type, not per-instance,
//! consistent with static typing.")
//!
//! An instance is one block: a `Header` holding its `TypeId`, then one part
//! per class from the root down, each part a plain struct at the offset its
//! class's definition records. Nothing about size or layout is stored in
//! the instance: the type ID leads to the `TypeDef`, which holds the
//! instance's size and alignment and each part's offset. A pointer to the
//! header is the object handle (`*Header`); every class sees its own part
//! through `part`, and any ancestor's part the same way, at no cost.
//!
//! Types are defined at run time (`define`, with a part's size and
//! alignment), so an extension may add a class to a chain Graven defines;
//! Zig code defines them from a struct (`defineStruct`) and reads parts
//! typed (`partAs`). A type is never removed and its ID never reused while
//! the store lives; definitions are made before instances of them.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Alignment = std.mem.Alignment;

/// A type's index in its `Types`.
pub const TypeId = enum(u32) {
    none = std.math.maxInt(u32),
    _,
};

/// The start of every instance: what it is.
pub const Header = extern struct {
    type: TypeId,
};

pub const TypeDef = struct {
    name: []const u8,
    /// The class it extends; `.none` for a root.
    parent: TypeId,
    /// Classes above it (0 for a root).
    depth: u16,
    /// Where its own part starts in an instance, and its size.
    part_offset: u32,
    part_size: u32,
    /// The whole instance: its size and alignment.
    size: u32,
    alignment: Alignment,
};

pub const Types = struct {
    defs: std.ArrayList(TypeDef) = .empty,

    pub const Error = Allocator.Error || error{ NoSuchType, TooLarge };

    pub fn deinit(ts: *Types, gpa: Allocator) void {
        for (ts.defs.items) |d| gpa.free(d.name);
        ts.defs.deinit(gpa);
    }

    pub fn get(ts: *const Types, t: TypeId) ?*const TypeDef {
        const i = @intFromEnum(t);
        return if (i < ts.defs.items.len) &ts.defs.items[i] else null;
    }

    /// A new class `name` extending `parent` (`.none`: a root) with an own
    /// part of `part_size` bytes aligned to `part_align`.
    pub fn define(ts: *Types, gpa: Allocator, name: []const u8, parent: TypeId, part_size: usize, part_align: Alignment) Error!TypeId {
        var base_end: usize = @sizeOf(Header);
        var alignment: Alignment = .of(Header);
        var depth: u16 = 0;
        if (parent != .none) {
            const p = ts.get(parent) orelse return error.NoSuchType;
            base_end = p.size;
            alignment = p.alignment;
            depth = p.depth + 1;
        }
        const offset = part_align.forward(base_end);
        alignment = alignment.max(part_align);
        const size = alignment.forward(offset + part_size);
        if (size > std.math.maxInt(u32)) return error.TooLarge;
        const owned = try gpa.dupe(u8, name);
        errdefer gpa.free(owned);
        try ts.defs.append(gpa, .{
            .name = owned,
            .parent = parent,
            .depth = depth,
            .part_offset = @intCast(offset),
            .part_size = @intCast(part_size),
            .size = @intCast(size),
            .alignment = alignment,
        });
        return @enumFromInt(ts.defs.items.len - 1);
    }

    /// `define` with `Part` as the class's own part.
    pub fn defineStruct(ts: *Types, gpa: Allocator, name: []const u8, parent: TypeId, comptime Part: type) Error!TypeId {
        return ts.define(gpa, name, parent, @sizeOf(Part), .of(Part));
    }

    /// Whether `t` is `ancestor` or extends it.
    pub fn isA(ts: *const Types, t: TypeId, ancestor: TypeId) bool {
        var at = t;
        const want = (ts.get(ancestor) orelse return false).depth;
        while (ts.get(at)) |d| {
            if (d.depth == want) return at == ancestor;
            if (d.depth < want) return false;
            at = d.parent;
        }
        return false;
    }

    /// A new instance of `t`: its header set, its parts undefined (each
    /// class sets its own through `partAs`).
    pub fn create(ts: *const Types, gpa: Allocator, t: TypeId) Error!*Header {
        const d = ts.get(t) orelse return error.NoSuchType;
        const p = gpa.rawAlloc(d.size, d.alignment, @returnAddress()) orelse return error.OutOfMemory;
        const h: *Header = @ptrCast(@alignCast(p));
        h.* = .{ .type = t };
        return h;
    }

    /// Frees an instance: its size and alignment from its type.
    pub fn destroy(ts: *const Types, gpa: Allocator, obj: *Header) void {
        const d = ts.get(obj.type).?;
        const p: [*]u8 = @ptrCast(obj);
        gpa.rawFree(p[0..d.size], d.alignment, @returnAddress());
    }

    /// The bytes of class `level`'s part of `obj`, if `obj` is one.
    pub fn part(ts: *const Types, obj: *Header, level: TypeId) ?[]u8 {
        if (!ts.isA(obj.type, level)) return null;
        const d = ts.get(level).?;
        const p: [*]u8 = @ptrCast(obj);
        return p[d.part_offset..][0..d.part_size];
    }

    /// Class `level`'s part of `obj` as `Part` (the struct it was defined
    /// with), if `obj` is one.
    pub fn partAs(ts: *const Types, comptime Part: type, obj: *Header, level: TypeId) ?*Part {
        const b = ts.part(obj, level) orelse return null;
        std.debug.assert(b.len == @sizeOf(Part));
        return @ptrCast(@alignCast(b.ptr));
    }

    /// The chain from the root to `t`, into `out` (root first).
    pub fn chain(ts: *const Types, t: TypeId, out: []TypeId) []TypeId {
        const n = (ts.get(t) orelse return out[0..0]).depth + 1;
        var at = t;
        var i: usize = n;
        while (i > 0) {
            i -= 1;
            out[i] = at;
            at = ts.get(at).?.parent;
        }
        return out[0..n];
    }
};

test "parts follow one another, sized by type" {
    const gpa = std.testing.allocator;
    var ts: Types = .{};
    defer ts.deinit(gpa);
    const SpacePart = struct { name: []const u8, layers: u32 };
    const CanvasPart = struct { bound: ?[4]f64 };
    const FramePart = struct { margin: u8 };
    const SketchPart = struct { version: u32 };
    const space = try ts.defineStruct(gpa, "Space", .none, SpacePart);
    const canvas = try ts.defineStruct(gpa, "Canvas", space, CanvasPart);
    const frame = try ts.defineStruct(gpa, "Frame", canvas, FramePart);
    const sketch = try ts.defineStruct(gpa, "Sketch", space, SketchPart);

    try std.testing.expect(ts.isA(frame, space));
    try std.testing.expect(ts.isA(frame, canvas));
    try std.testing.expect(!ts.isA(sketch, canvas));
    try std.testing.expect(!ts.isA(space, frame));
    // Parts are contiguous: each starts where its parent's ends (aligned).
    const c = ts.get(canvas).?;
    const f = ts.get(frame).?;
    try std.testing.expect(f.part_offset >= c.part_offset + c.part_size);
    try std.testing.expect(f.size >= f.part_offset + f.part_size);

    // A list of base handles, each its own type.
    const a = try ts.create(gpa, frame);
    defer ts.destroy(gpa, a);
    const b = try ts.create(gpa, sketch);
    defer ts.destroy(gpa, b);
    ts.partAs(SpacePart, a, space).?.* = .{ .name = "Frame1", .layers = 1 };
    ts.partAs(CanvasPart, a, canvas).?.* = .{ .bound = .{ 0, 0, 120, 150 } };
    ts.partAs(FramePart, a, frame).?.* = .{ .margin = 3 };
    ts.partAs(SpacePart, b, space).?.* = .{ .name = "Sketch1", .layers = 1 };
    ts.partAs(SketchPart, b, sketch).?.* = .{ .version = 7 };

    const all = [_]*Header{ a, b };
    var names: [2][]const u8 = undefined;
    for (all, 0..) |o, i| names[i] = ts.partAs(SpacePart, o, space).?.name;
    try std.testing.expectEqualStrings("Frame1", names[0]);
    try std.testing.expectEqualStrings("Sketch1", names[1]);
    try std.testing.expect(ts.partAs(CanvasPart, b, canvas) == null);
    try std.testing.expectEqual(@as(u8, 3), ts.partAs(FramePart, a, frame).?.margin);
    try std.testing.expectEqual(@as(u32, 7), ts.partAs(SketchPart, b, sketch).?.version);

    var buf: [8]TypeId = undefined;
    try std.testing.expectEqualSlices(TypeId, &.{ space, canvas, frame }, ts.chain(frame, &buf));
}

test "a class defined at run time extends a Zig one" {
    const gpa = std.testing.allocator;
    var ts: Types = .{};
    defer ts.deinit(gpa);
    const base = try ts.defineStruct(gpa, "Space", .none, struct { id: u128 });
    // As an extension would: only a size and an alignment.
    const ext = try ts.define(gpa, "Gridfinity bin", base, 24, .@"8");
    const d = ts.get(ext).?;
    try std.testing.expectEqual(@as(u32, 24), d.part_size);
    try std.testing.expect(d.alignment.compare(.gte, .@"16"));
    const o = try ts.create(gpa, ext);
    defer ts.destroy(gpa, o);
    @memset(ts.part(o, ext).?, 0xab);
    try std.testing.expectEqual(ext, o.type);
}
