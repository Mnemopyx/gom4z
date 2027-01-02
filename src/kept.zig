// SPDX-License-Identifier: MIT
// Copyright (c) 2026 the Graven authors. MIT-licensed, as Zig's runtime is (Mnemopyx, 2026-12-19): see LICENSE.

//! What a file held that its reader does not know, kept beside the
//! objects and written back (Mnemopyx, 2026-12-26: an older program saving
//! a newer one's file loses nothing).
//!
//! Reading with `serial.ReadOptions.kept` puts here, by the object it was
//! in and the way to it from there: fields the reader's struct lacks, enum
//! values and union fields it cannot name, values of a kind it cannot
//! take, classes between two it has. Writing with
//! `serial.WriteOptions.kept` puts them in the file again, in a section of
//! their own (`binary.zig`), so the values themselves are written as ever
//! and a reader that knows them has them where they belong.
//!
//! What is kept is as the file had it: bytes, the descriptors that say
//! what they are, and the references in them, as references (so they
//! follow their objects, and keep those only they reach). Nothing of it is
//! in the type table or in the objects: with nothing unknown, nothing is
//! kept and nothing costs.
//!
//! A value changed by the program keeps what was kept inside it. A list's
//! items are known again by their `id` field where they have one, else by
//! what they hold, else by place where as many are left as there were. An
//! item no longer there takes what was kept in it along. A value the
//! reader could not take at all (an enum's unknown name) is written back
//! only while what the reader has in its place is as it was put there.

const std = @import("std");
const Allocator = std.mem.Allocator;
const model = @import("model.zig");
const binary = @import("binary.zig");
const copy = @import("copy.zig");
const Obj = model.Obj;
const RefSlot = model.RefSlot;
const TypeId = model.TypeId;
const FType = binary.FType;
const FField = binary.FField;

/// What an entry holds, in memory and in files.
pub const Kind = enum(u8) {
    /// A field its struct lacks.
    field = 0,
    /// A value in place of the one there.
    whole = 1,
    /// A class's part, of a class the object's own does not extend.
    level = 2,
    _,
};

/// A value as a file held it.
pub const Blob = struct {
    /// Its type, in `Kept.types`.
    type: u32,
    /// Its bytes, those of its references zero.
    bytes: []const u8,
    refs: []Ref = &.{},
    /// What was kept inside it by who wrote the file.
    inner: []const Inner = &.{},

    pub const Ref = struct {
        /// Where in `bytes`.
        at: u32,
        slot: RefSlot = .{},
        /// Its object is one the program lists (`Kept.markListed`): none
        /// once it no longer does.
        listed: bool = false,
    };
};

/// Kept inside a value kept: at `at` in its bytes, in the value there of
/// type `in` (`Kept.types`).
pub const Inner = struct { at: u32, in: u32, kind: Kind, name: []const u8, blob: Blob };

/// One way on from a value: a field's name, an item's place, a class
/// level's type index. (An optional's value, one held out of line and a
/// form of a type's own are on their value's own node.)
pub const Step = struct {
    name: []const u8 = "",
    index: u32 = 0,

    fn eql(a: Step, b: Step) bool {
        return a.index == b.index and std.mem.eql(u8, a.name, b.name);
    }
};

pub const Extra = struct { kind: Kind, name: []const u8, blob: Blob };

/// What a list's item is known by.
pub const Key = struct {
    hash: u64,
    /// By its `id` field, not all it holds.
    id: bool = false,

    fn eql(a: Key, b: Key) bool {
        return a.hash == b.hash and a.id == b.id;
    }
};

pub const Node = struct {
    extra: std.ArrayList(Extra) = .empty,
    whole: ?Whole = null,
    kids: std.ArrayList(Kid) = .empty,
    /// A list with something kept in its items: every item's key, as read.
    keys: []const Key = &.{},

    pub const Whole = struct {
        blob: Blob,
        /// The reader's type there, and what its value was, hashed.
        type: TypeId,
        hash: u64,
    };
    pub const Kid = struct { step: Step, node: *Node };

    pub fn kid(n: *const Node, s: Step) ?*Node {
        for (n.kids.items) |k| if (k.step.eql(s)) return k.node;
        return null;
    }

    fn eachRef(n: *const Node, ctx: anytype, comptime f: fn (@TypeOf(ctx), *Blob.Ref) void) void {
        for (n.extra.items) |*x| blobRefs(&x.blob, ctx, f);
        if (n.whole) |*w| blobRefs(&w.blob, ctx, f);
        for (n.kids.items) |k| k.node.eachRef(ctx, f);
    }
};

fn blobRefs(b: *const Blob, ctx: anytype, comptime f: fn (@TypeOf(ctx), *Blob.Ref) void) void {
    for (b.refs) |*x| f(ctx, x);
    for (b.inner) |*i| blobRefs(&i.blob, ctx, f);
}

/// Where the reader is, from its object: steps on the stack, their nodes
/// made only once something is kept.
pub const Path = struct {
    up: ?*Path = null,
    step: Step = .{},
    /// The first's: the object (no value: nothing is kept).
    obj: ?Obj = null,
    node: ?*Node = null,
};

/// Which of a list's items now (`now`) each kid's was; null: gone. `out`
/// has a place for each item now.
pub fn matchItems(old: []const Key, now: []const Key, kids: []const Node.Kid, out: []?*const Node) void {
    @memset(out, null);
    const n = @min(old.len, now.len);
    var pre: usize = 0;
    while (pre < n and old[pre].eql(now[pre])) pre += 1;
    var post: usize = 0;
    while (post < n - pre and old[old.len - 1 - post].eql(now[now.len - 1 - post])) post += 1;
    // The same from the front, or from the back.
    for (kids) |k| {
        const i = k.step.index;
        if (i >= old.len) continue;
        if (i < pre) out[i] = k.node else if (i >= old.len - post) out[now.len - (old.len - i)] = k.node;
    }
    const end = now.len - post;
    // Moved: the nearest that holds the same.
    for (kids) |k| {
        const i = k.step.index;
        if (i >= old.len or i < pre or i >= old.len - post) continue;
        var best: ?usize = null;
        for (pre..end) |j| {
            if (out[j] != null or !old[i].eql(now[j])) continue;
            if (best == null or @max(i, j) - @min(i, j) < @max(i, best.?) - @min(i, best.?)) best = j;
        }
        if (best) |j| out[j] = k.node;
    }
    // Changed: by place, where as many are left.
    if (old.len != now.len) return;
    for (kids) |k| {
        const i = k.step.index;
        if (i < pre or i >= end or out[i] != null) continue;
        const placed = for (out) |o| {
            if (o == k.node) break true;
        } else false;
        if (placed or (old[i].id and now[i].id)) continue;
        out[i] = k.node;
    }
}

/// All of it for one set of objects (a document). Its memory is the
/// allocator's given with it (an arena suits: nothing is freed).
pub const Kept = struct {
    /// The descriptors of what is kept, by index.
    types: std.ArrayList(FType) = .empty,
    objects: std.AutoHashMapUnmanaged(*anyopaque, Entry) = .empty,
    /// What was kept of an object the program reads and lets go, having
    /// what it held in a place of its own (a document's own fields).
    held: ?*Node = null,

    /// `type`: the object's, so another made at its address is not it.
    pub const Entry = struct { type: TypeId, node: *Node };

    pub fn isEmpty(k: *const Kept) bool {
        return k.objects.count() == 0 and k.held == null;
    }

    /// What was kept of `o`, for `give`: `o` is let go.
    pub fn hold(k: *Kept, o: Obj) void {
        k.held = k.nodeOf(o);
        _ = k.objects.remove(o.ptr);
    }

    /// What is held is `o`'s, made to be written.
    pub fn give(k: *Kept, al: Allocator, o: Obj) Allocator.Error!void {
        if (k.held) |n| try k.objects.put(al, o.ptr, .{ .type = o.type, .node = n });
    }

    pub fn nodeOf(k: *const Kept, o: Obj) ?*Node {
        const e = k.objects.get(o.ptr) orelse return null;
        return if (e.type == o.type) e.node else null;
    }

    /// `to`'s, from now on, what is `from`'s (written in its place, or
    /// holding what it held).
    pub fn alias(k: *Kept, al: Allocator, from: Obj, to: Obj) Allocator.Error!void {
        const n = k.nodeOf(from) orelse return;
        try k.objects.put(al, to.ptr, .{ .type = to.type, .node = n });
    }

    /// The same, to add aliases to: only its table of objects is a copy.
    pub fn view(k: *const Kept, al: Allocator) Allocator.Error!Kept {
        return .{ .types = k.types, .objects = try k.objects.clone(al), .held = k.held };
    }

    pub fn eachRef(k: *const Kept, o: Obj, ctx: anytype, comptime f: fn (@TypeOf(ctx), *Blob.Ref) void) void {
        if (k.nodeOf(o)) |n| n.eachRef(ctx, f);
    }

    /// The program lists `listed` (its objects each have a place in the
    /// set, `serial.Outside`): a kept reference to one is none once it is
    /// no longer there; one to any other object keeps it. Once, after the
    /// set is read.
    pub fn markListed(k: *Kept, listed: *const std.AutoHashMapUnmanaged(Obj, void)) void {
        const F = struct {
            fn f(l: *const std.AutoHashMapUnmanaged(Obj, void), x: *Blob.Ref) void {
                if (x.slot.get()) |o| x.listed = l.contains(o);
            }
        };
        var it = k.objects.valueIterator();
        while (it.next()) |e| e.node.eachRef(listed, F.f);
        if (k.held) |n| n.eachRef(listed, F.f);
    }

    /// The node of `p`, made if it is not there.
    pub fn at(k: *Kept, al: Allocator, p: *Path) Allocator.Error!*Node {
        if (p.node) |n| return n;
        const n = try al.create(Node);
        n.* = .{};
        if (p.up) |up| {
            const u = try k.at(al, up);
            // A field read twice (its old name and its own): the last.
            for (u.kids.items) |*x| {
                if (x.step.eql(p.step)) {
                    x.node = n;
                    break;
                }
            } else try u.kids.append(al, .{ .step = p.step, .node = n });
        } else {
            const o = p.obj.?;
            try k.objects.put(al, o.ptr, .{ .type = o.type, .node = n });
        }
        p.node = n;
        return n;
    }

    /// What is kept of the objects `c` has copied, for their copies, into
    /// `k` (`al`: the copies'). After `c.finish`; copies what only kept
    /// references reach too.
    pub fn copyFrom(k: *Kept, al: Allocator, from: *const Kept, c: *copy.Copier) copy.Error!void {
        if (from.isEmpty()) return;
        try k.types.ensureTotalCapacityPrecise(al, from.types.items.len);
        for (from.types.items) |t| k.types.appendAssumeCapacity(try dupeType(al, t));
        const f: Copying = .{ .al = al, .c = c };
        if (from.held) |n| k.held = try f.node(n);
        // Again while it brings more objects, with what is kept of them.
        var more = true;
        while (more) {
            more = false;
            try c.finish();
            var it = from.objects.iterator();
            while (it.next()) |e| {
                const to = c.copies.get(e.key_ptr.*) orelse continue;
                if (to.type != try c.formOf(e.value_ptr.type) or k.objects.contains(to.ptr)) continue;
                const n = try f.node(e.value_ptr.node);
                // The first step from an object is to one of its classes.
                for (n.kids.items) |*x| x.step.index = @backingInt(try c.formOf(@fromBackingInt(@intCast(x.step.index))));
                try k.objects.put(al, to.ptr, .{ .type = to.type, .node = n });
                more = true;
            }
        }
    }
};

const Copying = struct {
    al: Allocator,
    c: *copy.Copier,

    fn node(f: Copying, n: *const Node) copy.Error!*Node {
        const out = try f.al.create(Node);
        out.* = .{ .keys = try f.al.dupe(Key, n.keys) };
        try out.extra.ensureTotalCapacityPrecise(f.al, n.extra.items.len);
        for (n.extra.items) |x| out.extra.appendAssumeCapacity(.{ .kind = x.kind, .name = try f.al.dupe(u8, x.name), .blob = try f.blob(x.blob) });
        if (n.whole) |w| out.whole = .{ .blob = try f.blob(w.blob), .type = w.type, .hash = w.hash };
        try out.kids.ensureTotalCapacityPrecise(f.al, n.kids.items.len);
        for (n.kids.items) |k| out.kids.appendAssumeCapacity(.{ .step = .{ .name = try f.al.dupe(u8, k.step.name), .index = k.step.index }, .node = try f.node(k.node) });
        return out;
    }

    fn blob(f: Copying, b: Blob) copy.Error!Blob {
        const refs = try f.al.alloc(Blob.Ref, b.refs.len);
        for (b.refs, refs) |x, *o| {
            o.* = .{ .at = x.at, .listed = x.listed };
            if (x.slot.get()) |to| {
                // One listed is copied by now, or no longer listed.
                if (x.listed) o.slot.set(f.c.copies.get(to.ptr)) else o.slot.set(try f.c.follow(to));
            }
        }
        const inner = try f.al.alloc(Inner, b.inner.len);
        for (b.inner, inner) |x, *o| o.* = .{ .at = x.at, .in = x.in, .kind = x.kind, .name = try f.al.dupe(u8, x.name), .blob = try f.blob(x.blob) };
        return .{ .type = b.type, .bytes = try f.al.dupe(u8, b.bytes), .refs = refs, .inner = inner };
    }
};

fn dupeType(al: Allocator, t: FType) Allocator.Error!FType {
    var o = t;
    o.name = try al.dupe(u8, t.name);
    const names = try al.alloc([]const u8, t.names.len);
    for (t.names, names) |n, *x| x.* = try al.dupe(u8, n);
    o.names = names;
    o.values = try al.dupe(i64, t.values);
    const fields = try al.alloc(FField, t.fields.len);
    for (t.fields, fields) |f, *x| x.* = .{ .name = try al.dupe(u8, f.name), .type = f.type, .was = try al.dupe(u8, f.was) };
    o.fields = fields;
    return o;
}

/// Descriptors taken from one table into another, each once, with those
/// they name: a file's into `Kept.types`, those into a file's section.
pub const Take = struct {
    to: *std.ArrayList(FType),
    al: Allocator,
    /// By the table it was in and its place there.
    done: std.AutoHashMapUnmanaged(struct { usize, u32 }, u32) = .empty,
    /// What `done` grows by.
    scratch: Allocator,

    pub fn take(k: *Take, from: []const FType, i: u32) Allocator.Error!u32 {
        const g = try k.done.getOrPut(k.scratch, .{ @intFromPtr(from.ptr), i });
        if (g.found_existing) return g.value_ptr.*;
        const at: u32 = @intCast(k.to.items.len);
        g.value_ptr.* = at;
        const t = from[i];
        // A type may name itself: its place first.
        try k.to.append(k.al, .{ .kind = .void, .name = "", .writable = false, .hash = 0 });
        var o = try dupeType(k.al, t);
        if (t.kind == .class) {
            // By name alone: its objects are the file's.
            o.parent = null;
            o.part = binary.no_part;
        } else if (!t.writable) {
            // Nothing of it is in files.
            o = .{ .kind = .void, .name = o.name, .writable = false, .hash = t.hash };
        } else {
            if (t.codec) |x| o.codec = try k.take(from, x);
            if (t.tag) |x| o.tag = try k.take(from, x);
            if (t.child) |x| o.child = try k.take(from, x);
            for (t.fields, @constCast(o.fields)) |f, *x| x.type = try k.take(from, f.type);
        }
        k.to.items[at] = o;
        return at;
    }
};

// ----------------------------------------------------------------- tests

const testing = std.testing;
const serial = @import("serial.zig");
const Registry = model.Registry;
const To = model.Ref;

/// A document as a newer program has it, and as an older one does.
const New = struct {
    const Glow = struct {
        pub const _class = .{ .name = "Glow" };
        strength: f32 = 0,
        on: To(Plate) = .{},
    };
    const Ink = enum(u8) { black, gold, white };
    const Fill = union(enum) { none, solid: u32, gradient: struct { from: u32, to: u32 } };
    /// Saved in a form of its own.
    const Angle = struct {
        turns: f64 = 0,
        pub const File = struct { degrees: f64 = 0 };
        pub fn toFile(x: Angle, _: Allocator) Allocator.Error!File {
            return .{ .degrees = x.turns * 360 };
        }
        pub fn fromFile(f: File, _: Allocator) !Angle {
            return .{ .turns = f.degrees / 360 };
        }
    };
    const Hole = struct { id: u32 = 0, x: f64 = 0, thread: []const u8 = "", tap: struct { pitch: f64 = 0, more: []const u8 = "" } = .{} };
    const Mark = struct { text: []const u8 = "", ink: Ink = .black, tilt: Angle = .{} };
    const Plate = struct {
        pub const _class = .{ .name = "Plate" };
        lead: struct { a: u8 = 0, b: u8 = 0 } = .{},
        name: []const u8 = "",
        ink: Ink = .black,
        fill: Fill = .none,
        holes: std.ArrayList(Hole) = .empty,
        marks: []const Mark = &.{},
        corners: [3]u16 = .{ 0, 0, 0 },
        glow: To(Glow) = .{},
        beside: To(Plate) = .{},
        size: ?struct { w: f64 = 0, h: f64 = 0, d: f64 = 0 } = null,
        level: struct { of: u8 = 0 } = .{},
    };
};
/// Between the two: knows `lead.a` and `glow`, not what is in holes.
const Middle = struct {
    const Glow = struct {
        pub const _class = .{ .name = "Glow" };
        strength: f32 = 0,
    };
    const Plate = struct {
        pub const _class = .{ .name = "Plate" };
        lead: struct { a: u8 = 0 } = .{},
        name: []const u8 = "",
        glow: To(Glow) = .{},
    };
};
const Older = struct {
    const Ink = enum(u8) { white, black };
    const Fill = union(enum) { none, solid: u32 };
    const Hole = struct { id: u32 = 0, x: f64 = 0 };
    const Mark = struct { text: []const u8 = "" };
    const Plate = struct {
        pub const _class = .{ .name = "Plate" };
        name: []const u8 = "",
        ink: Ink = .white,
        fill: Fill = .none,
        holes: std.ArrayList(Hole) = .empty,
        marks: []const Mark = &.{},
        corners: [2]u16 = .{ 0, 0 },
        size: ?struct { w: f64 = 0 } = null,
        level: f64 = 1.5,
    };
};

const Set = struct {
    arena: std.heap.ArenaAllocator,
    r: Registry = .{ .track = false },

    fn init(s: *Set, comptime S: type) !void {
        s.* = .{ .arena = .init(testing.allocator) };
        try S.register(&s.r);
    }
    fn deinit(s: *Set) void {
        s.r.deinit(testing.allocator);
        s.arena.deinit();
    }
};

fn written(s: *Set, roots: []const Obj, k: ?*const Kept) ![]u8 {
    var w: std.Io.Writer.Allocating = .init(testing.allocator);
    defer w.deinit();
    try serial.writeWith(&s.r, testing.allocator, roots, &w.writer, .{ .kept = k });
    return s.arena.allocator().dupe(u8, w.written());
}

fn opened(s: *Set, bytes: []const u8, k: ?*Kept) !serial.Tree {
    const al = s.arena.allocator();
    return serial.readWith(&s.r, al, al, bytes, .{ .kept = k, .types_al = testing.allocator });
}

const NewS = model.Static(.{ New.Plate, New.Glow });
const MiddleS = model.Static(.{ Middle.Plate, Middle.Glow });
const OlderS = model.Static(.{Older.Plate});

fn makeNew(s: *Set) !Obj {
    const al = s.arena.allocator();
    const o = try NewS.create(&s.r, al, New.Plate);
    const g = try NewS.create(&s.r, al, New.Glow);
    NewS.partAs(&s.r, New.Glow, g).?.* = .{ .strength = 0.5, .on = .of(o) };
    const p = NewS.partAs(&s.r, New.Plate, o).?;
    p.* = .{ .lead = .{ .a = 3, .b = 4 }, .name = "plate", .ink = .gold, .fill = .{ .gradient = .{ .from = 1, .to = 2 } }, .corners = .{ 7, 8, 9 }, .glow = .of(g), .beside = .of(o), .size = .{ .w = 10, .h = 20, .d = 30 }, .level = .{ .of = 6 } };
    try p.holes.appendSlice(al, &.{
        .{ .id = 11, .x = 1, .thread = "M3", .tap = .{ .pitch = 0.5, .more = "fine" } },
        .{ .id = 12, .x = 2, .thread = "M4" },
        .{ .id = 13, .x = 3, .thread = "M5", .tap = .{ .pitch = 0.8 } },
    });
    p.marks = try al.dupe(New.Mark, &.{ .{ .text = "A", .ink = .gold, .tilt = .{ .turns = 0.25 } }, .{ .text = "B", .ink = .white }, .{ .text = "C" } });
    return o;
}

test "a newer program's file through an older one: nothing lost, untouched" {
    var n: Set = undefined;
    try n.init(NewS);
    defer n.deinit();
    const bytes = try written(&n, &.{try makeNew(&n)}, null);
    var o: Set = undefined;
    try o.init(OlderS);
    defer o.deinit();
    var k: Kept = .{};
    const t = try opened(&o, bytes, &k);
    const p = OlderS.partAs(&o.r, Older.Plate, t.roots[0]).?;
    try testing.expectEqualStrings("plate", p.name);
    try testing.expectEqual(.white, p.ink);
    try testing.expectEqual(1.5, p.level);
    try testing.expectEqual([2]u16{ 7, 8 }, p.corners);
    const again = try written(&o, t.roots, &k);
    // Read by the newer one: written, it is the file it was.
    var n2: Set = undefined;
    try n2.init(NewS);
    defer n2.deinit();
    const t2 = try opened(&n2, again, null);
    try testing.expectEqualSlices(u8, bytes, try written(&n2, t2.roots, null));
    // Again through the older one, from what it wrote.
    var k3: Kept = .{};
    const t3 = try opened(&o, again, &k3);
    try testing.expectEqualSlices(u8, again, try written(&o, t3.roots, &k3));
    // The readable form shows it where it belongs.
    var d: std.Io.Writer.Allocating = .init(testing.allocator);
    defer d.deinit();
    try binary.dump(testing.allocator, again, null, &d.writer);
    for ([_][]const u8{ "\"thread\": \"M4\"", "\"ink\": \"gold\"", "\"gradient\"", "\"strength\"", "\"more\": \"fine\"", "\"degrees\": 90" }) |x|
        try testing.expect(std.mem.indexOf(u8, d.written(), x) != null);
}

test "a newer program's file through one older, then one between: each keeps what the other knew" {
    var n: Set = undefined;
    try n.init(NewS);
    defer n.deinit();
    const bytes = try written(&n, &.{try makeNew(&n)}, null);
    var m: Set = undefined;
    try m.init(MiddleS);
    defer m.deinit();
    var o: Set = undefined;
    try o.init(OlderS);
    defer o.deinit();
    var at = bytes;
    for (0..2) |_| {
        var km: Kept = .{};
        const tm = try opened(&m, at, &km);
        const p = MiddleS.partAs(&m.r, Middle.Plate, tm.roots[0]).?;
        try testing.expectEqual(3, p.lead.a);
        try testing.expectEqual(0.5, MiddleS.partAs(&m.r, Middle.Glow, p.glow.obj().?).?.strength);
        at = try written(&m, tm.roots, &km);
        var ko: Kept = .{};
        const to = try opened(&o, at, &ko);
        at = try written(&o, to.roots, &ko);
    }
    var n2: Set = undefined;
    try n2.init(NewS);
    defer n2.deinit();
    const t2 = try opened(&n2, at, null);
    try testing.expectEqualSlices(u8, bytes, try written(&n2, t2.roots, null));
}

test "changed by the older program: what is kept follows what it was in" {
    var n: Set = undefined;
    try n.init(NewS);
    defer n.deinit();
    const bytes = try written(&n, &.{try makeNew(&n)}, null);
    var o: Set = undefined;
    try o.init(OlderS);
    defer o.deinit();
    const al = o.arena.allocator();
    var k: Kept = .{};
    const t = try opened(&o, bytes, &k);
    const p = OlderS.partAs(&o.r, Older.Plate, t.roots[0]).?;
    p.name = "changed";
    // Chosen here: the kept one is not brought back.
    p.ink = .black;
    p.size.?.w = 11;
    // Hole 12 gone, 13 changed and first, a new one between.
    var holes: std.ArrayList(Older.Hole) = .empty;
    try holes.appendSlice(al, &.{ .{ .id = 13, .x = 33 }, .{ .id = 20, .x = 5 }, .{ .id = 11, .x = 1 } });
    p.holes = holes;
    // One changed, as many as there were.
    p.marks = try al.dupe(Older.Mark, &.{ .{ .text = "A" }, .{ .text = "Bee" }, .{ .text = "C" } });
    const again = try written(&o, t.roots, &k);
    var n2: Set = undefined;
    try n2.init(NewS);
    defer n2.deinit();
    const t2 = try opened(&n2, again, null);
    const q = NewS.partAs(&n2.r, New.Plate, t2.roots[0]).?;
    try testing.expectEqualStrings("changed", q.name);
    try testing.expectEqual(.black, q.ink);
    try testing.expectEqual(@as(u32, 2), q.fill.gradient.to);
    try testing.expectEqual(11, q.size.?.w);
    try testing.expectEqual(30, q.size.?.d);
    try testing.expectEqual(3, q.holes.items.len);
    try testing.expectEqualStrings("M5", q.holes.items[0].thread);
    try testing.expectEqual(33, q.holes.items[0].x);
    try testing.expectEqual(0.8, q.holes.items[0].tap.pitch);
    try testing.expectEqualStrings("", q.holes.items[1].thread);
    try testing.expectEqualStrings("fine", q.holes.items[2].tap.more);
    try testing.expectEqual(.gold, q.marks[0].ink);
    try testing.expectEqual(0.25, q.marks[0].tilt.turns);
    try testing.expectEqual(.white, q.marks[1].ink);
    try testing.expectEqualStrings("Bee", q.marks[1].text);
    // References kept go to the objects they went to.
    try testing.expectEqual(t2.roots[0], NewS.partAs(&n2.r, New.Glow, q.glow.obj().?).?.on.obj().?);
    try testing.expectEqual(t2.roots[0], q.beside.obj().?);
}

test "copied for another thread: what is kept goes along" {
    var n: Set = undefined;
    try n.init(NewS);
    defer n.deinit();
    const bytes = try written(&n, &.{try makeNew(&n)}, null);
    var o: Set = undefined;
    try o.init(OlderS);
    defer o.deinit();
    var k: Kept = .{};
    const t = try opened(&o, bytes, &k);
    var to: std.heap.ArenaAllocator = .init(testing.allocator);
    defer to.deinit();
    var c: copy.Copier = .init(&o.r, to.allocator(), testing.allocator);
    defer c.deinit();
    const x = try c.object(t.roots[0]);
    try c.finish();
    var kc: Kept = .{};
    try kc.copyFrom(to.allocator(), &k, &c);
    const first = try written(&o, t.roots, &k);
    // Nothing of the original is in the copy.
    OlderS.partAs(&o.r, Older.Plate, t.roots[0]).?.* = .{};
    k = .{};
    try testing.expectEqualSlices(u8, first, try written(&o, &.{x}, &kc));
}

const Taken = struct {
    const Plate = struct {
        pub const _class = .{ .name = "Plate" };
        pub const _gone = .{ "level", "lead" };
        title: []const u8 = "",
        pub fn _upgrade(p: *Plate, old: *const serial.Old) !void {
            if (try old.string("name")) |x| p.title = x;
        }
    };
};

test "what an upgrade takes, and fields a type says are gone, are not kept" {
    var n: Set = undefined;
    try n.init(NewS);
    defer n.deinit();
    const bytes = try written(&n, &.{try makeNew(&n)}, null);
    const S = model.Static(.{Taken.Plate});
    var o: Set = undefined;
    try o.init(S);
    defer o.deinit();
    var k: Kept = .{};
    const t = try opened(&o, bytes, &k);
    try testing.expectEqualStrings("plate", S.partAs(&o.r, Taken.Plate, t.roots[0]).?.title);
    const node = k.nodeOf(t.roots[0]).?.kids.items[0].node;
    for (node.extra.items) |x| for ([_][]const u8{ "name", "level", "lead" }) |g| try testing.expect(!std.mem.eql(u8, x.name, g));
    try testing.expectEqual(8, node.extra.items.len);
}

test "files of a set: a kept reference to a listed object goes with it" {
    var n: Set = undefined;
    try n.init(NewS);
    defer n.deinit();
    const na = n.arena.allocator();
    const a = try NewS.create(&n.r, na, New.Plate);
    const b = try NewS.create(&n.r, na, New.Plate);
    NewS.partAs(&n.r, New.Plate, a).?.* = .{ .name = "a", .beside = .of(b) };
    NewS.partAs(&n.r, New.Plate, b).?.* = .{ .name = "b", .beside = .of(a) };
    const W = struct {
        fn set(r: *Registry, sa: Allocator, objs: []const Obj, k: ?*const Kept) ![][]u8 {
            var out: serial.Outside = .{};
            for (objs, 0..) |o, i| try out.put(sa, o, @intCast(i));
            var table: binary.TypeTable = .{};
            const files = try sa.alloc([]u8, objs.len + 1);
            for (objs, files[1..]) |o, *f| {
                var w: std.Io.Writer.Allocating = .init(sa);
                try serial.writeWith(r, sa, &.{o}, &w.writer, .{ .types = &table, .outside = &out, .kept = k });
                f.* = w.written();
            }
            var w: std.Io.Writer.Allocating = .init(sa);
            try table.write(r, sa, &w.writer);
            files[0] = w.written();
            return files;
        }
        fn get(r: *Registry, sa: Allocator, files: [][]u8, k: ?*Kept) ![]Obj {
            var types = try binary.readTypes(sa, files[0]);
            var later: serial.Later = .{};
            const objs = try sa.alloc(Obj, files.len - 1);
            for (files[1..], objs) |f, *o| o.* = (try serial.readWith(r, sa, sa, f, .{ .types = &types, .later = &later, .later_al = sa, .kept = k, .types_al = testing.allocator })).roots[0];
            try later.resolve(&.{});
            if (k) |x| {
                var listed: std.AutoHashMapUnmanaged(Obj, void) = .empty;
                for (objs) |o| try listed.put(sa, o, {});
                x.markListed(&listed);
            }
            return objs;
        }
    };
    var o: Set = undefined;
    try o.init(OlderS);
    defer o.deinit();
    const oa = o.arena.allocator();
    var k: Kept = .{};
    const objs = try W.get(&o.r, oa, try W.set(&n.r, na, &.{ a, b }, null), &k);
    // Both, in the other order: the numbers are others.
    const back = try W.get(&n.r, na, try W.set(&o.r, oa, &.{ objs[1], objs[0] }, &k), null);
    try testing.expectEqualStrings("b", NewS.partAs(&n.r, New.Plate, back[0]).?.name);
    try testing.expectEqual(back[1], NewS.partAs(&n.r, New.Plate, back[0]).?.beside.obj().?);
    try testing.expectEqual(back[0], NewS.partAs(&n.r, New.Plate, back[1]).?.beside.obj().?);
    // b deleted: a's reference to it is none, and b does not come back.
    const one = try W.set(&o.r, oa, &.{objs[0]}, &k);
    const alone = try W.get(&n.r, na, one, null);
    try testing.expectEqual(null, NewS.partAs(&n.r, New.Plate, alone[0]).?.beside.obj());
}

test "items matched: moved, changed, gone" {
    const K = struct {
        fn of(comptime s: []const u8) [s.len]Key {
            var o: [s.len]Key = undefined;
            for (s, &o) |c, *k| k.* = .{ .hash = c };
            return o;
        }
    };
    var a: Node = .{};
    var b: Node = .{};
    const kids = [_]Node.Kid{ .{ .step = .{ .index = 1 }, .node = &a }, .{ .step = .{ .index = 2 }, .node = &b } };
    var out: [5]?*const Node = undefined;
    // Two the same after one put in front.
    matchItems(&K.of("xyyz"), &K.of("nxyyz"), &kids, &out);
    try testing.expectEqualSlices(?*const Node, &.{ null, null, &a, &b, null }, &out);
    matchItems(&K.of("xabz"), &K.of("bqaz"), &kids, out[0..4]);
    try testing.expectEqualSlices(?*const Node, &.{ &b, null, &a, null }, out[0..4]);
    matchItems(&K.of("xabz"), &K.of("xaQz"), &kids, out[0..4]);
    try testing.expectEqualSlices(?*const Node, &.{ null, &a, &b, null }, out[0..4]);
    matchItems(&K.of("xabz"), &K.of("xz"), &kids, out[0..2]);
    try testing.expectEqualSlices(?*const Node, &.{ null, null }, out[0..2]);
}
