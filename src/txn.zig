// SPDX-License-Identifier: MIT
// Copyright (c) 2026 the Graven authors. MIT-licensed, as Zig's runtime is (Mnemopyx, 2026-12-19): see LICENSE.

//! The transaction layer (Mnemopyx, 2026-12-19): optional, beside the base
//! model like `identity.zig`; the reactive layer (`react.zig`) needs it.
//!
//! A transaction is the moment "the writes are in, now propagate":
//!
//! - `begin` opens one (they nest: only the outermost counts). Field
//!   writes made through it (`set`, `wrote`) are logged for propagation;
//!   structural changes (`create`, `destroy`, `setRef`) may happen only
//!   inside one, and only through it (debug builds check `create` and
//!   `destroy` in the registry itself).
//! - `end` closes it: the reverse index (`Uses`, if given) is brought up to
//!   date, then each hook's `end` runs (the reactive layer propagates
//!   there), then the objects destroyed in it are freed. That is the
//!   safepoint.
//! - `dispatch` queues follow-up work (an effect cannot write state: it
//!   asks for a new transaction). The queue is drained after the outermost
//!   `end`, each job in a transaction of its own, linked to its cause;
//!   loops are caught (Mnemopyx, 2026-12-19: dependency loops are a real
//!   issue, make a decent attempt to catch them): a job that brings the
//!   fields it writes back to values it already gave them in the same
//!   chain is going round (oscillating), and one that keeps running
//!   without the chain ending (`max_repeats`) is not settling; either is
//!   stopped and recorded in `loops`. `max_chain` is a last-resort cap on
//!   any chain's length.
//!
//! No revert, no undo log and no action names (Mnemopyx, 2026-12-19: not
//! comfortable using revert as undo yet). Undo and named actions are the
//! application's: an application action is "begin, do the work, end".
//! For an undo kept there (atk4z's, 2027-01-02) there is what only this
//! layer can do: an object taken out without being freed, so that it can be
//! put back at the same address (`takeOut`, `putBack`, `free`), and the
//! open transaction's log cut back to a `mark`, so that no hook hears of
//! what was undone before the end (`cutBack`).

const std = @import("std");
const Allocator = std.mem.Allocator;
const model = @import("model.zig");
const uses_mod = @import("uses.zig");
const Registry = model.Registry;
const Obj = model.Obj;
const RefSlot = model.RefSlot;
const TypeId = model.TypeId;

/// A field written: its object, the class whose part holds it, and where
/// in that part.
pub const Write = struct {
    obj: Obj,
    class: TypeId,
    offset: u32,
    size: u32,
};

/// A structural change.
pub const Change = union(enum) {
    created: Obj,
    destroyed: Obj,
    /// A reference slot `holder` holds was set to `new` (was `old`).
    ref: struct { holder: Obj, slot: *RefSlot, old: ?Obj, new: ?Obj },
    /// `holder`'s references changed wholesale (a slice of references
    /// replaced): read again.
    refs: Obj,
};

/// What one transaction did, given to the hooks at its end.
pub const Record = struct {
    /// The transaction's number (1, 2, …).
    serial: u64,
    /// The transaction whose effect queued this one (0: none).
    cause: u64,
    writes: []const Write,
    changes: []const Change,
};

/// Follow-up work, run in a transaction of its own after the current one.
pub const Job = struct {
    ctx: ?*anyopaque = null,
    run: *const fn (ctx: ?*anyopaque, t: *Txns) anyerror!void,
    /// Frees `ctx` when the job has run or was dropped.
    free: ?*const fn (ctx: ?*anyopaque) void = null,
    /// Who asked (the reactive layer gives the effect's node), for loop
    /// detection and reports; 0: not known.
    origin: usize = 0,
    /// Set by `dispatch`.
    cause: u64 = 0,
    chain: u16 = 0,

    fn key(j: Job) u64 {
        var h = std.hash.Wyhash.init(0);
        h.update(std.mem.asBytes(&j.origin));
        h.update(std.mem.asBytes(&@intFromPtr(j.run)));
        h.update(std.mem.asBytes(&@intFromPtr(j.ctx)));
        return h.final();
    }
};

/// A loop through follow-up jobs, caught and stopped.
pub const Loop = struct {
    pub const Kind = enum {
        /// The job set the same fields to values it had already given them
        /// in this chain: it was going round.
        repeats,
        /// The job kept running (`max_repeats`) with the chain not ending.
        not_settling,
        /// The chain passed `max_chain`.
        too_long,
    };
    kind: Kind,
    /// The transaction the chain began with.
    cause: u64,
    origin: usize,
    /// How many follow-ups deep it was caught.
    chain: u16,
};

/// Called at each outermost `begin` and `end`. What it works on it finds
/// from the `Txns` (`@fieldParentPtr` of the struct holding it).
pub const Hook = struct {
    begin: ?*const fn (t: *Txns) void = null,
    end: *const fn (t: *Txns, rec: *const Record) anyerror!void,
    /// Called by `cutBack` with what is being cut (its values put back, its
    /// objects not yet freed): for a hook that works from values read while
    /// the transaction is open.
    cut: ?*const fn (t: *Txns, rec: *const Record) void = null,
};

/// What is the same for every `Txns` of a kind: code, and limits.
pub const Rules = struct {
    hooks: []const Hook = &.{},
    /// A job run more often than this in one chain is not settling.
    max_repeats: u16 = 100,
    /// The last-resort cap on a chain's length (Svelte's is about 1000).
    max_chain: u16 = 1000,
};

pub const Txns = struct {
    r: *Registry,
    al: Allocator,
    /// The reverse index to keep at each safepoint, if any.
    uses: ?*uses_mod.Uses = null,
    rules: *const Rules = &.{},

    depth: u32 = 0,
    serial: u64 = 0,
    cause: u64 = 0,
    chain: u16 = 0,
    writes: std.ArrayList(Write) = .empty,
    changes: std.ArrayList(Change) = .empty,
    queue: std.ArrayList(Job) = .empty,
    /// Objects taken out and not freed: whoever took them out may put them
    /// back. `deinit` frees those still here.
    out: std.AutoHashMapUnmanaged(Obj, void) = .empty,
    /// How many of `changes` the reverse index has taken in.
    indexed: usize = 0,
    /// Holders `index` has read, each once however often it changed.
    read: std.AutoHashMapUnmanaged(Obj, void) = .empty,
    draining: bool = false,
    /// Follow-up jobs dropped as loops.
    stopped: usize = 0,
    /// The loops caught (cleared by the host when reported).
    loops: std.ArrayList(Loop) = .empty,
    /// The last error a hook or a follow-up job returned.
    last_error: ?anyerror = null,

    pub fn deinit(t: *Txns) void {
        for (t.queue.items) |j| if (j.free) |f| f(j.ctx);
        var it = t.out.keyIterator();
        while (it.next()) |o| t.leave(o.*);
        it = t.out.keyIterator();
        while (it.next()) |o| t.freeNow(o.*);
        t.out.deinit(t.al);
        t.read.deinit(t.al);
        t.writes.deinit(t.al);
        t.changes.deinit(t.al);
        t.queue.deinit(t.al);
        t.loops.deinit(t.al);
    }

    pub fn isOpen(t: *const Txns) bool {
        return t.depth > 0;
    }

    /// The open transaction's number (0: none open).
    pub fn current(t: *const Txns) u64 {
        return if (t.depth > 0) t.serial else 0;
    }

    pub fn begin(t: *Txns) void {
        if (t.depth == 0) {
            t.serial += 1;
            for (t.rules.hooks) |h| if (h.begin) |f| f(t);
        }
        t.depth += 1;
    }

    fn requireOpen(t: *const Txns) void {
        if (t.depth == 0) @panic("gom4z: a structural change or logged write outside a transaction (Txns.begin first)");
    }

    /// A new object of class `ty`, made inside the open transaction.
    pub fn create(t: *Txns, ty: TypeId) model.Error!Obj {
        t.requireOpen();
        try t.changes.ensureUnusedCapacity(t.al, 1);
        model.in_transaction_call = true;
        defer model.in_transaction_call = false;
        const obj = try t.r.create(t.al, ty);
        t.changes.appendAssumeCapacity(.{ .created = obj });
        return obj;
    }

    /// A new `C` (a Zig class in the registry).
    pub fn createAs(t: *Txns, comptime C: type) model.Error!Obj {
        return t.create(t.r.idOf(C) orelse return error.NoSuchType);
    }

    /// `obj` destroyed: freed at the transaction's end, after the hooks
    /// (so propagation can still see it go).
    pub fn destroy(t: *Txns, obj: Obj) Allocator.Error!void {
        t.requireOpen();
        try t.changes.append(t.al, .{ .destroyed = obj });
    }

    /// `obj` destroyed as far as any hook can tell, but not freed: it is
    /// kept as it is, for `putBack` or `free`.
    pub fn takeOut(t: *Txns, obj: Obj) Allocator.Error!void {
        t.requireOpen();
        try t.changes.ensureUnusedCapacity(t.al, 1);
        try t.out.ensureUnusedCapacity(t.al, 1);
        std.debug.assert(!t.out.contains(obj));
        t.changes.appendAssumeCapacity(.{ .destroyed = obj });
        t.out.putAssumeCapacity(obj, {});
    }

    /// An object taken out is there again, at the address it had; hooks see
    /// it created. Not in the transaction that took it out: `cutBack` that.
    pub fn putBack(t: *Txns, obj: Obj) Allocator.Error!void {
        t.requireOpen();
        try t.changes.append(t.al, .{ .created = obj });
        std.debug.assert(t.out.remove(obj));
    }

    /// Frees objects taken out, which may refer to each other: they will
    /// not be put back. No hook hears of it, having heard them go.
    pub fn free(t: *Txns, objs: []const Obj) void {
        for (objs) |o| {
            std.debug.assert(t.out.remove(o));
            t.leave(o);
        }
        for (objs) |o| t.freeNow(o);
    }

    /// Checked builds look for references to an object that is freed; those
    /// from objects freed with it do not count.
    fn leave(t: *Txns, obj: Obj) void {
        if (model.checks) _ = t.r.live.remove(obj);
    }

    fn freeNow(t: *Txns, obj: Obj) void {
        model.in_transaction_call = true;
        defer model.in_transaction_call = false;
        t.r.destroy(t.al, obj);
    }

    /// How much the open transaction has logged so far.
    pub const Mark = struct { writes: usize, changes: usize, queue: usize };

    pub fn mark(t: *const Txns) Mark {
        t.requireOpen();
        return .{ .writes = t.writes.items.len, .changes = t.changes.items.len, .queue = t.queue.items.len };
    }

    /// The open transaction's log as it was at `m`, so that no hook's `end`
    /// hears of anything since. Objects created since are freed, those destroyed
    /// or taken out since stay, and jobs asked for since are dropped. What
    /// was written since the caller has put back: old values are not kept
    /// here.
    pub fn cutBack(t: *Txns, m: Mark) void {
        t.requireOpen();
        const rec: Record = .{ .serial = t.serial, .cause = t.cause, .writes = t.writes.items[m.writes..], .changes = t.changes.items[m.changes..] };
        if (t.uses) |u| if (t.indexed > m.changes) {
            const known = t.changes.items[m.changes..t.indexed];
            for (known) |c| t.reindex(switch (c) {
                .created => continue,
                .ref => |x| x.holder,
                .refs, .destroyed => |o| o,
            });
            for (known) |c| if (c == .created) u.forget(t.al, c.created);
            t.indexed = m.changes;
        };
        for (t.rules.hooks) |h| if (h.cut) |f| f(t, &rec);
        for (t.changes.items[m.changes..]) |c| switch (c) {
            .destroyed => |o| _ = t.out.remove(o),
            .created => |o| t.leave(o),
            else => {},
        };
        for (t.changes.items[m.changes..]) |c| switch (c) {
            .created => |o| t.freeNow(o),
            else => {},
        };
        for (t.queue.items[m.queue..]) |j| if (j.free) |f| f(j.ctx);
        t.queue.shrinkRetainingCapacity(m.queue);
        t.changes.shrinkRetainingCapacity(m.changes);
        t.writes.shrinkRetainingCapacity(m.writes);
    }

    /// A reference slot of `holder` set to `new`.
    pub fn setRef(t: *Txns, holder: Obj, slot: *RefSlot, new: ?Obj) Allocator.Error!void {
        t.requireOpen();
        try t.changes.append(t.al, .{ .ref = .{ .holder = holder, .slot = slot, .old = slot.get(), .new = new } });
        slot.set(new);
    }

    /// `holder`'s references changed other than through `setRef` (a slice
    /// of references replaced, set by hand): read again at the end.
    pub fn rewired(t: *Txns, holder: Obj) Allocator.Error!void {
        t.requireOpen();
        try t.changes.append(t.al, .{ .refs = holder });
    }

    /// A field of class `class`'s part of `obj` was written (`offset`,
    /// `size` within the part).
    pub fn wrote(t: *Txns, obj: Obj, class: TypeId, offset: u32, size: u32) Allocator.Error!void {
        t.requireOpen();
        try t.writes.append(t.al, .{ .obj = obj, .class = class, .offset = offset, .size = size });
    }

    /// Writes field `name` of `C`'s part of `obj` and logs it.
    pub fn set(t: *Txns, obj: Obj, comptime C: type, comptime name: []const u8, value: @FieldType(C, name)) Allocator.Error!void {
        const p = t.r.partAs(C, obj) orelse @panic("gom4z: Txns.set on an object that is not a " ++ @typeName(C));
        // (Written only if it is logged too.)
        try t.writes.ensureUnusedCapacity(t.al, 1);
        @field(p, name) = value;
        try t.wrote(obj, t.r.idOf(C).?, @offsetOf(C, name), @sizeOf(@FieldType(C, name)));
    }

    /// Queues `job` to run after this transaction, in one of its own.
    pub fn dispatch(t: *Txns, job: Job) Allocator.Error!void {
        var j = job;
        j.cause = if (t.depth > 0) t.serial else t.cause;
        j.chain = t.chain + 1;
        try t.queue.append(t.al, j);
    }

    /// Closes the transaction; at the outermost, the safepoint: the reverse
    /// index, the hooks, the destroyed objects freed, then queued jobs.
    pub fn end(t: *Txns) void {
        std.debug.assert(t.depth > 0);
        t.depth -= 1;
        if (t.depth > 0) return;
        t.safepoint();
        if (!t.draining) t.drain();
    }

    /// Every slot referring to `obj`, also by what the open transaction has
    /// done so far: the reverse index brought up to date first. Empty
    /// without one.
    pub fn usersOf(t: *Txns, obj: Obj) []const uses_mod.Use {
        t.index();
        return (t.uses orelse return &.{}).usersOf(obj);
    }

    /// The reverse index takes in what was changed since it last did.
    pub fn index(t: *Txns) void {
        const u = t.uses orelse return;
        if (t.indexed == t.changes.items.len) return;
        // Clearing a map takes as long as it is large, and a small change
        // is not to take as long as the large one before it.
        defer if (t.read.capacity() > 1024) t.read.clearAndFree(t.al) else t.read.clearRetainingCapacity();
        for (t.changes.items[t.indexed..]) |c| {
            const holder = switch (c) {
                .created, .refs => |o| o,
                .ref => |x| x.holder,
                .destroyed => |o| {
                    _ = t.read.remove(o);
                    u.remove(o);
                    continue;
                },
            };
            // With no memory to know it by, it is read again.
            if (t.read.getOrPut(t.al, holder)) |g| {
                if (g.found_existing) continue;
            } else |_| {}
            t.reindex(holder);
        }
        t.indexed = t.changes.items.len;
    }

    fn reindex(t: *Txns, holder: Obj) void {
        t.uses.?.update(t.r, t.al, holder) catch |e| {
            t.last_error = e;
        };
    }

    fn safepoint(t: *Txns) void {
        t.index();
        const rec: Record = .{ .serial = t.serial, .cause = t.cause, .writes = t.writes.items, .changes = t.changes.items };
        for (t.rules.hooks) |h| h.end(t, &rec) catch |e| {
            t.last_error = e;
        };
        t.depth += 1;
        model.in_transaction_call = true;
        for (t.changes.items) |c| switch (c) {
            .destroyed => |o| {
                if (t.uses) |u| u.forget(t.al, o);
                if (!t.out.contains(o)) t.r.destroy(t.al, o);
            },
            else => {},
        };
        model.in_transaction_call = false;
        t.depth -= 1;
        t.writes.clearRetainingCapacity();
        t.changes.clearRetainingCapacity();
        t.indexed = 0;
    }

    /// The values of the fields the open transaction wrote, as one hash.
    fn writtenState(t: *const Txns) u64 {
        var h = std.hash.Wyhash.init(1);
        for (t.writes.items) |w| {
            const part = t.r.part(w.obj, w.class) orelse continue;
            h.update(std.mem.asBytes(&w.obj.ptr));
            h.update(std.mem.asBytes(&w.offset));
            h.update(part[w.offset..][0..w.size]);
        }
        return h.final();
    }

    fn caught(t: *Txns, kind: Loop.Kind, j: Job) void {
        t.stopped += 1;
        t.loops.append(t.al, .{ .kind = kind, .cause = j.cause, .origin = j.origin, .chain = j.chain }) catch {};
        // The rest of what this job's origin asked for goes too.
        var i: usize = 0;
        while (i < t.queue.items.len) {
            const q = t.queue.items[i];
            if (q.key() == j.key()) {
                _ = t.queue.orderedRemove(i);
                if (q.free) |f| f(q.ctx);
                t.stopped += 1;
            } else i += 1;
        }
    }

    fn drain(t: *Txns) void {
        t.draining = true;
        defer t.draining = false;
        // Per job, what it left the fields it wrote as, and how often it ran.
        var states: std.AutoHashMapUnmanaged(struct { u64, u64 }, void) = .empty;
        defer states.deinit(t.al);
        var runs: std.AutoHashMapUnmanaged(u64, u16) = .empty;
        defer runs.deinit(t.al);
        while (t.queue.items.len > 0) {
            const j = t.queue.orderedRemove(0);
            defer if (j.free) |f| f(j.ctx);
            if (j.chain > t.rules.max_chain) {
                t.caught(.too_long, j);
                continue;
            }
            const k = j.key();
            const g = runs.getOrPut(t.al, k) catch null;
            if (g) |e| {
                if (!e.found_existing) e.value_ptr.* = 0;
                e.value_ptr.* += 1;
                if (e.value_ptr.* > t.rules.max_repeats) {
                    t.caught(.not_settling, j);
                    continue;
                }
            }
            t.cause = j.cause;
            t.chain = j.chain;
            t.begin();
            j.run(j.ctx, t) catch |e| {
                t.last_error = e;
            };
            // Going round: the same job leaving the same values again.
            const seen = if (t.writes.items.len > 0)
                (states.fetchPut(t.al, .{ k, t.writtenState() }, {}) catch null) != null
            else
                false;
            if (seen) {
                // Its writes stand (the transaction ends as usual), but
                // nothing it asks for afterwards runs.
                t.end();
                t.caught(.repeats, j);
                continue;
            }
            t.end();
        }
        t.cause = 0;
        t.chain = 0;
    }
};

// ----------------------------------------------------------------- tests

const Space = struct {
    pub const _class = .{};
    name: []const u8 = "",
    size: u32 = 0,
};

const Frame = struct {
    pub const _class = .{ .extends = Space };
    shown_in: model.Ref(Space) = .{},
};

test "transactions: structure only inside one, writes logged, the reverse index kept at the end" {
    const al = std.testing.allocator;
    const S = model.Static(.{Frame});
    var r: Registry = .{};
    defer r.deinit(al);
    try S.register(&r);
    var u: uses_mod.Uses = .{};
    defer u.deinit(al);
    r.structure_guard = true;
    const Seen = struct {
        n: usize = 0,
        writes: usize = 0,
        created: usize = 0,
        t: Txns,
        fn end(tx: *Txns, rec: *const Record) anyerror!void {
            const s: *@This() = @alignCast(@fieldParentPtr("t", tx));
            s.n += 1;
            s.writes += rec.writes.len;
            for (rec.changes) |c| if (c == .created) {
                s.created += 1;
            };
        }
    };
    var seen: Seen = .{ .t = .{ .r = &r, .al = al, .uses = &u, .rules = &.{ .hooks = &.{.{ .end = Seen.end }} } } };
    const t = &seen.t;
    defer t.deinit();

    t.begin();
    const a = try t.createAs(Space);
    const f = try t.createAs(Frame);
    t.begin(); // nested: only the outermost end is a safepoint
    try t.set(a, Space, "size", 3);
    try t.setRef(f, r.partAs(Frame, f).?.shown_in.slot(), a);
    t.end();
    try std.testing.expectEqual(@as(usize, 0), seen.n);
    t.end();
    try std.testing.expectEqual(@as(usize, 1), seen.n);
    try std.testing.expectEqual(@as(usize, 1), seen.writes);
    try std.testing.expectEqual(@as(usize, 2), seen.created);
    try std.testing.expectEqual(@as(u32, 3), r.partAs(Space, a).?.size);
    // The index followed the reference set inside.
    try std.testing.expectEqual(@as(usize, 1), u.usersOf(a).len);

    t.begin();
    try t.destroy(f);
    try t.destroy(a);
    t.end();
    try std.testing.expect(!u.isUsed(a));
}

test "transactions: follow-up jobs run after, each in its own; one that never settles is stopped" {
    const al = std.testing.allocator;
    const S = model.Static(.{Space});
    var r: Registry = .{};
    defer r.deinit(al);
    try S.register(&r);
    r.structure_guard = true;
    var t: Txns = .{ .r = &r, .al = al, .rules = &.{ .max_repeats = 3 } };
    defer t.deinit();

    const Ctx = struct {
        obj: Obj,
        runs: usize = 0,
        causes: [8]u64 = @splat(0),
        fn run(p: ?*anyopaque, tx: *Txns) anyerror!void {
            const c: *@This() = @ptrCast(@alignCast(p.?));
            std.debug.assert(tx.isOpen());
            c.causes[c.runs] = tx.cause;
            c.runs += 1;
            try tx.set(c.obj, Space, "size", tx.r.partAs(Space, c.obj).?.size + 1);
            try tx.dispatch(.{ .ctx = c, .run = run }); // asks again: a chain
        }
    };
    t.begin();
    const a = try t.createAs(Space);
    t.end();
    var c: Ctx = .{ .obj = a };
    t.begin();
    try t.dispatch(.{ .ctx = &c, .run = Ctx.run });
    try std.testing.expectEqual(@as(usize, 0), c.runs); // not before the end
    const first = t.current();
    t.end();
    try std.testing.expectEqual(@as(usize, 3), c.runs);
    try std.testing.expectEqual(@as(usize, 1), t.stopped);
    try std.testing.expectEqual(Loop.Kind.not_settling, t.loops.items[0].kind);
    try std.testing.expectEqual(first, c.causes[0]);
    try std.testing.expectEqual(first + 1, c.causes[1]);
    try std.testing.expectEqual(@as(u32, 3), r.partAs(Space, a).?.size);
    t.begin();
    try t.destroy(a);
    t.end();
}

test "transactions: a follow-up loop going round is caught when it repeats a state" {
    const al = std.testing.allocator;
    const S = model.Static(.{Space});
    var r: Registry = .{};
    defer r.deinit(al);
    try S.register(&r);
    r.structure_guard = true;
    var t: Txns = .{ .r = &r, .al = al };
    defer t.deinit();

    // Two rules fighting: odd sizes go up, even ones go down (1, 2, 1, …).
    const Ctx = struct {
        obj: Obj,
        runs: usize = 0,
        fn run(p: ?*anyopaque, tx: *Txns) anyerror!void {
            const c: *@This() = @ptrCast(@alignCast(p.?));
            c.runs += 1;
            const s = tx.r.partAs(Space, c.obj).?.size;
            try tx.set(c.obj, Space, "size", if (s % 2 == 1) s + 1 else s - 1);
            try tx.dispatch(.{ .ctx = c, .run = run, .origin = 7 });
        }
    };
    t.begin();
    const a = try t.createAs(Space);
    try t.set(a, Space, "size", 1);
    var c: Ctx = .{ .obj = a };
    try t.dispatch(.{ .ctx = &c, .run = Ctx.run, .origin = 7 });
    t.end();
    try std.testing.expectEqual(@as(usize, 1), t.loops.items.len);
    try std.testing.expectEqual(Loop.Kind.repeats, t.loops.items[0].kind);
    try std.testing.expectEqual(@as(usize, 7), t.loops.items[0].origin);
    try std.testing.expectEqual(@as(usize, 3), c.runs); // 2, 1, then 2 again: caught
    try std.testing.expectEqual(@as(usize, 0), t.queue.items.len);
    t.begin();
    try t.destroy(a);
    t.end();
}

test "transactions: an object taken out comes back where it was, and a log cut back is not heard of" {
    const al = std.testing.allocator;
    const S = model.Static(.{Frame});
    var r: Registry = .{};
    defer r.deinit(al);
    try S.register(&r);
    r.structure_guard = true;
    var u: uses_mod.Uses = .{};
    defer u.deinit(al);
    const Heard = struct {
        t: Txns,
        writes: usize = 0,
        created: usize = 0,
        destroyed: usize = 0,
        fn end(tx: *Txns, rec: *const Record) anyerror!void {
            const s: *@This() = @alignCast(@fieldParentPtr("t", tx));
            s.writes = rec.writes.len;
            s.created = 0;
            s.destroyed = 0;
            for (rec.changes) |c| switch (c) {
                .created => s.created += 1,
                .destroyed => s.destroyed += 1,
                else => {},
            };
        }
    };
    var heard: Heard = .{ .t = .{ .r = &r, .al = al, .uses = &u, .rules = &.{ .hooks = &.{.{ .end = Heard.end }} } } };
    const t = &heard.t;
    defer t.deinit();

    t.begin();
    const a = try t.createAs(Space);
    const f = try t.createAs(Frame);
    try t.set(a, Space, "size", 3);
    try t.setRef(f, r.partAs(Frame, f).?.shown_in.slot(), a);
    t.end();

    // Out: the hooks hear it destroyed, what it held no longer counts, and
    // what it was is kept.
    t.begin();
    try t.takeOut(f);
    t.end();
    try std.testing.expectEqual(@as(usize, 1), heard.destroyed);
    try std.testing.expect(!u.isUsed(a));
    t.begin();
    try t.putBack(f);
    t.end();
    try std.testing.expectEqual(@as(usize, 1), heard.created);
    try std.testing.expectEqual(@as(usize, 1), u.usersOf(a).len);
    try std.testing.expect(r.partAs(Frame, f).?.shown_in.obj().?.eql(a));

    // Cut back: only what came before the mark is heard of; the object made
    // since is freed, and the one taken out since is not out.
    t.begin();
    try t.set(a, Space, "size", 4);
    const m = t.mark();
    try t.set(a, Space, "size", 5);
    _ = try t.createAs(Space);
    try t.takeOut(f);
    r.partAs(Space, a).?.size = 4;
    t.cutBack(m);
    t.end();
    try std.testing.expectEqual(@as(usize, 1), heard.writes);
    try std.testing.expectEqual(@as(usize, 0), heard.created);
    try std.testing.expectEqual(@as(usize, 0), heard.destroyed);
    try std.testing.expectEqual(@as(usize, 1), u.usersOf(a).len);

    // Freed on request, or with the rest (the test's allocator checks).
    t.begin();
    try t.takeOut(f);
    t.end();
    t.free(&.{f});
    t.begin();
    try t.takeOut(a);
    t.end();
}

test "transactions: what uses an object is known before the end, and as it was after a cut" {
    const al = std.testing.allocator;
    const S = model.Static(.{Frame});
    var r: Registry = .{};
    defer r.deinit(al);
    try S.register(&r);
    var u: uses_mod.Uses = .{};
    defer u.deinit(al);
    var t: Txns = .{ .r = &r, .al = al, .uses = &u };
    defer t.deinit();
    t.begin();
    const a = try t.createAs(Space);
    const b = try t.createAs(Space);
    const f = try t.createAs(Frame);
    const slot = r.partAs(Frame, f).?.shown_in.slot();
    try t.setRef(f, slot, a);
    try std.testing.expectEqual(@as(usize, 1), t.usersOf(a).len);
    try t.setRef(f, slot, b);
    try std.testing.expectEqual(@as(usize, 0), t.usersOf(a).len);
    try std.testing.expectEqual(@as(usize, 1), t.usersOf(b).len);
    t.end();

    t.begin();
    const m = t.mark();
    try t.setRef(f, slot, a);
    const g = try t.createAs(Frame);
    try t.setRef(g, r.partAs(Frame, g).?.shown_in.slot(), a);
    try std.testing.expectEqual(@as(usize, 2), t.usersOf(a).len);
    try t.takeOut(f);
    try std.testing.expectEqual(@as(usize, 1), t.usersOf(a).len);
    slot.set(b);
    t.cutBack(m);
    try std.testing.expectEqual(@as(usize, 0), t.usersOf(a).len);
    try std.testing.expectEqual(@as(usize, 1), t.usersOf(b).len);
    try std.testing.expectEqual(@as(usize, 0), try u.check(&r, al, &.{ a, b, f }));
    try t.setRef(f, slot, null);
    try t.destroy(f);
    try t.destroy(a);
    try t.destroy(b);
    t.end();
}
