// SPDX-License-Identifier: MIT
// Copyright (c) 2026 the Graven authors. MIT-licensed, as Zig's runtime is (Mnemopyx, 2026-12-19): see LICENSE.

//! What a receiver of events has still to come to (Mnemopyx, 2027-01-02:
//! "The user event system pushes into the proper queues and never blocks. If
//! a subscriber can't keep up, we assign blame."). A handler
//! (`React.handler`) is called at once; one with slower work puts a copy of
//! the event in a queue, and comes to it in its own time.
//!
//! Times are nanoseconds, of whatever clock the caller keeps to, as in
//! `links.zig`. One thread's.

const std = @import("std");
const Counts = @import("links.zig").Counts;

pub const Options = struct {
    /// How many wait at the most.
    room: u16 = 32,
    /// Places besides, for what must not be missed (`How.must`).
    spare: u16 = 0,
};

/// A queue of `T`s that never holds up who puts them in, and is never more
/// than `room` long: when it is full, nothing more goes in until it was
/// emptied, as half of what came is something else. How many were missed is
/// told with the next.
pub fn Queue(comptime T: type, comptime options: Options) type {
    return struct {
        const Self = @This();

        ring: [options.room + options.spare]Item = undefined,
        first: u16 = 0,
        len: u16 = 0,
        /// It was full, and has not been emptied since.
        behind: bool = false,
        /// Missed since the last that went in.
        missed: u32 = 0,
        /// The receiver is at work on one, since then.
        busy_since: ?i64 = null,
        /// Since the queue was last empty: `changes` came, `merged` of them
        /// into one that waited; `through` were taken, and the receiver had
        /// them for `receiving`.
        counts: Counts = .{},

        pub const Item = struct {
            value: T,
            /// How many before it there was no room for.
            missed: u32 = 0,
            since: i64,
        };

        pub const How = struct {
            now: i64,
            /// Makes one of the last that waits and this, which then takes
            /// no room; false: they stay two.
            merge: ?*const fn (last: *T, new: *const T) bool = null,
            /// It may take a place in `spare`.
            must: bool = false,
        };

        pub const Put = enum {
            kept,
            merged,
            /// No room: the first missed.
            full,
            /// Missed too, as the queue was not emptied since.
            missed,
        };

        pub fn put(q: *Self, value: T, how: How) Put {
            if (q.len == 0) {
                q.behind = false;
                q.counts = .{ .since = how.now };
            }
            q.counts.span = how.now - q.counts.since;
            q.counts.changes += 1;
            if (q.len > 0 and !q.behind) if (how.merge) |merge| if (merge(&q.at(q.len - 1).value, &value)) {
                q.counts.merged += 1;
                return .merged;
            };
            const most = if (how.must) q.ring.len else options.room;
            if ((q.behind and !how.must) or q.len >= most) {
                q.missed += 1;
                defer q.behind = true;
                return if (q.behind) .missed else .full;
            }
            q.at(q.len).* = .{ .value = value, .missed = q.missed, .since = how.now };
            q.missed = 0;
            q.len += 1;
            return .kept;
        }

        /// The next, if any. The one before is done with.
        pub fn take(q: *Self, now: i64) ?Item {
            q.done(now);
            if (q.len == 0) return null;
            const x = q.at(0).*;
            q.first = @intCast((q.first + 1) % q.ring.len);
            q.len -= 1;
            q.counts.held.add(now - x.since);
            q.busy_since = now;
            return x;
        }

        /// What was taken last is done with.
        pub fn done(q: *Self, now: i64) void {
            const from = q.busy_since orelse return;
            q.busy_since = null;
            q.counts.through += 1;
            q.counts.receiving.add(now - from);
        }

        pub fn peek(q: *Self) ?*const Item {
            return if (q.len == 0) null else q.at(0);
        }

        fn at(q: *Self, i: usize) *Item {
            return &q.ring[(q.first + i) % q.ring.len];
        }
    };
}

fn sum(last: *u32, new: *const u32) bool {
    if (new.* >= 100) return false;
    last.* += new.*;
    return true;
}

test "queue: never longer than its room, and what was missed is told" {
    const t = std.testing;
    var q: Queue(u32, .{ .room = 3, .spare = 1 }) = .{};
    for (1..4) |i| try t.expectEqual(.kept, q.put(@intCast(i), .{ .now = 0 }));
    try t.expectEqual(.full, q.put(4, .{ .now = 1 }));
    try t.expectEqual(1, q.take(2).?.value);
    // Room again, but it has not been emptied.
    try t.expectEqual(.missed, q.put(5, .{ .now = 2 }));
    try t.expectEqual(.kept, q.put(6, .{ .now = 2, .must = true }));
    const want = [_][2]u32{ .{ 2, 0 }, .{ 3, 0 }, .{ 6, 2 } };
    for (want) |w| {
        const x = q.take(12).?;
        try t.expectEqual(w, .{ x.value, x.missed });
    }
    try t.expectEqual(null, q.take(20));
    // Taken four, had from 2 to 12 and from 12 to 20; waited 2, 12, 12, 10.
    try t.expectEqual(4, q.counts.through);
    try t.expectEqual(18, q.counts.receiving.total);
    try t.expectEqual(36, q.counts.held.total);
    try t.expectEqual(6, q.counts.changes);
    // Emptied: a new beginning.
    try t.expectEqual(.kept, q.put(7, .{ .now = 30 }));
    try t.expectEqual(.merged, q.put(8, .{ .now = 31, .merge = sum }));
    try t.expectEqual(.kept, q.put(100, .{ .now = 32, .merge = sum }));
    try t.expectEqual(15, q.take(33).?.value);
    try t.expectEqual(3, q.counts.changes);
    try t.expectEqual(1, q.counts.merged);
}
