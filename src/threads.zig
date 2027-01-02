// SPDX-License-Identifier: MIT
// Copyright (c) 2026 the Graven authors. MIT-licensed, as Zig's runtime is (Mnemopyx, 2026-12-19): see LICENSE.

//! Where work runs that need not run on the thread asking for it
//! (Mnemopyx, 2027-01-02: "an interface: take and release"). The host says
//! which threads there are, and may lend its own; the reactive layer takes
//! one for each deferred step and for each further share of a propagation.

const std = @import("std");

/// Work for a thread that is taken. It is run once.
pub const Work = struct {
    kind: Kind,
    run: *const fn (data: *anyopaque) void,
    data: *anyopaque,

    pub const Kind = enum {
        /// A deferred step's computation, which may be long. An update does
        /// not wait for it, so a host may accept it now and run it later.
        deferred,
        /// A share of a propagation: short, and the thread that asked waits
        /// for it. A host with no thread free at once says null.
        propagation,
    };
};

/// A thread taken, as the host knows it.
pub const Taken = opaque {};

pub const Threads = struct {
    ctx: ?*anyopaque = null,
    /// Takes a thread and has it run `work`. Null: there is none, and the
    /// caller runs the work itself. Called on the thread that owns the
    /// context and, for deferred steps, on those taken for a propagation,
    /// perhaps at once.
    take: *const fn (ctx: ?*anyopaque, work: Work) ?*Taken,
    /// Gives it back, once for each `take` that gave one, on the thread
    /// that owns the context. Returns when its work is done.
    release: *const fn (ctx: ?*anyopaque, thread: *Taken) void,

    /// No threads: all work runs on the thread asking for it.
    pub const none: Threads = .{ .take = takeNone, .release = releaseNone };

    /// A new thread for each, ended when it is released. Where there can be
    /// no threads (a page), `none`.
    pub const started: Threads = if (@import("builtin").single_threaded) none else .{ .take = Started.take, .release = Started.release };

    fn takeNone(_: ?*anyopaque, _: Work) ?*Taken {
        return null;
    }
    fn releaseNone(_: ?*anyopaque, _: *Taken) void {
        unreachable;
    }
};

const Started = struct {
    thread: std.Thread,

    const al = std.heap.smp_allocator;

    fn take(_: ?*anyopaque, work: Work) ?*Taken {
        const s = al.create(Started) catch return null;
        s.thread = std.Thread.spawn(.{}, main, .{work}) catch {
            al.destroy(s);
            return null;
        };
        return @ptrCast(s);
    }

    fn main(work: Work) void {
        work.run(work.data);
    }

    fn release(_: ?*anyopaque, thread: *Taken) void {
        const s: *Started = @ptrCast(@alignCast(thread));
        s.thread.join();
        al.destroy(s);
    }
};

test "threads: none gives none, and a started one has done its work when released" {
    var n: u32 = 0;
    const add: Work = .{ .kind = .deferred, .data = &n, .run = struct {
        fn run(data: *anyopaque) void {
            const x: *u32 = @ptrCast(@alignCast(data));
            x.* += 1;
        }
    }.run };
    try std.testing.expectEqual(null, Threads.none.take(null, add));
    try std.testing.expectEqual(0, n);
    if (@import("builtin").single_threaded) return;
    const s: Threads = .started;
    s.release(s.ctx, s.take(s.ctx, add) orelse return error.NoThread);
    try std.testing.expectEqual(1, n);
}
