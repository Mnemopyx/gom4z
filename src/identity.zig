// SPDX-License-Identifier: MIT
// Copyright (c) 2026 the Graven authors. MIT-licensed, as Zig's runtime is (Mnemopyx, 2026-12-19): see LICENSE.

//! The identity layer (step 3 toward Graven's move, Mnemopyx 2026-12-19:
//! object IDs are not part of the base model, but a layer on top of it).
//!
//! Inside the model, objects refer to each other by `Ref(C)` pointers. An
//! `Identity` table is for what must name an object from outside the
//! pointer graph, or beyond the run it lives in: recorded actions and undo,
//! extension, script and MCP handles that outlast a session, links between
//! files. It maps objects to stable IDs and back, beside the objects:
//! objects' parts are untouched, and an object without an ID costs
//! nothing.
//!
//! - An ID is 128 random bits, made once and never reused (`Id.generate`);
//!   whoever records the action that made an object records its ID, and
//!   replaying gives the same one back (`assign`).
//! - A class whose every object needs an ID says so in its tag:
//!   `pub const _class = .{ .identified = true };` (derived classes too);
//!   `create` here gives each a new ID.
//! - A field may hold an ID naming an object (noted `.id_of = C`):
//!   `eachIdRef` resolves such fields through the table.
//! - Saving: `serial.write` and `serial.read` record and restore the IDs
//!   of the objects that have one when given a table.
//! - Moving objects (a safepoint): `moved(old, new)`; IDs never change.

const std = @import("std");
const Allocator = std.mem.Allocator;
const model = @import("model.zig");
const Registry = model.Registry;
const Obj = model.Obj;
const RefSlot = model.RefSlot;
const Copier = @import("copy.zig").Copier;
const TypeId = model.TypeId;

/// A stable ID: 128 random bits; `.none` names nothing.
pub const Id = enum(u128) {
    none = 0,
    _,

    /// A new ID from `io`'s cryptographically secure generator (never
    /// `none`). At this size no two IDs made anywhere collide.
    pub fn generate(io: std.Io) Id {
        while (true) {
            var b: [16]u8 = undefined;
            io.random(&b);
            const v = std.mem.readInt(u128, &b, .little);
            if (v != 0) return @enumFromInt(v);
        }
    }

    /// As 32 lower-case hex digits.
    pub fn hex(id: Id) [32]u8 {
        var out: [32]u8 = undefined;
        _ = std.fmt.bufPrint(&out, "{x:0>32}", .{@intFromEnum(id)}) catch unreachable;
        return out;
    }

    /// From 32 hex digits.
    pub fn parse(s: []const u8) ?Id {
        if (s.len != 32) return null;
        return @enumFromInt(std.fmt.parseInt(u128, s, 16) catch return null);
    }
};

pub const Error = Allocator.Error || error{ IdTaken, HasId };

pub const Identity = struct {
    by_id: std.AutoHashMapUnmanaged(Id, Obj) = .empty,
    of: std.AutoHashMapUnmanaged(Obj, Id) = .empty,

    pub fn deinit(t: *Identity, al: Allocator) void {
        t.by_id.deinit(al);
        t.of.deinit(al);
    }

    /// How many objects have an ID.
    pub fn count(t: *const Identity) usize {
        return t.of.count();
    }

    /// `obj`'s ID, if it has one.
    pub fn idOf(t: *const Identity, obj: Obj) ?Id {
        return t.of.get(obj);
    }

    /// The object `id` names, if any.
    pub fn find(t: *const Identity, id: Id) ?Obj {
        return t.by_id.get(id);
    }

    /// Gives `obj` the ID `id` (recorded by an action, or read from a
    /// file). The same ID again is fine; another ID, or an ID that names
    /// another object, is refused.
    pub fn assign(t: *Identity, al: Allocator, obj: Obj, id: Id) Error!void {
        std.debug.assert(id != .none);
        if (t.of.get(obj)) |had| return if (had == id) {} else error.HasId;
        if (t.by_id.get(id)) |other| return if (other.eql(obj)) {} else error.IdTaken;
        try t.by_id.ensureUnusedCapacity(al, 1);
        try t.of.ensureUnusedCapacity(al, 1);
        t.by_id.putAssumeCapacity(id, obj);
        t.of.putAssumeCapacity(obj, id);
    }

    /// `obj`'s ID, a new one from `io` if it had none.
    pub fn give(t: *Identity, al: Allocator, io: std.Io, obj: Obj) Error!Id {
        if (t.of.get(obj)) |id| return id;
        const id = Id.generate(io);
        try t.assign(al, obj, id);
        return id;
    }

    /// Drops `obj`'s ID (it is being destroyed). The ID is never given
    /// again: an object that comes back (undo) is assigned it anew.
    pub fn forget(t: *Identity, obj: Obj) void {
        const kv = t.of.fetchRemove(obj) orelse return;
        _ = t.by_id.remove(kv.value);
    }

    /// `old` now lives at `new` (moved at a safepoint): its ID follows.
    pub fn moved(t: *Identity, al: Allocator, old: Obj, new: Obj) Allocator.Error!void {
        const kv = t.of.fetchRemove(old) orelse return;
        try t.of.put(al, new, kv.value);
        t.by_id.putAssumeCapacity(kv.value, new);
    }

    /// The IDs in `from` of the objects `c` has copied, for their copies.
    pub fn copyFrom(t: *Identity, al: Allocator, from: *const Identity, c: *const Copier) Error!void {
        var it = from.of.iterator();
        while (it.next()) |e| if (c.copies.get(e.key_ptr.ptr)) |to| try t.assign(al, to, e.value_ptr.*);
    }

    /// Whether class `t` (or a class it extends) is tagged `.identified`.
    pub fn identified(r: *const Registry, t: TypeId) bool {
        var at = t;
        while (r.get(at)) |inf| {
            const c = inf.type.class;
            if (c.identified) return true;
            at = c.parent;
        }
        return false;
    }

    /// A new object of class `ty`; an ID from `io` too when its class is
    /// identified.
    pub fn create(t: *Identity, r: *Registry, al: Allocator, io: std.Io, ty: TypeId) (model.Error || Error)!Obj {
        const obj = try r.create(al, ty);
        errdefer r.destroy(al, obj);
        if (identified(r, ty)) _ = try t.give(al, io, obj);
        return obj;
    }

    /// Destroys `obj`, forgetting its ID.
    pub fn destroy(t: *Identity, r: *Registry, al: Allocator, obj: Obj) void {
        t.forget(obj);
        r.destroy(al, obj);
    }

    /// Each field of `obj` noted `.id_of` that holds an ID:
    /// `f(ctx, class it names, id, object it resolves to or null)`.
    pub fn eachIdRef(t: *const Identity, r: *const Registry, obj: Obj, ctx: anytype, comptime f: fn (@TypeOf(ctx), TypeId, Id, ?Obj) void) void {
        const C = struct {
            t: *const Identity,
            r: *const Registry,
            inner: @TypeOf(ctx),
            fn visit(c: *const @This(), v: Registry.Visit) bool {
                const inf = c.r.get(v.type).?;
                if (v.notes.id_of != .none and inf.size == 16) {
                    const raw = @as(*align(1) const u128, @ptrCast(v.ptr)).*;
                    if (raw != 0) {
                        const id: Id = @enumFromInt(raw);
                        f(c.inner, v.notes.id_of, id, c.t.find(id));
                    }
                    return false;
                }
                return inf.holds_refs;
            }
        };
        const c: C = .{ .t = t, .r = r, .inner = ctx };
        r.walk(obj, &c, C.visit);
    }
};

// ----------------------------------------------------------------- tests

const Space = struct {
    pub const _class = .{ .identified = true };
    name: []const u8 = "",
};

const Sketch = struct {
    pub const _class = .{ .extends = Space };
    pub const _fields = .{ .from = .{ .id_of = Space } };
    from: Id = .none,
};

const Note = struct {
    pub const _class = .{};
    text: []const u8 = "",
};

test "IDs beside the objects: given, found, kept through a save, resolved in ID fields" {
    const al = std.testing.allocator;
    const io = std.testing.io;
    const S = model.Static(.{ Sketch, Note });
    var r: Registry = .{};
    defer r.deinit(al);
    try S.register(&r);
    var ids: Identity = .{};
    defer ids.deinit(al);

    // Identified classes (and those extending them) get one as made.
    const a = try ids.create(&r, al, io, S.id(Space));
    const b = try ids.create(&r, al, io, S.id(Sketch));
    const n = try ids.create(&r, al, io, S.id(Note));
    try std.testing.expect(ids.idOf(a) != null and ids.idOf(b) != null);
    try std.testing.expect(ids.idOf(n) == null);
    try std.testing.expectEqual(a, ids.find(ids.idOf(a).?).?);

    // An action replayed assigns the recorded ID; a clash is refused.
    const recorded = Id.parse("0123456789abcdef0123456789abcdef").?;
    try ids.assign(al, n, recorded);
    const m = try ids.create(&r, al, io, S.id(Note));
    defer ids.destroy(&r, al, m);
    try std.testing.expectError(error.IdTaken, ids.assign(al, m, recorded));
    try std.testing.expectError(error.HasId, ids.assign(al, n, Id.parse("ffffffffffffffffffffffffffffffff").?));
    try ids.assign(al, n, recorded); // the same again is fine
    try std.testing.expectEqualStrings("0123456789abcdef0123456789abcdef", &recorded.hex());

    // An ID field resolved through the table.
    S.partAs(&r, Sketch, b).?.from = ids.idOf(a).?;
    var hit: ?Obj = null;
    ids.eachIdRef(&r, b, &hit, struct {
        fn f(h: *?Obj, cls: TypeId, id: Id, to: ?Obj) void {
            _ = cls;
            _ = id;
            h.* = to;
        }
    }.f);
    try std.testing.expectEqual(a, hit.?);

    // Saved and read again: the IDs come back with the objects.
    const serial = @import("serial.zig");
    var buf: std.Io.Writer.Allocating = .init(al);
    defer buf.deinit();
    try serial.writeWith(&r, al, &.{ a, b, n }, &buf.writer, .{ .identity = &ids });
    var r2: Registry = .{};
    defer r2.deinit(al);
    try S.register(&r2);
    var ids2: Identity = .{};
    defer ids2.deinit(al);
    var data: std.heap.ArenaAllocator = .init(al);
    defer data.deinit();
    const tree = try serial.readWith(&r2, al, data.allocator(), buf.written(), .{ .identity = &ids2 });
    defer tree.deinit(&r2, al);
    try std.testing.expectEqual(ids.idOf(a).?, ids2.idOf(tree.roots[0]).?);
    try std.testing.expectEqual(recorded, ids2.idOf(tree.roots[2]).?);
    try std.testing.expectEqual(tree.roots[0], ids2.find(S.partAs(&r2, Sketch, tree.roots[1]).?.from).?);

    // Moved at a safepoint: the ID follows; destroyed: forgotten.
    const id_b = ids.idOf(b).?;
    const b2 = try r.create(al, b.type);
    @memcpy(b2.bytes()[0..r.get(b.type).?.size], b.bytes()[0..r.get(b.type).?.size]);
    try ids.moved(al, b, b2);
    try std.testing.expectEqual(b2, ids.find(id_b).?);
    ids.destroy(&r, al, b);
    try std.testing.expect(ids.find(id_b) != null);
    ids.destroy(&r, al, b2);
    try std.testing.expect(ids.find(id_b) == null);
    ids.destroy(&r, al, a);
    ids.destroy(&r, al, n);
    try std.testing.expectEqual(@as(usize, 0), ids.count());
    try std.testing.expect(ids.idOf(m) == null);
}
