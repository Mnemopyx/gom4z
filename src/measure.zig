// SPDX-License-Identifier: MIT
// Copyright (c) 2026 the Graven authors. MIT-licensed, as Zig's runtime is (Mnemopyx, 2026-12-19): see LICENSE.

//! What the reactive layer records of its own work (Mnemopyx, 2027-01-02:
//! "low-cost instrumentation that may be a Zig comptime decision"). The
//! program's root file chooses, as it does for `std_options`:
//!
//!     pub const gom4z_options: gom.Options = .{ .measure = .timed, .clock = now };
//!
//! What is not chosen is not compiled. `Context.takeCounts` reads it.

const std = @import("std");
const builtin = @import("builtin");
const root = @import("root");

pub const Options = struct {
    measure: Measure = .off,
    /// Nanoseconds from any beginning, never going back; called on any
    /// thread that propagates. Needed from `.timed` on: a page has no clock
    /// but what its host gives.
    clock: ?*const fn () u64 = null,
};

/// Each has what the one before has.
pub const Measure = enum {
    off,
    /// How much was run, and how it falls into independent groups.
    counts,
    /// How long each stage took.
    timed,
    /// Every node's part in the last update, one by one (`Context.trace`).
    traced,
};

/// gom4z's own tests, and those of what uses it, have everything.
pub const options: Options = if (@hasDecl(root, "gom4z_options"))
    root.gom4z_options
else if (builtin.is_test)
    .{ .measure = .traced, .clock = Ticks.now }
else
    .{};

pub const counting = @backingInt(options.measure) >= @backingInt(Measure.counts);
pub const timing = @backingInt(options.measure) >= @backingInt(Measure.timed);
pub const tracing = @backingInt(options.measure) >= @backingInt(Measure.traced);

/// Now; 0 where nothing is timed.
pub inline fn now() u64 {
    if (!timing) return 0;
    return (comptime options.clock orelse @compileError("gom4z_options: measure = .timed needs a clock"))();
}

/// A tests' clock: it goes on by one each time it is asked.
const Ticks = struct {
    var at: std.atomic.Value(u32) = .init(0);
    fn now() u64 {
        return at.fetchAdd(1, .monotonic);
    }
};

/// One update: what the end of one transaction had to do.
pub const Update = struct {
    /// Computations (derived values, steps, effects) run.
    runs: u64 = 0,
    /// Groups of computations that share nothing, so that each may have a
    /// thread, and how many are in the largest.
    groups: u32 = 0,
    largest: u32 = 0,
    /// Left by a thread to be run after the others, one at a time.
    redone: u32 = 0,
    /// Threads that took part, the calling one among them.
    threads: u32 = 1,

    // From `.timed` on, in nanoseconds.
    /// The stages, in order: changes taken in and what they reach marked;
    /// effects before; the groups worked out; what is observed brought up
    /// to date; effects after.
    marking: u64 = 0,
    before: u64 = 0,
    /// With one thread, only done to count: it is no part of the work.
    planning: u64 = 0,
    updating: u64 = 0,
    after: u64 = 0,
    /// The group that took longest: no number of threads makes `updating`
    /// shorter than that.
    slowest: u64 = 0,
    /// How long the calling thread had nothing to do but wait for others.
    waiting: u64 = 0,

    pub fn time(u: Update) u64 {
        return u.marking + u.before + u.planning + u.updating + u.after;
    }

    fn worse(u: Update, than: Update) bool {
        return if (timing) u.time() > than.time() else u.runs > than.runs;
    }
};

/// All since it was last taken.
pub const Counts = struct {
    updates: u64 = 0,
    /// Computations run, in updates and by reads.
    runs: u64 = 0,
    /// Nodes settled while idle.
    settled: u64 = 0,
    /// Fields found written outside a transaction.
    outside_writes: usize = 0,
    /// How long the updates took together.
    time: u64 = 0,
    /// Events sent, and how often one was heard.
    events: u64 = 0,
    heard: u64 = 0,
    /// How long all handlers took, and the one call that took longest: its
    /// cell (`React.cells`), to know whom to blame.
    hearing: u64 = 0,
    slowest_heard: u64 = 0,
    slowest_handler: u32 = 0,
    /// The last update, and the one that took longest (not timed: that ran
    /// most).
    last: Update = .{},
    worst: Update = .{},

    pub fn heardFor(c: *Counts, handler: u32, time: u64) void {
        if (time < c.slowest_heard) return;
        c.slowest_heard = time;
        c.slowest_handler = handler;
    }

    pub fn add(c: *Counts, u: Update) void {
        if (c.updates == 0 or u.worse(c.worst)) c.worst = u;
        c.updates += 1;
        c.time += u.time();
        c.last = u;
    }
};
