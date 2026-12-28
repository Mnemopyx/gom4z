// SPDX-License-Identifier: MIT
// Copyright (c) 2026 the Graven authors. MIT-licensed, as Zig's runtime is (Mnemopyx, 2026-12-19): see LICENSE.

//! Objects copied, whole, from one place in memory to another: what
//! writing them to a file and reading it back gives, without the file.
//!
//! For a thread that needs objects of its own, taken while nothing changes
//! them (Graven's canvas layout; Mnemopyx, 2026-12-23): `object` for each
//! wanted, then `finish`. The copies share nothing with the originals:
//! slices, lists and values held out of line are made again by the copy's
//! allocator (an arena suits; nothing is freed on an error), and references
//! are to the copies of what they referred to, each object copied once,
//! however it is reached.
//!
//! What a file does not hold, a copy does not have: fields noted
//! `.unsaved`, and those a file cannot (a pointer that may point anywhere),
//! have their defaults, and a type's `_saved` says what of it to take. A
//! type with a form of its own for files (`toFile`, `fromFile`) goes
//! through that, unless it holds nothing outside itself. `_upgrade` is not
//! called: nothing is older.
//!
//! What makes it cheap: a value with nothing outside itself and nothing
//! left out is its bytes, so most are copied with the object they are in,
//! and only the rest is looked at.

const std = @import("std");
const model = @import("model.zig");
const serial = @import("serial.zig");
const Allocator = std.mem.Allocator;
const Registry = model.Registry;
const TypeId = model.TypeId;
const Obj = model.Obj;

/// `BadValue`: a type's own form not read back (`fromFile`'s error).
pub const Error = model.Error || error{BadValue};

pub const Copier = struct {
    r: *Registry,
    /// The copies'.
    al: Allocator,
    /// What is wanted only while copying.
    scratch: std.heap.ArenaAllocator,
    copies: std.AutoHashMapUnmanaged(*anyopaque, Obj) = .empty,
    /// Copies whose bytes still hold what the originals' do.
    todo: std.ArrayList(Obj) = .empty,
    /// By type: whether a value of it is its bytes.
    plain: []Plain = &.{},

    const Plain = enum(u8) { unknown, yes, no };

    /// `gpa` for what is wanted only while copying.
    pub fn init(r: *Registry, al: Allocator, gpa: Allocator) Copier {
        return .{ .r = r, .al = al, .scratch = .init(gpa) };
    }

    pub fn deinit(c: *Copier) void {
        c.scratch.deinit();
    }

    /// The copy of `o`: whole after `finish`, its address now.
    pub fn object(c: *Copier, o: Obj) Error!Obj {
        const g = try c.copies.getOrPut(c.scratch.allocator(), o.ptr);
        if (g.found_existing) return g.value_ptr.*;
        const n = try c.r.clone(c.al, o);
        g.value_ptr.* = n;
        try c.todo.append(c.scratch.allocator(), n);
        return n;
    }

    /// A copy of the value of type `t` at `from`, into `to`.
    pub fn value(c: *Copier, t: TypeId, from: *const anyopaque, to: *anyopaque) Error!void {
        const n = c.r.get(t).?.size;
        const src: [*]const u8 = @ptrCast(from);
        const dst: [*]u8 = @ptrCast(to);
        @memcpy(dst[0..n], src[0..n]);
        try c.own(t, to);
    }

    /// The copies asked for made whole, and those of what they refer to.
    pub fn finish(c: *Copier) Error!void {
        while (c.todo.pop()) |o| {
            var at = o.type;
            while (at != .none) {
                const cl = c.r.get(at).?.type.class;
                try c.fields(cl.part, cl.defaults, o.bytes() + cl.part_offset);
                at = cl.parent;
            }
        }
    }

    fn isPlain(c: *Copier, t: TypeId) Allocator.Error!bool {
        const i = t.index();
        // (A copy is short; types are added while it runs, if at all, by
        // another type's own form.)
        if (i >= c.plain.len) {
            const more = try c.scratch.allocator().alloc(Plain, c.r.count());
            @memset(more, .unknown);
            @memcpy(more[0..c.plain.len], c.plain);
            c.plain = more;
        }
        if (c.plain[i] == .unknown) {
            const is = try c.worksOutPlain(t);
            c.plain[i] = if (is) .yes else .no;
        }
        return c.plain[i] == .yes;
    }

    fn worksOutPlain(c: *Copier, t: TypeId) Allocator.Error!bool {
        return switch (c.r.get(t).?.type) {
            .void, .bool, .int, .float, .@"enum" => true,
            .@"struct" => |st| {
                if (st.list or st.saved != null) return false;
                for (st.fields) |f| if (f.notes.unsaved or !try c.isPlain(f.type)) return false;
                return true;
            },
            .array => |a| c.isPlain(a.child),
            .optional => |o| c.isPlain(o.child),
            .@"union" => |u| {
                if (!u.reachable()) return false;
                for (u.fields) |f| if (!try c.isPlain(f.type)) return false;
                return true;
            },
            else => false,
        };
    }

    /// The value of type `t` at `ptr`, its bytes another's: what it holds
    /// outside itself made its own.
    fn own(c: *Copier, t: TypeId, ptr: *anyopaque) Error!void {
        if (try c.isPlain(t)) return;
        const inf = c.r.get(t).?;
        const bytes: [*]u8 = @ptrCast(ptr);
        if (inf.codec) |cd| {
            const fi = c.r.get(cd.file).?;
            const form = c.scratch.allocator().rawAlloc(@max(1, fi.size), fi.alignment, @returnAddress()) orelse return error.OutOfMemory;
            try cd.to(c.scratch.allocator(), ptr, form);
            const file = cd.file;
            const from = cd.from;
            try c.own(file, form);
            from(c.al, form, ptr) catch |e| return if (e == error.OutOfMemory) error.OutOfMemory else error.BadValue;
            return;
        }
        switch (inf.type) {
            .@"struct" => |st| {
                if (st.list) return c.list(st, bytes);
                if (st.saved) |sv| {
                    const tmp = c.scratch.allocator().rawAlloc(@max(1, inf.size), inf.alignment, @returnAddress()) orelse return error.OutOfMemory;
                    sv(ptr, tmp);
                    @memcpy(bytes[0..inf.size], tmp[0..inf.size]);
                }
                try c.fields(t, st.defaults, bytes);
            },
            .array => |a| {
                const n = c.r.get(a.child).?.size;
                for (0..a.len) |k| try c.own(a.child, bytes + k * n);
            },
            .optional => |o| if (o.get(ptr)) |p| try c.own(o.child, p),
            .@"union" => |u| if (u.reachable()) {
                const f = u.fields[u.active(ptr)];
                if (serial.writable(c.r, f.type)) try c.own(f.type, u.payload(ptr));
            },
            .pointer => |p| {
                const ci = c.r.get(p.child).?;
                if (p.size == .one) {
                    const at: *[*]u8 = @ptrCast(@alignCast(ptr));
                    const mem = c.al.rawAlloc(@max(1, ci.size), ci.alignment, @returnAddress()) orelse return error.OutOfMemory;
                    @memcpy(mem[0..ci.size], at.*[0..ci.size]);
                    at.* = mem;
                    return c.own(p.child, mem);
                }
                const sl: *[]u8 = @ptrCast(@alignCast(ptr));
                // (`len` counts items, whatever they are.)
                const len = sl.len;
                if (len == 0) return;
                const mem = c.al.rawAlloc(@max(1, len * ci.size), ci.alignment, @returnAddress()) orelse return error.OutOfMemory;
                @memcpy(mem[0 .. len * ci.size], sl.ptr[0 .. len * ci.size]);
                sl.* = mem[0..len];
                if (try c.isPlain(p.child)) return;
                const n = ci.size;
                for (0..len) |k| try c.own(p.child, mem + k * n);
            },
            .ref => {
                const s: *model.RefSlot = @ptrCast(@alignCast(ptr));
                if (s.get()) |o| s.set(try c.object(o));
            },
            else => {},
        }
    }

    /// The fields of a struct (or a class's part) of type `t`: each its
    /// own, or its default where a file would not hold it.
    fn fields(c: *Copier, t: TypeId, defaults: ?*const anyopaque, bytes: [*]u8) Error!void {
        const st = c.r.get(t).?.type.@"struct";
        for (st.fields) |f| {
            // (Its fields hold nothing of its own: only bits.)
            if (st.layout == .@"packed") {
                if (f.notes.unsaved or !serial.writable(c.r, f.type)) serial.binary.initPacked(c.r, st, f, bytes);
                continue;
            }
            if (f.notes.unsaved or !serial.writable(c.r, f.type))
                serial.binary.initFieldOf(c.r, f, defaults orelse st.defaults, bytes)
            else
                try c.own(f.type, bytes + f.offset);
        }
    }

    /// A growable list: its items, and room for no more.
    fn list(c: *Copier, st: model.Struct, bytes: [*]u8) Error!void {
        var items: ?model.Field = null;
        var capacity: ?model.Field = null;
        for (st.fields) |f| {
            if (std.mem.eql(u8, f.name, "items")) items = f;
            if (std.mem.eql(u8, f.name, "capacity")) capacity = f;
        }
        const sl: *[]u8 = @ptrCast(@alignCast(bytes + items.?.offset));
        if (serial.writable(c.r, items.?.type)) try c.own(items.?.type, @ptrCast(sl)) else sl.len = 0;
        const cap: *usize = @ptrCast(@alignCast(bytes + capacity.?.offset));
        cap.* = sl.len;
    }
};

// ----------------------------------------------------------------- tests

const testing = std.testing;

const Space = struct {
    pub const _class = .{};
    pub const _fields = .{ .cache = .unsaved };
    name: []const u8 = "",
    cache: u32 = 7,
};

/// Kept in a form of its own.
const Names = struct {
    at: std.StringHashMapUnmanaged(u32) = .empty,

    pub const File = []const struct { name: []const u8, n: u32 };

    pub fn toFile(x: Names, a: Allocator) Allocator.Error!File {
        const out = try a.alloc(std.meta.Child(File), x.at.count());
        var it = x.at.iterator();
        for (out) |*o| {
            const e = it.next().?;
            o.* = .{ .name = e.key_ptr.*, .n = e.value_ptr.* };
        }
        return out;
    }
    pub fn fromFile(f: File, a: Allocator) !Names {
        var x: Names = .{};
        for (f) |e| try x.at.put(a, e.name, e.n);
        return x;
    }
};

const Picture = struct {
    path: []const u8 = "",
    data: []const u8 = "",

    pub fn _saved(p: Picture) Picture {
        var v = p;
        if (v.path.len > 0) v.data = "";
        return v;
    }
};

const Canvas = struct {
    pub const _class = .{ .extends = Space };
    pub const _fields = .{ .drawn = .unsaved };
    shape: union(enum) { none, text: []const u8, box: [2]f64 } = .none,
    rows: std.ArrayList(u32) = .empty,
    tags: []const []const u8 = &.{},
    matrix: ?*const [4]f64 = null,
    back: model.Ref(Space) = .{},
    insets: []const model.Ref(Space) = &.{},
    names: Names = .{},
    pictures: [2]Picture = @splat(.{}),
    drawn: ?*u32 = null,
};

test "a copy: what a file would hold, nothing shared, references to the copies, cycles" {
    const al = testing.allocator;
    const S = model.Static(.{Canvas});
    var r: Registry = .{ .track = false };
    defer r.deinit(al);
    try S.register(&r);
    var first: std.heap.ArenaAllocator = .init(al);
    defer first.deinit();
    const aa = first.allocator();

    const a = try S.create(&r, aa, Canvas);
    const b = try S.create(&r, aa, Canvas);
    const space = S.partAs(&r, Space, a).?;
    space.* = .{ .name = try aa.dupe(u8, "one"), .cache = 99 };
    const v = S.partAs(&r, Canvas, a).?;
    var drawn: u32 = 3;
    v.* = .{
        .shape = .{ .text = try aa.dupe(u8, "label") },
        .tags = try aa.dupe([]const u8, &.{ try aa.dupe(u8, "left"), "", try aa.dupe(u8, "top") }),
        .matrix = try aa.create([4]f64),
        .back = .of(b),
        .insets = try aa.dupe(model.Ref(Space), &.{ .of(b), .{}, .of(a) }),
        .pictures = .{ .{ .data = try aa.dupe(u8, "bytes") }, .{ .path = try aa.dupe(u8, "x.png"), .data = try aa.dupe(u8, "read again") } },
        .drawn = &drawn,
    };
    @constCast(v.matrix.?).* = .{ 1, 2, 3, 4 };
    try v.rows.ensureTotalCapacity(aa, 100);
    v.rows.appendSliceAssumeCapacity(&.{ 3, 1, 4 });
    try v.names.at.put(aa, try aa.dupe(u8, "pi"), 3);
    S.partAs(&r, Canvas, b).?.back = .of(a);
    S.partAs(&r, Space, b).?.name = "two";

    // What the original would be written as, and then what its copy is,
    // the original's memory overwritten and gone.
    var before: std.Io.Writer.Allocating = .init(al);
    defer before.deinit();
    try serial.binary.write(&r, al, &.{a}, &before.writer);

    var second: std.heap.ArenaAllocator = .init(al);
    defer second.deinit();
    const x = blk: {
        var c: Copier = .init(&r, second.allocator(), al);
        defer c.deinit();
        const x = try c.object(a);
        try c.finish();
        try testing.expect(x.eql(try c.object(a)));
        break :blk x;
    };
    @memset(@constCast(space.name), '!');
    @memset(@constCast(v.shape.text), '!');
    @memset(@constCast(v.tags[0]), '!');
    @memset(@constCast(v.pictures[0].data), '!');
    @memset(v.rows.items, 0);
    @constCast(v.matrix.?).* = @splat(0);
    var keys = v.names.at.keyIterator();
    @memset(@constCast(keys.next().?.*), '!');

    var after: std.Io.Writer.Allocating = .init(al);
    defer after.deinit();
    try serial.binary.write(&r, al, &.{x}, &after.writer);
    try testing.expectEqualSlices(u8, before.written(), after.written());

    const y = S.partAs(&r, Canvas, x).?;
    try testing.expect(!x.eql(a));
    try testing.expect(y.insets[2].obj().?.eql(x));
    try testing.expect(y.back.obj().?.eql(y.insets[0].obj().?));
    try testing.expect(S.partAs(&r, Canvas, y.back.obj().?).?.back.obj().?.eql(x));
    try testing.expectEqual(7, S.partAs(&r, Space, x).?.cache);
    try testing.expectEqual(null, y.drawn);
    try testing.expectEqual(3, y.rows.capacity);
    try testing.expectEqualStrings("", y.pictures[1].data);
    try testing.expectEqual(3, y.names.at.get("pi").?);
}
