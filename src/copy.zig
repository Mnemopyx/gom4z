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
//! **Stored objects** (Mnemopyx, 2027-01-02). A class may be stored as
//! another (`model.Stored`): objects that are changed hold what is quick to
//! change, as a growable list, and what is saved is an object of the other
//! class, a type like any other, which alone says what a file looks like:
//!
//!     const Wire = struct {
//!         pub const _class = .{ .extends = Shown, .stored = WireStored };
//!         points: std.ArrayList(Point) = .empty,
//!         meets: Ref(Wire) = .{},
//!
//!         pub fn stored(w: *const Wire, to: *Storing) !WireStored {
//!             return .{ .points = w.points.items, .meets = try to.ref(w.meets) };
//!         }
//!         pub fn fromStored(s: *const WireStored, from: *Loading) !Wire {
//!             var w: Wire = .{ .meets = try from.ref(Wire, s.meets) };
//!             try w.points.appendSlice(from.al, s.points);
//!             return w;
//!         }
//!         pub fn _deinit(w: *Wire, al: Allocator) void {
//!             w.points.deinit(al);
//!         }
//!     };
//!
//! To save, copy with `.way = .store` and write the copies; to load, read
//! and copy what was read with `.way = .load`. Each function gives its own
//! class's part, and a class without them is copied as it is. They only
//! make the object; writing it is `serial`'s.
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
    /// The copies', and their growable lists'.
    al: Allocator,
    /// Where the copies' text and slices go; null: `al`. (Objects freed one
    /// by one give back their lists, not their text.)
    data: ?Allocator = null,
    way: Way = .same,
    /// The copies are the program's own objects from now on, as those of a
    /// document loaded are: debug builds keep an eye on them. `al` is then
    /// what its other objects are made with.
    tracked: bool = false,
    /// Asked of each object a reference leads to. Null: all are copied.
    about: ?About = null,
    /// What is wanted only while copying.
    scratch: std.heap.ArenaAllocator,
    copies: std.AutoHashMapUnmanaged(*anyopaque, Obj) = .empty,
    /// Copies whose bytes still hold what the originals' do.
    todo: std.ArrayList(struct { from: Obj, to: Obj }) = .empty,
    /// References are left as they are: to what they refer to already.
    still: bool = false,
    /// By class, for `.load`: the class that is stored as it.
    live: ?std.AutoHashMapUnmanaged(TypeId, TypeId) = null,
    /// By type: whether a value of it is its bytes.
    plain: []Plain = &.{},

    pub const Way = enum {
        /// To objects of the same class. One stored as another is stored
        /// and loaded again.
        same,
        /// To what is saved.
        store,
        /// From what was saved.
        load,
    };

    pub const About = struct {
        ctx: ?*anyopaque = null,
        what: *const fn (ctx: ?*anyopaque, o: Obj) What,

        pub const What = enum {
            copy,
            /// Not copied: the reference is to the object itself (one saved
            /// in another file, by its ID or number).
            leave,
            /// The reference is to nothing (an object that is gone).
            none,
        };
    };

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
        errdefer _ = c.copies.remove(o.ptr);
        try c.todo.ensureUnusedCapacity(c.scratch.allocator(), 1);
        const t = try c.formOf(o.type);
        const n = if (c.tracked) try c.r.create(c.al, t) else try c.r.createApart(c.al, t);
        g.value_ptr.* = n;
        c.todo.appendAssumeCapacity(.{ .from = o, .to = n });
        return n;
    }

    /// The class a copy of a `t` has.
    pub fn formOf(c: *Copier, t: TypeId) Allocator.Error!TypeId {
        switch (c.way) {
            .same => return t,
            .store => return c.r.storedOf(t),
            .load => {
                if (c.live == null) {
                    c.live = .empty;
                    errdefer c.live = null;
                    for (0..c.r.count()) |i| switch (c.r.get(@fromBackingInt(@intCast(i))).?.type) {
                        .class => |x| if (x.stored) |s| try c.live.?.put(c.scratch.allocator(), s.class, @fromBackingInt(@intCast(i))),
                        else => {},
                    };
                }
                return c.live.?.get(t) orelse t;
            },
        }
    }

    /// What a reference to `o` is to be to.
    pub fn follow(c: *Copier, o: Obj) Error!?Obj {
        if (c.still) return o;
        if (c.about) |a| switch (a.what(a.ctx, o)) {
            .copy => {},
            .leave => return o,
            .none => return null,
        };
        return try c.object(o);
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
        while (c.todo.pop()) |x| {
            var from: [32]TypeId = undefined;
            var to: [32]TypeId = undefined;
            // Class by class: a stored one stands where its own does.
            const levels = c.r.chain(x.from.type, &from);
            for (levels, c.r.chain(x.to.type, &to)) |a, b| {
                const ca = c.r.get(a).?.type.class;
                const cb = c.r.get(b).?.type.class;
                const pa = x.from.bytes() + ca.part_offset;
                const pb = x.to.bytes() + cb.part_offset;
                if ((if (c.way == .load) cb else ca).stored) |s| {
                    try c.other(s, pa, cb.part, pb);
                    continue;
                }
                const n = c.r.get(ca.part).?.size;
                @memcpy(pb[0..n], pa[0..n]);
                try c.fields(ca.part, ca.defaults, pb);
            }
        }
    }

    /// A class's part in the other form, by its own functions.
    fn other(c: *Copier, s: *const model.Stored, from: [*]u8, to_t: TypeId, to: [*]u8) Error!void {
        var storing: Storing = .{ .c = c, .al = c.scratch.allocator() };
        var loading: Loading = .{ .c = c, .al = c.al, .data = c.data orelse c.al };
        switch (c.way) {
            .store => {
                s.store(from, &storing, to) catch |e| return only(e);
                // Its references are to the copies by now.
                c.still = true;
                defer c.still = false;
                try c.own(to_t, to);
            },
            .load => s.load(from, &loading, to) catch |e| return only(e),
            .same => {
                const inf = c.r.get(c.r.get(s.class).?.type.class.part).?;
                const mid = c.scratch.allocator().rawAlloc(@max(1, inf.size), inf.alignment, @returnAddress()) orelse return error.OutOfMemory;
                s.store(from, &storing, mid) catch |e| return only(e);
                c.still = true;
                defer c.still = false;
                s.load(mid, &loading, to) catch |e| return only(e);
            },
        }
    }

    fn only(e: anyerror) Error {
        return if (e == error.OutOfMemory) error.OutOfMemory else error.BadValue;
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
        return c.ownIn(c.data orelse c.al, t, ptr);
    }

    /// `al`: a slice's own items'.
    fn ownIn(c: *Copier, al: Allocator, t: TypeId, ptr: *anyopaque) Error!void {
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
                    const mem = (c.data orelse c.al).rawAlloc(@max(1, ci.size), ci.alignment, @returnAddress()) orelse return error.OutOfMemory;
                    @memcpy(mem[0..ci.size], at.*[0..ci.size]);
                    at.* = mem;
                    return c.own(p.child, mem);
                }
                const sl: *[]u8 = @ptrCast(@alignCast(ptr));
                // (`len` counts items, whatever they are.)
                const len = sl.len;
                if (len == 0) return;
                const mem = al.rawAlloc(@max(1, len * ci.size), ci.alignment, @returnAddress()) orelse return error.OutOfMemory;
                @memcpy(mem[0 .. len * ci.size], sl.ptr[0 .. len * ci.size]);
                sl.* = mem[0..len];
                if (try c.isPlain(p.child)) return;
                const n = ci.size;
                for (0..len) |k| try c.own(p.child, mem + k * n);
            },
            .ref => {
                const s: *model.RefSlot = @ptrCast(@alignCast(ptr));
                if (s.get()) |o| s.set(try c.follow(o));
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
        if (serial.writable(c.r, items.?.type)) try c.ownIn(c.al, items.?.type, @ptrCast(sl)) else sl.len = 0;
        const cap: *usize = @ptrCast(@alignCast(bytes + capacity.?.offset));
        cap.* = sl.len;
    }
};

/// What a class's `stored` is given: its references for the stored object.
pub const Storing = struct {
    c: *Copier,
    /// For what has to be made, until it is copied into the stored object.
    /// What the object holds already may be given as it is.
    al: Allocator,

    /// The reference to what the object `x` refers to is stored as. That
    /// has its address now, and is filled in later: objects may refer to
    /// each other.
    pub fn ref(s: *Storing, x: anytype) Error!model.Ref(model.StoredOf(@TypeOf(x).Target)) {
        return .of(try s.c.follow(x.obj() orelse return .{}));
    }

    /// `ref` of each, in their order.
    pub fn refs(s: *Storing, xs: anytype) Error![]const model.Ref(model.StoredOf(std.meta.Elem(@TypeOf(xs)).Target)) {
        const out = try s.al.alloc(model.Ref(model.StoredOf(std.meta.Elem(@TypeOf(xs)).Target)), xs.len);
        for (out, xs) |*o, x| o.* = try s.ref(x);
        return out;
    }
};

/// What a class's `fromStored` is given. What it makes keeps nothing of the
/// stored object's: text and lists are copied.
pub const Loading = struct {
    c: *Copier,
    /// The object's own, and its growable lists'.
    al: Allocator,
    /// For text and slices.
    data: Allocator,

    /// The reference to the `C` that is stored as what `x` refers to. It is
    /// filled in later, so is not to be looked into yet.
    pub fn ref(l: *Loading, comptime C: type, x: model.Ref(model.StoredOf(C))) Error!model.Ref(C) {
        return .of(try l.c.follow(x.obj() orelse return .{}));
    }

    /// `ref` of each, in `al`: a growable list may take it over
    /// (`.fromOwnedSlice`).
    pub fn refs(l: *Loading, comptime C: type, xs: []const model.Ref(model.StoredOf(C))) Error![]model.Ref(C) {
        const out = try l.al.alloc(model.Ref(C), xs.len);
        errdefer l.al.free(out);
        for (out, xs) |*o, x| o.* = try l.ref(C, x);
        return out;
    }
};

// ----------------------------------------------------------------- tests

const testing = std.testing;
const Identity = @import("identity.zig").Identity;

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

/// What is drawn: a wire's points are changed one by one, and a bus is a
/// wire that says how wide it is.
const sketch = struct {
    const Point = struct { x: i32, y: i32 };
    const Shown = struct {
        pub const _class = .{ .name = "Shown" };
        layer: u32 = 0,
    };
    const Net = struct {
        pub const _class = .{ .name = "Net" };
        name: []const u8 = "",
        wires: []const model.Ref(Wire) = &.{},
    };
    const WireStored = struct {
        pub const _class = .{ .name = "WireStored", .extends = Shown };
        points: []const Point = &.{},
        label: []const u8 = "",
        net: model.Ref(Net) = .{},
        meets: []const model.Ref(WireStored) = &.{},
    };
    const BusStored = struct {
        pub const _class = .{ .name = "BusStored", .extends = WireStored };
        bits: u32 = 0,
    };
    const Wire = struct {
        pub const _class = .{ .name = "Wire", .extends = Shown, .stored = WireStored };
        points: std.ArrayList(Point) = .empty,
        label: []const u8 = "",
        net: model.Ref(Net) = .{},
        meets: std.ArrayList(model.Ref(Wire)) = .empty,
        /// Worked out.
        longest: u32 = 7,

        pub fn stored(w: *const Wire, to: *Storing) !WireStored {
            return .{ .points = w.points.items, .label = w.label, .net = try to.ref(w.net), .meets = try to.refs(w.meets.items) };
        }
        pub fn fromStored(s: *const WireStored, from: *Loading) !Wire {
            var w: Wire = .{ .net = try from.ref(Net, s.net), .label = try from.data.dupe(u8, s.label) };
            errdefer w._deinit(from.al);
            try w.points.appendSlice(from.al, s.points);
            w.meets = .fromOwnedSlice(try from.refs(Wire, s.meets));
            return w;
        }
        pub fn _deinit(w: *Wire, al: Allocator) void {
            w.points.deinit(al);
            w.meets.deinit(al);
        }
    };
    const Bus = struct {
        pub const _class = .{ .name = "Bus", .extends = Wire, .stored = BusStored };
        wires: std.ArrayList(bool) = .empty,

        pub fn stored(b: *const Bus, _: *Storing) !BusStored {
            return .{ .bits = @intCast(b.wires.items.len) };
        }
        pub fn fromStored(s: *const BusStored, from: *Loading) !Bus {
            var b: Bus = .{};
            try b.wires.appendNTimes(from.al, true, s.bits);
            return b;
        }
        pub fn _deinit(b: *Bus, al: Allocator) void {
            b.wires.deinit(al);
        }
    };
    const Table = model.Static(.{ Bus, Net });

    /// A wire and a bus that meet, each twice, on one net. The lists are
    /// `al`'s, the rest `data`'s.
    fn make(r: *Registry, al: Allocator, data: Allocator) ![3]Obj {
        const wire = try r.create(al, r.idOf(Wire).?);
        const bus = try r.create(al, r.idOf(Bus).?);
        const net = try r.create(al, r.idOf(Net).?);
        r.partAs(Net, net).?.* = .{ .name = try data.dupe(u8, "A"), .wires = try data.dupe(model.Ref(Wire), &.{ .of(wire), .of(bus) }) };
        r.partAs(Shown, bus).?.layer = 3;
        try r.partAs(Bus, bus).?.wires.appendNTimes(al, false, 8);
        for ([_]Obj{ wire, bus }, [_]Obj{ bus, wire }, 1..) |o, other, k| {
            const w = r.partAs(Wire, o).?;
            w.longest = 99;
            w.label = try data.dupe(u8, "label");
            w.net = .of(net);
            try w.points.appendNTimes(al, .{ .x = @intCast(k), .y = -1 }, k);
            try w.meets.appendSlice(al, &.{ .of(other), .of(other) });
        }
        return .{ wire, bus, net };
    }

    fn copied(r: *Registry, al: Allocator, way: Copier.Way, about: ?Copier.About, roots: []const Obj) ![]Obj {
        var c: Copier = .init(r, al, testing.allocator);
        defer c.deinit();
        c.way = way;
        c.about = about;
        const out = try al.alloc(Obj, roots.len);
        for (out, roots) |*to, o| to.* = try c.object(o);
        try c.finish();
        return out;
    }

    fn written(r: *Registry, al: Allocator, roots: []const Obj) ![]const u8 {
        var w: std.Io.Writer.Allocating = .init(al);
        try serial.binary.write(r, testing.allocator, roots, &w.writer);
        return w.written();
    }
};

test "stored as another class: saved, loaded, and saved again the same; nothing shared" {
    const al = testing.allocator;
    var arena: std.heap.ArenaAllocator = .init(al);
    defer arena.deinit();
    const aa = arena.allocator();
    // A constant table, and one made as the program runs.
    for ([_]bool{ false, true }) |later| {
        var r: Registry = .{ .track = false };
        defer r.deinit(al);
        if (later) {
            _ = try r.class(al, sketch.Bus);
            _ = try r.class(al, sketch.Net);
        } else try sketch.Table.register(&r);
        const stored_bus = r.idOf(sketch.BusStored).?;
        try testing.expectEqual(stored_bus, r.storedOf(r.idOf(sketch.Bus).?));
        try testing.expectEqual(stored_bus, r.storedOf(stored_bus));

        const was = try sketch.make(&r, aa, aa);
        const kept = try sketch.copied(&r, aa, .store, null, &was);
        try testing.expectEqual(stored_bus, kept[1].type);
        const file = try sketch.written(&r, aa, kept);
        // What was stored has nothing of the original's.
        const w = r.partAs(sketch.Wire, was[1]).?;
        @memset(w.points.items, .{ .x = 0, .y = 0 });
        @memset(@constCast(w.label), '!');
        @memset(w.meets.items, .{});
        try testing.expectEqualSlices(u8, file, try sketch.written(&r, aa, kept));

        const read = try serial.binary.read(&r, aa, aa, file);
        const now = try sketch.copied(&r, aa, .load, null, read.roots);
        const wire = r.partAs(sketch.Wire, now[0]).?;
        const bus = r.partAs(sketch.Wire, now[1]).?;
        try testing.expectEqual(r.idOf(sketch.Bus).?, now[1].type);
        try testing.expectEqual(3, r.partAs(sketch.Shown, now[1]).?.layer);
        try testing.expectEqual(8, r.partAs(sketch.Bus, now[1]).?.wires.items.len);
        try testing.expectEqualSlices(sketch.Point, &.{ .{ .x = 2, .y = -1 }, .{ .x = 2, .y = -1 } }, bus.points.items);
        try testing.expectEqual(7, bus.longest);
        for (wire.meets.items) |x| try testing.expect(x.obj().?.eql(now[1]));
        for (bus.meets.items) |x| try testing.expect(x.obj().?.eql(now[0]));
        try testing.expect(r.partAs(sketch.Net, bus.net.obj().?).?.wires[1].obj().?.eql(now[1]));
        try testing.expectEqualSlices(u8, file, try sketch.written(&r, aa, try sketch.copied(&r, aa, .store, null, now)));
        // A copy to work on is as one loaded.
        const again = try sketch.copied(&r, aa, .same, null, now);
        try testing.expect(r.partAs(sketch.Wire, again[0]).?.meets.items[0].obj().?.eql(again[1]));
        try testing.expectEqualSlices(u8, file, try sketch.written(&r, aa, try sketch.copied(&r, aa, .store, null, again)));

        // Not by mistake as what it is not stored as.
        try testing.expectError(error.NotStored, sketch.written(&r, aa, now[0..1]));
        var json: std.Io.Writer.Allocating = .init(aa);
        try testing.expectError(error.NotStored, serial.writeJson(&r, al, now[2..], &json.writer));
    }
}

test "a program that has only what is stored reads it" {
    const al = testing.allocator;
    var arena: std.heap.ArenaAllocator = .init(al);
    defer arena.deinit();
    const aa = arena.allocator();
    var r: Registry = .{ .track = false };
    defer r.deinit(al);
    try sketch.Table.register(&r);
    const file = try sketch.written(&r, aa, try sketch.copied(&r, aa, .store, null, &try sketch.make(&r, aa, aa)));
    var less: Registry = .{ .track = false };
    defer less.deinit(al);
    const Point = sketch.Point;
    const WireStored = struct {
        pub const _class = .{ .name = "WireStored" };
        points: []const Point = &.{},
        meets: []const model.Ref(@This()) = &.{},
    };
    _ = try less.class(al, WireStored);
    const got = (try serial.binary.readWith(&less, aa, aa, file, .{ .types_al = al })).roots;
    const wire = less.partAs(WireStored, got[0]).?;
    try testing.expectEqual(1, wire.points.len);
    try testing.expect(wire.meets[0].obj().?.eql(got[1]));
    try testing.expectEqual(2, less.partAs(WireStored, got[1]).?.points.len);
}

test "references to what is not copied, and to what is gone" {
    const al = testing.allocator;
    var arena: std.heap.ArenaAllocator = .init(al);
    defer arena.deinit();
    const aa = arena.allocator();
    var r: Registry = .{ .track = false };
    defer r.deinit(al);
    try sketch.Table.register(&r);
    const was = try sketch.make(&r, aa, aa);
    const A = struct {
        net: Obj,
        bus: Obj,
        fn what(ctx: ?*anyopaque, o: Obj) Copier.About.What {
            const a: *@This() = @ptrCast(@alignCast(ctx));
            return if (o.eql(a.net)) .leave else if (o.eql(a.bus)) .none else .copy;
        }
    };
    var a: A = .{ .net = was[2], .bus = was[1] };
    const kept = try sketch.copied(&r, aa, .store, .{ .ctx = &a, .what = &A.what }, was[0..1]);
    const s = r.partAs(sketch.WireStored, kept[0]).?;
    try testing.expect(s.net.obj().?.eql(was[2]));
    try testing.expectEqual(2, s.meets.len);
    for (s.meets) |x| try testing.expect(x.isNull());

    // By its ID in the file, and found again.
    const Ids = struct {
        net: Obj,
        fn idOf(ctx: *anyopaque, o: Obj) ?u128 {
            return if (o.eql(@as(*@This(), @ptrCast(@alignCast(ctx))).net)) 5 else null;
        }
        fn find(ctx: *anyopaque, _: TypeId, id: u128) ?Obj {
            return if (id == 5) @as(*@This(), @ptrCast(@alignCast(ctx))).net else null;
        }
    };
    var ids: Ids = .{ .net = was[2] };
    const refs: serial.RefIds = .{ .ctx = &ids, .idOf = &Ids.idOf, .find = &Ids.find };
    const Holder = struct { wire: model.Ref(sketch.WireStored) };
    const t = try r.valueType(al, Holder);
    const h: Holder = .{ .wire = .of(kept[0]) };
    const bytes = try serial.binary.encodeValue(&r, aa, t, &h, .{ .refs = &refs });
    const back = try serial.binary.decodeValue(Holder, &r, aa, aa, bytes, .{ .refs = &refs });
    const now = try sketch.copied(&r, aa, .load, .{ .ctx = &a, .what = &A.what }, &.{back.wire.obj().?});
    try testing.expect(r.partAs(sketch.Wire, now[0]).?.net.obj().?.eql(was[2]));
}

test "objects loaded one by one give back their lists when they are destroyed" {
    const al = testing.allocator;
    var arena: std.heap.ArenaAllocator = .init(al);
    defer arena.deinit();
    const aa = arena.allocator();
    var r: Registry = .{};
    defer r.deinit(al);
    try sketch.Table.register(&r);
    const was = try sketch.make(&r, al, aa);
    // What is stored is in other memory, and made outside a transaction.
    r.structure_guard = true;
    const kept = try sketch.copied(&r, aa, .store, null, &was);
    r.structure_guard = false;
    try testing.expectEqual(3, r.live.count());
    for (was) |o| _ = r.live.remove(o);
    for (was) |o| r.destroy(al, o);
    var c: Copier = .init(&r, al, al);
    defer c.deinit();
    c.data = aa;
    c.way = .load;
    c.tracked = true;
    _ = try c.object(kept[0]);
    try c.finish();
    try testing.expectEqual(3, c.copies.count());
    var all = c.copies.valueIterator();
    while (all.next()) |o| {
        // It may grow in the meantime.
        if (r.partAs(sketch.Wire, o.*)) |w| try w.points.appendNTimes(al, .{ .x = 0, .y = 0 }, 100);
        r.destroy(al, o.*);
    }
}

test "IDs, and what a newer program stored, stay with their objects" {
    const al = testing.allocator;
    var arena: std.heap.ArenaAllocator = .init(al);
    defer arena.deinit();
    const aa = arena.allocator();
    const Point = sketch.Point;
    const Newer = struct {
        pub const _class = .{ .name = "WireStored" };
        points: []const Point = &.{},
        glow: u32 = 0,
        beside: model.Ref(@This()) = .{},
    };
    const Stored = struct {
        pub const _class = .{ .name = "WireStored" };
        points: []const Point = &.{},
    };
    const Older = struct {
        pub const _class = .{ .name = "Wire", .stored = Stored };
        points: std.ArrayList(Point) = .empty,
        pub fn stored(w: *const @This(), _: *Storing) !Stored {
            return .{ .points = w.points.items };
        }
        pub fn fromStored(s: *const Stored, from: *Loading) !@This() {
            var w: @This() = .{};
            try w.points.appendSlice(from.al, s.points);
            return w;
        }
    };
    var newer: Registry = .{ .track = false };
    defer newer.deinit(al);
    _ = try newer.class(al, Newer);
    const a = try newer.create(aa, newer.idOf(Newer).?);
    const b = try newer.create(aa, newer.idOf(Newer).?);
    newer.partAs(Newer, a).?.* = .{ .glow = 5, .beside = .of(b) };
    newer.partAs(Newer, b).?.glow = 6;
    var ids: Identity = .{};
    defer ids.deinit(al);
    try ids.assign(al, a, @fromBackingInt(@intCast(11)));
    var w: std.Io.Writer.Allocating = .init(aa);
    try serial.binary.writeWith(&newer, al, &.{a}, &w.writer, .{ .identity = &ids });

    // Read, loaded, changed, stored and written by the older.
    var older: Registry = .{ .track = false };
    defer older.deinit(al);
    _ = try older.class(al, Older);
    var kept: [3]serial.kept.Kept = .{ .{}, .{}, .{} };
    var named: [3]Identity = .{ .{}, .{}, .{} };
    const read = try serial.binary.readWith(&older, aa, aa, w.written(), .{ .kept = &kept[0], .identity = &named[0] });
    var root = read.roots[0];
    for ([_]Copier.Way{ .load, .store }, 0..) |way, k| {
        var c: Copier = .init(&older, aa, al);
        defer c.deinit();
        c.way = way;
        root = try c.object(root);
        try c.finish();
        try kept[k + 1].copyFrom(aa, &kept[k], &c);
        try named[k + 1].copyFrom(aa, &named[k], &c);
        if (way == .load) try older.partAs(Older, root).?.points.append(aa, .{ .x = 1, .y = 2 });
    }
    var out: std.Io.Writer.Allocating = .init(aa);
    try serial.binary.writeWith(&older, al, &.{root}, &out.writer, .{ .kept = &kept[2], .identity = &named[2] });

    var last: Identity = .{};
    const got = try serial.binary.readWith(&newer, aa, aa, out.written(), .{ .identity = &last });
    const x = newer.partAs(Newer, got.roots[0]).?;
    try testing.expectEqual(5, x.glow);
    try testing.expectEqual(1, x.points.len);
    try testing.expectEqual(6, newer.partAs(Newer, x.beside.obj().?).?.glow);
    try testing.expectEqual(11, @backingInt(last.idOf(got.roots[0]).?));
}

test "what a class may be stored as" {
    const al = testing.allocator;
    var r: Registry = .{};
    defer r.deinit(al);
    try sketch.Table.register(&r);
    const S = model.TypeDef.Stored;
    const some = r.get(r.idOf(sketch.Wire).?).?.type.class.stored.?;
    const wire = r.idOf(sketch.Wire).?;
    const shown = r.idOf(sketch.Shown).?;
    const mine = try r.define(al, &.{ .name = "MineStored", .kind = .{ .class = .{ .parent = .{ .id = shown } } } });
    const count = r.count();
    const Case = struct { model.Error, TypeId, ?TypeId };
    for ([_]Case{
        // It extends what is stored as another, and is not.
        .{ error.BadDefinition, wire, null },
        // Of another class above, of no class, one that is stored as another
        // itself, and one that is taken.
        .{ error.BadDefinition, wire, mine },
        .{ error.NotAClass, shown, r.idOf(u32).? },
        .{ error.BadDefinition, shown, wire },
        .{ error.Duplicate, shown, some.class },
    }) |x| {
        const as: ?S = if (x[2]) |t| .{ .class = .{ .id = t }, .store = some.store, .load = some.load } else null;
        try testing.expectError(x[0], r.define(al, &.{ .name = "Mine", .kind = .{ .class = .{ .parent = .{ .id = x[1] }, .stored = as } } }));
        try testing.expectEqual(count, r.count());
    }
    const t = try r.define(al, &.{ .name = "Mine", .kind = .{ .class = .{ .parent = .{ .id = shown }, .stored = .{ .class = .{ .id = mine }, .store = some.store, .load = some.load } } } });
    try testing.expectEqual(mine, r.storedOf(t));
}
