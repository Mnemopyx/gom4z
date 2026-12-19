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
//!   a chain deeper than `max_chain` is stopped and counted.
//!
//! No revert, no undo log and no action names (Mnemopyx, 2026-12-19: not
//! comfortable using revert as undo yet). Undo and named actions are the
//! application's: an application action is "begin, do the work, end".

const std = @import("std");
const Allocator = std.mem.Allocator;
const model = @import("model.zig");
const uses_mod = @import("uses.zig");
const Registry = model.Registry;
const Header = model.Header;
const TypeId = model.TypeId;

/// A field written: its object, the class whose part holds it, and where
/// in that part.
pub const Write = struct {
    obj: *Header,
    class: TypeId,
    offset: u32,
    size: u32,
};

/// A structural change.
pub const Change = union(enum) {
    created: *Header,
    destroyed: *Header,
    /// A reference slot `holder` holds was set to `new` (was `old`).
    ref: struct { holder: *Header, slot: *?*Header, old: ?*Header, new: ?*Header },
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
    /// Set by `dispatch`.
    cause: u64 = 0,
    chain: u8 = 0,
};

/// Called at each outermost `begin` and `end`.
pub const Hook = struct {
    ctx: *anyopaque,
    begin: ?*const fn (ctx: *anyopaque, t: *Txns) void = null,
    end: *const fn (ctx: *anyopaque, t: *Txns, rec: *const Record) anyerror!void,
};

pub const Txns = struct {
    r: *Registry,
    al: Allocator,
    /// The reverse index to keep at each safepoint, if any.
    uses: ?*uses_mod.Uses = null,
    /// Follow-up chains deeper than this are stopped (`stopped`).
    max_chain: u8 = 8,

    depth: u32 = 0,
    serial: u64 = 0,
    cause: u64 = 0,
    chain: u8 = 0,
    writes: std.ArrayList(Write) = .empty,
    changes: std.ArrayList(Change) = .empty,
    queue: std.ArrayList(Job) = .empty,
    hooks: std.ArrayList(Hook) = .empty,
    /// Inside `create`/`destroy` here (the registry's guard asks).
    in_call: bool = false,
    draining: bool = false,
    /// Follow-up jobs dropped for going past `max_chain`.
    stopped: usize = 0,
    /// The last error a hook or a follow-up job returned.
    last_error: ?anyerror = null,

    /// `t` must not move afterwards (the registry's guard points at it).
    pub fn attach(t: *Txns) void {
        t.r.structure_guard = .{ .ctx = t, .allows = allows };
    }

    pub fn deinit(t: *Txns) void {
        if (t.r.structure_guard) |g| if (g.ctx == @as(*const anyopaque, t)) {
            t.r.structure_guard = null;
        };
        for (t.queue.items) |j| if (j.free) |f| f(j.ctx);
        t.writes.deinit(t.al);
        t.changes.deinit(t.al);
        t.queue.deinit(t.al);
        t.hooks.deinit(t.al);
    }

    fn allows(ctx: *const anyopaque) bool {
        const t: *const Txns = @ptrCast(@alignCast(ctx));
        return t.depth > 0 and t.in_call;
    }

    pub fn addHook(t: *Txns, h: Hook) Allocator.Error!void {
        try t.hooks.append(t.al, h);
    }

    pub fn removeHook(t: *Txns, ctx: *anyopaque) void {
        var i: usize = 0;
        while (i < t.hooks.items.len) {
            if (t.hooks.items[i].ctx == ctx) _ = t.hooks.orderedRemove(i) else i += 1;
        }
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
            for (t.hooks.items) |h| if (h.begin) |f| f(h.ctx, t);
        }
        t.depth += 1;
    }

    fn requireOpen(t: *const Txns) void {
        if (t.depth == 0) @panic("gom4z: a structural change or logged write outside a transaction (Txns.begin first)");
    }

    /// A new object of class `ty`, made inside the open transaction.
    pub fn create(t: *Txns, ty: TypeId) model.Error!*Header {
        t.requireOpen();
        try t.changes.ensureUnusedCapacity(t.al, 1);
        t.in_call = true;
        defer t.in_call = false;
        const obj = try t.r.create(t.al, ty);
        t.changes.appendAssumeCapacity(.{ .created = obj });
        return obj;
    }

    /// A new `C` (a Zig class in the registry).
    pub fn createAs(t: *Txns, comptime C: type) model.Error!*Header {
        return t.create(t.r.idOf(C) orelse return error.NoSuchType);
    }

    /// `obj` destroyed: freed at the transaction's end, after the hooks
    /// (so propagation can still see it go).
    pub fn destroy(t: *Txns, obj: *Header) Allocator.Error!void {
        t.requireOpen();
        try t.changes.append(t.al, .{ .destroyed = obj });
    }

    /// A reference slot of `holder` set to `new`.
    pub fn setRef(t: *Txns, holder: *Header, slot: *?*Header, new: ?*Header) Allocator.Error!void {
        t.requireOpen();
        try t.changes.append(t.al, .{ .ref = .{ .holder = holder, .slot = slot, .old = slot.*, .new = new } });
        slot.* = new;
    }

    /// A field of class `class`'s part of `obj` was written (`offset`,
    /// `size` within the part).
    pub fn wrote(t: *Txns, obj: *Header, class: TypeId, offset: u32, size: u32) Allocator.Error!void {
        t.requireOpen();
        try t.writes.append(t.al, .{ .obj = obj, .class = class, .offset = offset, .size = size });
    }

    /// Writes field `name` of `C`'s part of `obj` and logs it.
    pub fn set(t: *Txns, obj: *Header, comptime C: type, comptime name: []const u8, value: @FieldType(C, name)) Allocator.Error!void {
        const p = t.r.partAs(C, obj) orelse @panic("gom4z: Txns.set on an object that is not a " ++ @typeName(C));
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

    fn safepoint(t: *Txns) void {
        if (t.uses) |u| {
            for (t.changes.items) |c| switch (c) {
                .created => |o| u.update(t.r, t.al, o) catch |e| {
                    t.last_error = e;
                },
                .ref => |rc| u.update(t.r, t.al, rc.holder) catch |e| {
                    t.last_error = e;
                },
                .destroyed => |o| u.remove(o),
            };
        }
        const rec: Record = .{ .serial = t.serial, .cause = t.cause, .writes = t.writes.items, .changes = t.changes.items };
        for (t.hooks.items) |h| h.end(h.ctx, t, &rec) catch |e| {
            t.last_error = e;
        };
        t.depth += 1;
        t.in_call = true;
        for (t.changes.items) |c| switch (c) {
            .destroyed => |o| {
                if (t.uses) |u| u.forget(t.al, o);
                t.r.destroy(t.al, o);
            },
            else => {},
        };
        t.in_call = false;
        t.depth -= 1;
        t.writes.clearRetainingCapacity();
        t.changes.clearRetainingCapacity();
    }

    fn drain(t: *Txns) void {
        t.draining = true;
        defer t.draining = false;
        while (t.queue.items.len > 0) {
            const j = t.queue.orderedRemove(0);
            defer if (j.free) |f| f(j.ctx);
            if (j.chain > t.max_chain) {
                t.stopped += 1;
                continue;
            }
            t.cause = j.cause;
            t.chain = j.chain;
            t.begin();
            j.run(j.ctx, t) catch |e| {
                t.last_error = e;
            };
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
    try S.register(&r, al);
    var u: uses_mod.Uses = .{};
    defer u.deinit(al);
    var t: Txns = .{ .r = &r, .al = al, .uses = &u };
    t.attach();
    defer t.deinit();

    const Seen = struct {
        n: usize = 0,
        writes: usize = 0,
        created: usize = 0,
        fn end(ctx: *anyopaque, _: *Txns, rec: *const Record) anyerror!void {
            const s: *@This() = @ptrCast(@alignCast(ctx));
            s.n += 1;
            s.writes += rec.writes.len;
            for (rec.changes) |c| if (c == .created) {
                s.created += 1;
            };
        }
    };
    var seen: Seen = .{};
    try t.addHook(.{ .ctx = &seen, .end = Seen.end });

    t.begin();
    const a = try t.createAs(Space);
    const f = try t.createAs(Frame);
    t.begin(); // nested: only the outermost end is a safepoint
    try t.set(a, Space, "size", 3);
    try t.setRef(f, &r.partAs(Frame, f).?.shown_in.obj, a);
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

test "transactions: follow-up jobs run after, each in its own, chains stopped" {
    const al = std.testing.allocator;
    const S = model.Static(.{Space});
    var r: Registry = .{};
    defer r.deinit(al);
    try S.register(&r, al);
    var t: Txns = .{ .r = &r, .al = al, .max_chain = 3 };
    t.attach();
    defer t.deinit();

    const Ctx = struct {
        obj: *Header,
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
    try std.testing.expectEqual(first, c.causes[0]);
    try std.testing.expectEqual(first + 1, c.causes[1]);
    try std.testing.expectEqual(@as(u32, 3), r.partAs(Space, a).?.size);
    t.begin();
    try t.destroy(a);
    t.end();
}
