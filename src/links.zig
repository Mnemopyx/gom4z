// SPDX-License-Identifier: MIT
// Copyright (c) 2026 the Graven authors. MIT-licensed, as Zig's runtime is (Mnemopyx, 2026-12-19): see LICENSE.

//! Signals from one scope to another (Mnemopyx, 2026-12-26: "configurable
//! signal filters between scopes in the react system"). A scope is a set of
//! objects with a `Context` of its own: a document, or a copy of it being
//! tried. Design: docs/design.md, "Links between scopes".
//!
//! - **Link.** What a receiver hears another scope through: it holds what
//!   changed, merges it, asks its filter whether it may go, and counts. The
//!   same for every filter.
//! - **Filter.** Says *when*, nothing else: a class with settings and one
//!   function, `answer(Ask) Answer`. It keeps nothing, so another may take
//!   its place at any time, and it can only delay: not drop a change, let
//!   part of one through, or alter it.
//! - **What is kept while waiting** is the receiver's to say, in code:
//!   `Newest`, the set of what changed (a view reads the newest of each), or
//!   `Every(Edit)`, each edit made, in order ("each individual edit should
//!   not be dropped").
//!
//! What is let through at once is one update, for the receiver to take in
//! as one transaction however many changes there were.
//!
//! A new filter is a class with the interface `Filter`, here (with a line
//! in `kinds`) or anywhere, an extension's among them; the tests below
//! run on all of them.
//!
//! Times are nanoseconds, of whatever clock the caller keeps to. No thread,
//! no clock and no timer here: the caller polls, once a frame say, and when
//! `Link.wake` says.

const std = @import("std");
const Allocator = std.mem.Allocator;
const model = @import("model.zig");
const fns = @import("fns.zig");
const Registry = model.Registry;
const Obj = model.Obj;
const Id = @import("identity.zig").Id;
const ms = std.time.ns_per_ms;

/// What a filter is told. (More may be told later, each with a default.)
pub const Ask = struct {
    now: i64,
    /// Whether all that waits is recorded, rather than some of it only
    /// being tried.
    recorded: bool,
    /// How many signals wait, and when the first and the last came.
    signals: u32,
    first_at: i64,
    last_at: i64,
    /// What changed.
    changed: []const Id,
    /// When something was last let through.
    passed_at: ?i64 = null,
    receiver: Receiver = .{},
};

/// How the receiver stands.
pub const Receiver = struct {
    /// Whether anyone sees it.
    shown: bool = true,
    /// Whether it is still at work on the last update.
    busy: bool = false,
    /// How long the last update took it.
    cost: i64 = 0,
    /// What it draws from; empty where that is not known.
    reads: []const Id = &.{},
};

/// What a filter may say. A time is when to ask again; it is also asked
/// when more comes and whenever the link is polled.
pub const Answer = union(enum) {
    /// All that waits may go.
    pass,
    /// Not yet; but the end of what was under way (`Link.finish`) goes at
    /// once.
    hold: ?i64,
    /// Not yet, ends too: they wait to go as one.
    batch: ?i64,
};

pub const Filter = struct {
    pub const _interface = .{};
    pub const answer = fn (Obj, *const Ask) anyerror!Answer;
};

/// Optional: figures of a filter's own, worked out from what the link
/// counted (Mnemopyx, 2026-12-26: "a look at propagation rates and
/// bottlenecks").
pub const Statistics = struct {
    pub const _interface = .{};
    pub const figures = fn (Obj, *const Counts, *Figures) anyerror!void;
};

/// What a link counts, whatever its filter.
pub const Counts = struct {
    /// When the counting began, and for how long it has gone on.
    since: i64 = 0,
    span: i64 = 0,
    signals: u64 = 0,
    /// Changes that came in. Each then joined one waiting (`merged`), was
    /// let through, went with a trial given up before it was heard of
    /// (`unheard`), or waits.
    changes: u64 = 0,
    merged: u64 = 0,
    through: u64 = 0,
    unheard: u64 = 0,
    updates: u64 = 0,
    holds: u64 = 0,
    /// Let through against the filter's word: at the end of something under
    /// way, at the limit, or because the filter failed.
    ends: u64 = 0,
    limits: u64 = 0,
    errors: u64 = 0,
    /// From the first signal that waited until it was let through.
    held: Time = .{},
    /// From then until the receiver was up to date (`Link.done`).
    receiving: Time = .{},

    pub const Time = struct {
        n: u64 = 0,
        total: i64 = 0,
        longest: i64 = 0,

        pub fn add(t: *Time, x: i64) void {
            t.n += 1;
            t.total += x;
            t.longest = @max(t.longest, x);
        }

        pub fn average(t: Time) i64 {
            return if (t.n == 0) 0 else @divTrunc(t.total, @as(i64, @intCast(t.n)));
        }
    };

    /// `n` things as so many a second.
    pub fn rate(c: *const Counts, n: u64) f64 {
        if (c.span <= 0) return 0;
        return @as(f64, @floatFromInt(n)) * std.time.ns_per_s / @as(f64, @floatFromInt(c.span));
    }

    /// How much of the time the receiver was at work, 0 to 1: near 1, it is
    /// what cannot keep up.
    pub fn load(c: *const Counts) f64 {
        if (c.span <= 0) return 0;
        return @as(f64, @floatFromInt(c.receiving.total)) / @as(f64, @floatFromInt(c.span));
    }
};

pub const Figure = struct { name: []const u8, value: f64, unit: []const u8 = "" };
pub const Figures = struct {
    buf: [8]Figure = undefined,
    n: usize = 0,

    /// (More than eight are not taken.)
    pub fn put(f: *Figures, x: Figure) void {
        if (f.n == f.buf.len) return;
        f.buf[f.n] = x;
        f.n += 1;
    }

    pub fn list(f: *const Figures) []const Figure {
        return f.buf[0..f.n];
    }
};

// ------------------------------------------------------------- filters

/// Everything, as it comes: at most once a poll.
pub const Live = struct {
    pub const _class = .{ .implements = .{Filter} };
    pub const title = "Live";

    pub fn answer(_: *const Live, _: *const Ask) anyerror!Answer {
        return .pass;
    }
};

/// The newest, at most every so often; the last too, after it goes quiet.
pub const AtMostEvery = struct {
    pub const _class = .{ .implements = .{ Filter, Statistics } };
    pub const title = "At most every so often";
    interval: i64 = 250 * ms,

    pub fn answer(f: *const AtMostEvery, a: *const Ask) anyerror!Answer {
        const due = (a.passed_at orelse return .pass) + f.interval;
        return if (a.now >= due) .pass else .{ .hold = due };
    }

    pub fn figures(f: *const AtMostEvery, c: *const Counts, out: *Figures) anyerror!void {
        out.put(.{ .name = "Allowed", .value = std.time.ns_per_s / @as(f64, @floatFromInt(@max(1, f.interval))), .unit = "/s" });
        out.put(.{ .name = "Let through", .value = c.rate(c.updates), .unit = "/s" });
    }
};

/// Nothing that is only being tried.
pub const OnCommit = struct {
    pub const _class = .{ .implements = .{Filter} };
    pub const title = "On commit";

    pub fn answer(_: *const OnCommit, a: *const Ask) anyerror!Answer {
        return if (a.recorded) .pass else .{ .hold = null };
    }
};

/// Commits close together go as one: once it is quiet, or after the
/// longest wait.
pub const Coalesce = struct {
    pub const _class = .{ .implements = .{ Filter, Statistics } };
    pub const title = "Coalescing";
    quiet: i64 = 50 * ms,
    longest: i64 = 250 * ms,

    pub fn answer(f: *const Coalesce, a: *const Ask) anyerror!Answer {
        const due = @min(a.last_at + f.quiet, a.first_at + f.longest);
        return if (a.now >= due) .pass else .{ .batch = due };
    }

    pub fn figures(_: *const Coalesce, c: *const Counts, out: *Figures) anyerror!void {
        if (c.updates > 0) out.put(.{ .name = "Signals in one update", .value = @as(f64, @floatFromInt(c.signals)) / @as(f64, @floatFromInt(c.updates)) });
    }
};

/// A kind of filter, to be chosen by its title.
pub const Kind = struct {
    title: []const u8,
    make: *const fn (r: *Registry, al: Allocator) model.Error!Obj,

    pub fn of(comptime C: type) Kind {
        return .{ .title = C.title, .make = struct {
            fn make(r: *Registry, al: Allocator) model.Error!Obj {
                return r.create(al, try r.class(al, C));
            }
        }.make };
    }
};

/// The kinds there are here. (A host's own list may have more.)
pub const kinds = [_]Kind{ .of(Live), .of(AtMostEvery), .of(OnCommit), .of(Coalesce) };

/// A filter in use: an object with its settings, whatever its class.
pub const Use = struct {
    filter: fns.Dyn(Filter),
    statistics: ?fns.Dyn(Statistics) = null,

    /// Null: `obj`'s class does not say it is a filter.
    pub fn of(r: *const Registry, obj: Obj) ?Use {
        return .{ .filter = fns.Dyn(Filter).of(r, obj) orelse return null, .statistics = fns.Dyn(Statistics).of(r, obj) };
    }

    fn answer(u: Use, a: *const Ask) anyerror!Answer {
        return u.filter.call(.answer, .{a});
    }

    /// The figures of its own, of `c`: none where it has none.
    pub fn figures(u: Use, c: *const Counts) Figures {
        var out: Figures = .{};
        (u.statistics orelse return out).call(.figures, .{ c, &out }) catch return .{};
        return out;
    }
};

// ---------------------------------------------------------------- links

/// A link that keeps where things stand: for a view.
pub const Newest = Link(void);

/// A link that keeps each edit made, in order: for whoever is told of
/// edits.
pub fn Every(comptime Edit: type) type {
    return Link(Edit);
}

/// The receiver's end of a scope's signals. One thread's.
fn Link(comptime Edit: type) type {
    return struct {
        const Self = @This();
        const every = Edit != void;
        const Set = std.AutoArrayHashMapUnmanaged(Id, void);

        gpa: Allocator,
        /// None: everything goes at once.
        filter: ?Use = null,
        /// The longest that what is recorded waits, whatever the filter
        /// says.
        limit: i64 = 500 * ms,
        /// `busy` and `cost` are kept by the link (`done`).
        receiver: Receiver = .{},
        counts: Counts = .{},
        /// When to poll next, where there is something to wait for.
        wake: ?i64 = null,

        waiting: Set = .empty,
        edits: std.ArrayList(Edit) = .empty,
        /// What was let through last (an `Update` lies in them).
        gone: Set = .empty,
        edits_gone: std.ArrayList(Edit) = .empty,
        /// What the receiver has heard of the trial under way.
        heard: Set = .empty,
        signals: u32 = 0,
        first_at: i64 = 0,
        last_at: i64 = 0,
        passed_at: ?i64 = null,
        /// Something is being tried.
        trying: bool = false,
        /// Since when something recorded waits.
        recorded_at: ?i64 = null,
        /// What was under way ended, and has not gone.
        ended: bool = false,
        began_at: ?i64 = null,

        /// What is let through: good until the next is.
        pub const Update = struct {
            changed: []const Id,
            /// Each edit, in order; none on a `Newest` link.
            edits: []const Edit,
            /// It is of a trial still under way.
            trial: bool,
        };

        pub fn deinit(l: *Self) void {
            l.waiting.deinit(l.gpa);
            l.edits.deinit(l.gpa);
            l.gone.deinit(l.gpa);
            l.edits_gone.deinit(l.gpa);
            l.heard.deinit(l.gpa);
        }

        /// `changed`, in what is being tried.
        pub fn trial(l: *Self, changed: []const Id, now: i64) Allocator.Error!void {
            if (every) @compileError("what is tried is no edit: a link that keeps each edit hears of what was recorded");
            l.trying = true;
            try l.came(changed, now);
        }

        /// `changed`, and recorded. What is done with, not one step of
        /// something going on, is followed by `finish(.kept)`.
        pub fn recorded(l: *Self, changed: []const Id, now: i64) Allocator.Error!void {
            if (every) @compileError("a link that keeps each edit is given it: `edit`");
            try l.came(changed, now);
            if (l.recorded_at == null) l.recorded_at = now;
        }

        /// Edit `e`, of `changed`.
        pub fn edit(l: *Self, e: Edit, changed: []const Id, now: i64) Allocator.Error!void {
            try l.edits.ensureUnusedCapacity(l.gpa, 1);
            try l.came(changed, now);
            l.edits.appendAssumeCapacity(e);
            if (l.recorded_at == null) l.recorded_at = now;
        }

        fn came(l: *Self, changed: []const Id, now: i64) Allocator.Error!void {
            const before = l.waiting.count();
            for (changed) |id| try l.waiting.put(l.gpa, id, {});
            if (l.signals == 0) l.first_at = now;
            l.last_at = now;
            l.signals += 1;
            l.counts.signals += 1;
            l.counts.changes += changed.len;
            l.counts.merged += changed.len - (l.waiting.count() - before);
        }

        /// What was under way is over: `kept`, it is recorded now;
        /// `abandoned`, all is as it was before, and what was heard of it is
        /// to be heard of again. It goes at the next poll, unless the filter
        /// batches.
        pub fn finish(l: *Self, how: enum { kept, abandoned }, now: i64) Allocator.Error!void {
            for (l.heard.keys()) |id| {
                const at = try l.waiting.getOrPut(l.gpa, id);
                if (!at.found_existing) l.counts.changes += 1;
            }
            // Of a trial never heard of there is nothing to say.
            if (how == .abandoned and l.recorded_at == null and l.trying and l.heard.count() == 0) {
                l.counts.unheard += l.waiting.count();
                l.waiting.clearRetainingCapacity();
                l.signals = 0;
                l.wake = null;
            }
            l.heard.clearRetainingCapacity();
            l.trying = false;
            if (!l.pending()) return;
            if (l.signals == 0) l.first_at = now;
            l.last_at = now;
            l.ended = true;
            if (l.recorded_at == null) l.recorded_at = now;
        }

        /// Whether something waits.
        pub fn pending(l: *const Self) bool {
            return l.signals > 0 or l.waiting.count() > 0;
        }

        /// What may go now, if anything. Asked at most once each time, so
        /// polled once a frame it lets through once a frame.
        pub fn poll(l: *Self, now: i64) Allocator.Error!?Update {
            l.wake = null;
            if (!l.pending()) return null;
            const f = l.filter orelse return try l.pass(now);
            const ask: Ask = .{
                .now = now,
                .recorded = !l.trying,
                .signals = l.signals,
                .first_at = l.first_at,
                .last_at = l.last_at,
                .changed = l.waiting.keys(),
                .passed_at = l.passed_at,
                .receiver = l.receiver,
            };
            // (One that fails holds nothing up.)
            const said: Answer = f.answer(&ask) catch blk: {
                l.counts.errors += 1;
                break :blk .pass;
            };
            const again: ?i64 = switch (said) {
                .pass => return try l.pass(now),
                .hold => |t| blk: {
                    if (l.ended) {
                        l.counts.ends += 1;
                        return try l.pass(now);
                    }
                    break :blk t;
                },
                .batch => |t| t,
            };
            const last = if (l.recorded_at) |t| t + l.limit else null;
            if (last) |t| if (now >= t) {
                l.counts.limits += 1;
                return try l.pass(now);
            };
            l.counts.holds += 1;
            l.wake = if (again) |t| @max(t, now + 1) else last;
            if (last) |t| l.wake = @min(l.wake.?, t);
            return null;
        }

        fn pass(l: *Self, now: i64) Allocator.Error!Update {
            if (l.trying) for (l.waiting.keys()) |id| try l.heard.put(l.gpa, id, {});
            l.counts.updates += 1;
            l.counts.through += l.waiting.count();
            l.counts.held.add(now - l.first_at);
            l.passed_at = now;
            if (l.began_at == null) l.began_at = now;
            l.receiver.busy = true;
            l.signals = 0;
            l.recorded_at = null;
            l.ended = false;
            std.mem.swap(Set, &l.waiting, &l.gone);
            l.waiting.clearRetainingCapacity();
            std.mem.swap(std.ArrayList(Edit), &l.edits, &l.edits_gone);
            l.edits.clearRetainingCapacity();
            return .{ .changed = l.gone.keys(), .edits = l.edits_gone.items, .trial = l.trying };
        }

        /// The receiver is up to date with what was last let through.
        pub fn done(l: *Self, now: i64) void {
            const t = l.began_at orelse return;
            l.receiver.busy = false;
            l.receiver.cost = now - t;
            l.counts.receiving.add(now - t);
            l.began_at = null;
        }

        /// What has been counted, up to `now`.
        pub fn counted(l: *const Self, now: i64) Counts {
            var c = l.counts;
            c.span = now - c.since;
            return c;
        }

        /// Counted anew from `now`.
        pub fn recount(l: *Self, now: i64) void {
            l.counts = .{ .since = now, .changes = l.waiting.count() };
        }

        /// Nothing waits and nothing was heard: another document.
        pub fn forget(l: *Self) void {
            l.waiting.clearRetainingCapacity();
            l.edits.clearRetainingCapacity();
            l.heard.clearRetainingCapacity();
            l.signals = 0;
            l.passed_at = null;
            l.trying = false;
            l.recorded_at = null;
            l.ended = false;
            l.began_at = null;
            l.receiver.busy = false;
            l.wake = null;
        }
    };
}

// --------------------------------------------------------------- tests

/// Filters no one should write, and one that looks at the receiver: what a
/// link must stand.
const Never = struct {
    pub const _class = .{ .implements = .{Filter} };
    pub const title = "Never";
    pub fn answer(_: *const Never, _: *const Ask) anyerror!Answer {
        return .{ .hold = null };
    }
};
const Hoard = struct {
    pub const _class = .{ .implements = .{Filter} };
    pub const title = "Batches for ever";
    pub fn answer(_: *const Hoard, _: *const Ask) anyerror!Answer {
        return .{ .batch = null };
    }
};
const Broken = struct {
    pub const _class = .{ .implements = .{Filter} };
    pub const title = "Fails, and asks to be asked in the past";
    pub fn answer(_: *const Broken, a: *const Ask) anyerror!Answer {
        return if (a.signals % 7 == 3) error.Broken else .{ .hold = 0 };
    }
};
const Concerned = struct {
    pub const _class = .{ .implements = .{Filter} };
    pub const title = "What concerns it";
    pub fn answer(_: *const Concerned, a: *const Ask) anyerror!Answer {
        if (!a.receiver.shown) return .{ .hold = null };
        for (a.changed) |c| if (std.mem.indexOfScalar(Id, a.receiver.reads, c) != null) return .pass;
        return .{ .hold = null };
    }
};
const tried = kinds ++ [_]Kind{ .of(Never), .of(Hoard), .of(Broken), .of(Concerned) };

fn idOf(n: usize) Id {
    return @fromBackingInt(@intCast(n + 1));
}

test "links: whatever the filter, a receiver is level with what is recorded within the limit" {
    const al = std.testing.allocator;
    var r: Registry = .{};
    defer r.deinit(al);
    for (&tried) |*k| {
        const o = try k.make(&r, al);
        defer r.destroy(al, o);
        const batches = std.mem.eql(u8, k.title, Coalesce.title) or std.mem.eql(u8, k.title, Hoard.title);
        for (0..60) |seed| {
            var prng: std.Random.DefaultPrng = .init(seed);
            const rnd = prng.random();
            var l: Newest = .{ .gpa = al, .filter = .of(&r, o), .receiver = .{ .reads = &.{ idOf(0), idOf(1) } } };
            defer l.deinit();
            // The versions of eight objects: recorded, being tried, and as
            // the receiver has them.
            var real: [8]u32 = @splat(0);
            var trial: [8]u32 = @splat(0);
            var seen: [8]u32 = @splat(0);
            var next: u32 = 1;
            var trying = false;
            var heard = false;
            var owed_since: ?i64 = null;
            var now: i64 = 0;
            for (0..400) |_| {
                now += 16 * ms;
                l.receiver.shown = rnd.uintLessThan(u8, 5) != 0;
                if (rnd.uintLessThan(u8, 4) != 0) l.done(now);
                const at = rnd.uintLessThan(usize, 8);
                var ended: ?bool = null;
                switch (rnd.uintLessThan(u8, 12)) {
                    0...5 => if (trying) {
                        trial[at] = next;
                        next += 1;
                        try l.trial(&.{idOf(at)}, now);
                    } else if (rnd.boolean()) {
                        trying = true;
                        heard = false;
                        trial = real;
                    },
                    6 => if (!trying) {
                        real[at] = next;
                        next += 1;
                        try l.recorded(&.{idOf(at)}, now);
                        owed_since = owed_since orelse now;
                    },
                    7 => if (trying) {
                        const keep = rnd.boolean();
                        if (keep) real = trial;
                        try l.finish(if (keep) .kept else .abandoned, now);
                        trying = false;
                        ended = keep;
                        if (l.pending()) owed_since = owed_since orelse now;
                    },
                    else => {},
                }
                const owed = owed_since != null;
                const passed = try l.poll(now);
                if (passed) |u| {
                    // (A trial is one from its first change.)
                    try std.testing.expect(trying or !u.trial);
                    for (u.changed) |id| {
                        const i: usize = @intCast(@backingInt(id) - 1);
                        seen[i] = if (trying) trial[i] else real[i];
                    }
                    owed_since = null;
                    heard = heard or u.trial;
                } else if (l.wake) |t| try std.testing.expect(t > now);
                if (!trying and !l.pending()) try std.testing.expectEqual(real, seen);
                if (ended) |keep| {
                    // The end of a trial goes at once, but for a batch; one
                    // given up that was never heard of says nothing.
                    if (!batches) try std.testing.expectEqual(real, seen);
                    if (!keep and !heard and !owed) try std.testing.expect(passed == null);
                }
                if (owed_since) |t| {
                    try std.testing.expect(now - t < l.limit);
                    try std.testing.expect(l.wake.? <= t + l.limit);
                }
                const c = &l.counts;
                try std.testing.expectEqual(c.changes, c.merged + c.through + c.unheard + l.waiting.count());
            }
        }
    }
}

test "links: each edit goes through once, in order, whatever the filter" {
    const al = std.testing.allocator;
    var r: Registry = .{};
    defer r.deinit(al);
    for (&tried) |*k| {
        const o = try k.make(&r, al);
        defer r.destroy(al, o);
        for (0..40) |seed| {
            var prng: std.Random.DefaultPrng = .init(seed);
            const rnd = prng.random();
            var l: Every(u32) = .{ .gpa = al, .filter = .of(&r, o) };
            defer l.deinit();
            var made: u32 = 0;
            var got: u32 = 0;
            var now: i64 = 0;
            for (0..300) |frame| {
                now += 16 * ms;
                // Several a frame, often of the same object; then quiet.
                if (frame < 260) for (0..rnd.uintLessThan(u8, 5)) |_| {
                    try l.edit(made, &.{idOf(rnd.uintLessThan(usize, 3))}, now);
                    if (rnd.boolean()) try l.finish(.kept, now);
                    made += 1;
                };
                if (try l.poll(now)) |u| for (u.edits) |e| {
                    try std.testing.expectEqual(got, e);
                    got += 1;
                };
            }
            try std.testing.expectEqual(made, got);
        }
    }
}

test "links: commits close together go as one, and only where the filter batches" {
    const al = std.testing.allocator;
    var r: Registry = .{};
    defer r.deinit(al);
    const want = [kinds.len]u64{ 60, 60, 60, 4 };
    for (&kinds, want) |*k, updates| {
        const o = try k.make(&r, al);
        defer r.destroy(al, o);
        var l: Newest = .{ .gpa = al, .filter = .of(&r, o) };
        defer l.deinit();
        for (0..120) |frame| {
            const now: i64 = @intCast(frame * std.time.ns_per_s / 60);
            if (frame < 60) {
                try l.recorded(&.{idOf(frame % 5)}, now);
                try l.finish(.kept, now);
            }
            _ = try l.poll(now);
        }
        try std.testing.expectEqual(updates, l.counts.updates);
        try std.testing.expect(!l.pending());
    }
}

test "links: what is counted, and a filter's own figures" {
    const al = std.testing.allocator;
    var r: Registry = .{};
    defer r.deinit(al);
    const k = &kinds[1];
    const o = try k.make(&r, al);
    defer r.destroy(al, o);
    var l: Newest = .{ .gpa = al, .filter = .of(&r, o) };
    defer l.deinit();
    // A second's drag, 50 signals; the receiver takes 100 ms an update.
    for (0..50) |i| {
        const now: i64 = @intCast(i * 20 * ms);
        try l.trial(&.{idOf(0)}, now);
        if (try l.poll(now)) |_| l.done(now + 100 * ms);
    }
    try l.finish(.kept, 1000 * ms);
    try std.testing.expect((try l.poll(1000 * ms)) != null);
    l.done(1100 * ms);
    const c = l.counted(2000 * ms);
    try std.testing.expectEqual(50, c.signals);
    // 0, 260, 520 and 780 ms, and the end.
    try std.testing.expectEqual(5, c.updates);
    try std.testing.expectEqual(100 * ms, c.receiving.average());
    try std.testing.expectApproxEqAbs(0.25, c.load(), 1e-9);
    const own = l.filter.?.figures(&c);
    try std.testing.expectEqual(2, own.n);
    try std.testing.expectEqual(4, own.list()[0].value);
    try std.testing.expectEqual(2.5, own.list()[1].value);
    // One without figures of its own has none.
    const plain = try kinds[0].make(&r, al);
    defer r.destroy(al, plain);
    try std.testing.expectEqual(0, Use.of(&r, plain).?.figures(&c).n);
}
