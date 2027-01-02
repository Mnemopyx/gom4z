// SPDX-License-Identifier: MIT
// Copyright (c) 2026 the Graven authors. MIT-licensed, as Zig's runtime is (Mnemopyx, 2026-12-19): see LICENSE.

//! The reverse index: "what uses this?" (step 4 toward Graven's move,
//! Mnemopyx 2026-12-19). For each object, every `Ref` slot that refers to
//! it and the object holding that slot.
//!
//! The index is kept up to date at safepoints, not on every store: after a
//! batch of edits, `update` each object whose references changed (or
//! `rebuild` from all of them). Between safepoints it may lag what the
//! objects hold, as a debugger's view would; `check` says whether it does.
//!
//! - `usersOf(obj)`: every slot referring to `obj`, with its holder.
//! - `retarget(old, new)`: rewrites every slot referring to `old` to refer
//!   to `new` (an object moved, or replaced), and the index with them.
//! - `remove(obj)`: forgets what `obj` refers to (it is being destroyed);
//!   `usersOf(obj)` still lists who refers to it, to be cleared first.
//!
//! A `Txns` with an index keeps it, and has its own `usersOf` for asking
//! while a transaction is open.
//!
//! Slots are found by the pointer maps (`Registry.eachRefSlot`), inside
//! slices too, so retargeting writes into the memory those slices hold:
//! it must be writable.

const std = @import("std");
const Allocator = std.mem.Allocator;
const model = @import("model.zig");
const Registry = model.Registry;
const Obj = model.Obj;
const RefSlot = model.RefSlot;

/// A reference to an object: the slot holding it and the object holding
/// that slot.
pub const Use = struct {
    from: Obj,
    slot: *RefSlot,
};

pub const Uses = struct {
    /// Target → the slots referring to it.
    in: std.AutoHashMapUnmanaged(Obj, std.ArrayList(Use)) = .empty,
    /// Holder → the slots it holds that refer to something (as indexed).
    out: std.AutoHashMapUnmanaged(Obj, std.ArrayList(Held)) = .empty,

    /// A slot, and what it referred to when it was indexed.
    const Held = struct { slot: *RefSlot, to: Obj };

    pub fn deinit(u: *Uses, al: Allocator) void {
        var a = u.in.valueIterator();
        while (a.next()) |l| l.deinit(al);
        var b = u.out.valueIterator();
        while (b.next()) |l| l.deinit(al);
        u.in.deinit(al);
        u.out.deinit(al);
    }

    /// Every slot referring to `obj` (as last indexed).
    pub fn usersOf(u: *const Uses, obj: Obj) []const Use {
        const l = u.in.getPtr(obj) orelse return &.{};
        return l.items;
    }

    /// Whether anything refers to `obj`.
    pub fn isUsed(u: *const Uses, obj: Obj) bool {
        return u.usersOf(obj).len != 0;
    }

    /// The index made again from `objects`, every reference they hold.
    pub fn rebuild(u: *Uses, r: *const Registry, al: Allocator, objects: []const Obj) Allocator.Error!void {
        var a = u.in.valueIterator();
        while (a.next()) |l| l.clearRetainingCapacity();
        var b = u.out.valueIterator();
        while (b.next()) |l| l.clearRetainingCapacity();
        for (objects) |o| try u.add(r, al, o);
    }

    /// `obj`'s references indexed again (they changed since the last
    /// safepoint).
    pub fn update(u: *Uses, r: *const Registry, al: Allocator, obj: Obj) Allocator.Error!void {
        u.remove(obj);
        try u.add(r, al, obj);
    }

    /// Forgets what `obj` refers to (it is going). Who refers to it stays
    /// listed: `usersOf(obj)`.
    pub fn remove(u: *Uses, obj: Obj) void {
        const l = u.out.getPtr(obj) orelse return;
        for (l.items) |h| u.dropIn(obj, h);
        l.clearRetainingCapacity();
    }

    /// `obj` gone for good (destroyed): its entries dropped and freed.
    /// What referred to it should have been cleared first.
    pub fn forget(u: *Uses, al: Allocator, obj: Obj) void {
        u.remove(obj);
        if (u.in.fetchRemove(obj)) |kv| {
            var l = kv.value;
            l.deinit(al);
        }
        if (u.out.fetchRemove(obj)) |kv| {
            var l = kv.value;
            l.deinit(al);
        }
    }

    /// Every slot referring to `old` made to refer to `new` (`old` moved
    /// to `new`, or was replaced by it), the index with them. `new` takes
    /// over what `old` referred to when `old`'s own slots moved with it:
    /// `update(new)` then.
    pub fn retarget(u: *Uses, al: Allocator, old: Obj, new: Obj) Allocator.Error!void {
        if (old.eql(new)) return;
        var kv = u.in.fetchRemove(old) orelse return;
        defer kv.value.deinit(al);
        const g = try u.in.getOrPut(al, new);
        if (!g.found_existing) g.value_ptr.* = .empty;
        try g.value_ptr.ensureUnusedCapacity(al, kv.value.items.len);
        for (kv.value.items) |use| {
            use.slot.set(new);
            if (u.out.getPtr(use.from)) |l| for (l.items) |*h| {
                if (h.slot == use.slot) h.to = new;
            };
            g.value_ptr.appendAssumeCapacity(use);
        }
    }

    /// Whether the index holds exactly the references `objects` hold now
    /// (a debug check at a safepoint): the number of differences.
    pub fn check(u: *const Uses, r: *const Registry, al: Allocator, objects: []const Obj) Allocator.Error!usize {
        var fresh: Uses = .{};
        defer fresh.deinit(al);
        try fresh.rebuild(r, al, objects);
        var n: usize = 0;
        for (objects) |o| {
            const want = fresh.usersOf(o);
            const have = u.usersOf(o);
            if (want.len != have.len) {
                n += 1;
                continue;
            }
            for (want) |w| {
                for (have) |h| {
                    if (h.slot == w.slot and h.from.eql(w.from)) break;
                } else n += 1;
            }
        }
        return n;
    }

    fn add(u: *Uses, r: *const Registry, al: Allocator, obj: Obj) Allocator.Error!void {
        const g = try u.out.getOrPut(al, obj);
        if (!g.found_existing) g.value_ptr.* = .empty;
        const C = struct {
            u: *Uses,
            al: Allocator,
            from: Obj,
            list: *std.ArrayList(Held),
            err: ?Allocator.Error = null,
            fn f(c: *@This(), slot: *RefSlot) void {
                if (c.err != null) return;
                const to = slot.get() orelse return;
                c.list.append(c.al, .{ .slot = slot, .to = to }) catch |e| {
                    c.err = e;
                    return;
                };
                const t = c.u.in.getOrPut(c.al, to) catch |e| {
                    c.err = e;
                    return;
                };
                if (!t.found_existing) t.value_ptr.* = .empty;
                t.value_ptr.append(c.al, .{ .from = c.from, .slot = slot }) catch |e| {
                    c.err = e;
                };
            }
        };
        var c: C = .{ .u = u, .al = al, .from = obj, .list = g.value_ptr };
        r.eachRefSlot(obj, &c, C.f);
        if (c.err) |e| return e;
    }

    /// The slot may refer to something else by now: it is dropped from what
    /// it was indexed under.
    fn dropIn(u: *Uses, from: Obj, h: Held) void {
        const l = u.in.getPtr(h.to) orelse return;
        // What was indexed last is what most often goes.
        var i = l.items.len;
        while (i > 0) {
            i -= 1;
            const x = l.items[i];
            if (x.slot == h.slot and x.from.eql(from)) {
                _ = l.swapRemove(i);
                return;
            }
        }
    }
};

// ----------------------------------------------------------------- tests

const Space = struct {
    pub const _class = .{};
    name: []const u8 = "",
};

const Frame = struct {
    pub const _class = .{ .extends = Space };
    shown_in: model.Ref(Space) = .{},
    insets: []model.Ref(Space) = &.{},
};

const Sketch = struct {
    pub const _class = .{ .extends = Space };
};

test "typed references and the reverse index: who uses this, kept at safepoints, retargeted" {
    const al = std.testing.allocator;
    const S = model.Static(.{ Frame, Sketch });
    var r: Registry = .{};
    defer r.deinit(al);
    try S.register(&r);

    const f = try S.create(&r, al, Frame);
    defer r.destroy(al, f);
    const a = try S.create(&r, al, Sketch);
    defer r.destroy(al, a);
    const b = try S.create(&r, al, Sketch);
    defer r.destroy(al, b);
    S.partAs(&r, Space, a).?.name = "A";
    S.partAs(&r, Space, b).?.name = "B";

    // Typed references: checked when made, read through the class's part.
    const ra = model.Ref(Space).to(&r, a).?;
    try std.testing.expect(model.Ref(Frame).to(&r, a) == null);
    try std.testing.expectEqualStrings("A", ra.get(&r).?.name);
    try std.testing.expectEqualStrings("A", S.deref(&r, ra).?.name);

    var insets = [_]model.Ref(Space){ ra, .{}, ra };
    S.partAs(&r, Frame, f).?.* = .{ .shown_in = ra, .insets = &insets };

    var u: Uses = .{};
    defer u.deinit(al);
    const all = [_]Obj{ f, a, b };
    try u.rebuild(&r, al, &all);
    try std.testing.expectEqual(@as(usize, 3), u.usersOf(a).len);
    try std.testing.expect(!u.isUsed(b) and !u.isUsed(f));
    try std.testing.expectEqual(f, u.usersOf(a)[0].from);
    try std.testing.expectEqual(@as(usize, 0), try u.check(&r, al, &all));

    // An edit: the index lags until the next safepoint updates it.
    S.partAs(&r, Frame, f).?.shown_in = .of(b);
    try std.testing.expect(try u.check(&r, al, &all) != 0);
    try u.update(&r, al, f);
    try std.testing.expectEqual(@as(usize, 0), try u.check(&r, al, &all));
    try std.testing.expectEqual(@as(usize, 2), u.usersOf(a).len);
    try std.testing.expectEqual(@as(usize, 1), u.usersOf(b).len);

    // A replaced by B everywhere: every slot rewritten, the index with it.
    try u.retarget(al, a, b);
    try std.testing.expect(insets[0].obj().?.eql(b) and insets[2].obj().?.eql(b) and insets[1].obj() == null);
    try std.testing.expectEqual(@as(usize, 3), u.usersOf(b).len);
    try std.testing.expect(!u.isUsed(a));
    try std.testing.expectEqual(@as(usize, 0), try u.check(&r, al, &all));

    // The frame going: what it referred to is no longer used.
    u.remove(f);
    try std.testing.expect(!u.isUsed(b));
}
