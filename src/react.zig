// SPDX-License-Identifier: MIT
// Copyright (c) 2026 the Graven authors. MIT-licensed, as Zig's runtime is (Mnemopyx, 2026-12-19): see LICENSE.

//! The reactive layer (Mnemopyx, 2026-12-19): optional, over the base model
//! and the transaction layer (`txn.zig`). Design: docs/design.md,
//! "Reactivity: an optional layer".
//!
//! - **Direction.** References point *upstream*, toward the `$state` fields
//!   a value depends on; changes propagate *downstream*, toward the
//!   subscribers interested in them.
//! - **Tags.** A class opts in with `pub const _react = .{ .state = .{ "a" },
//!   .derived = .{ .total = totalOf }, .cutoff = .{ .total = near } };`.
//!   A `$state` field is a plain field of the class's part; a derived value
//!   is a pure function of the object (`fn (*Ctx, *C) T`, may fail), its
//!   result memoized in this layer's side table, never in the object.
//! - **Steps.** `step(.{ .name, .on = C, .reads, .via, .writes, .run })`: a
//!   Zig function run when state it reads changes, which writes `$state`
//!   of its own object; its writes propagate on. One step per written
//!   field; a step never reads its own writes; cycles between steps'
//!   classes are refused at registration, loops between objects are found
//!   at run time and flagged (`error.Cycle`).
//! - **Parameters.** `.param = .{ .reach = .{ .min = 20, .max = 120 } }`
//!   in the tag: a `$state` field meant to be set from outside (a command
//!   line, a property sheet), with limits `set` keeps to
//!   (`error.OutOfRange`). `params` lists a class's.
//! - **Run-time classes** (`Registry.define`: an extension's, a
//!   script's) give the same as data: `registerClass`, `addStep`, their
//!   functions a `Call`. Fields are then read and written by name with
//!   their types from the type table (`read`, `write`, on `Ctx` too).
//! - **Events.** `handler(.{ .name, .on = C, .event = E, .hears, .run })`:
//!   a Zig function called once for each event `E` sent (`Context.send`,
//!   `sendTo`), which may write state. `.hears` names a `$state` or derived
//!   `bool`: what an object listens to follows from its state.
//! - **Sources.** `source(.{ .name, .on = C, .of, .start })`: what keeps a
//!   field up to date from outside (a timer, a socket), at work only while
//!   somebody observes it.
//! - **Push-pull.** At a transaction's end, writes mark what is downstream
//!   dirty; only what an active subscriber observes is recomputed then
//!   (`subscribe`). Everything else stays dirty until read (`get`), and a
//!   recomputed value equal to the old one (the cutoff) stops the spread.
//! - **Debugging.** `check_writes` (on in debug builds) reports a `$state`
//!   field changed with no write logged, by name, at the next safepoint
//!   (`error.WrittenOutsideTransaction`; `setQuiet` for one meant so).
//!   `poison_dirty` (opt-in) fills step outputs left dirty with 0xaa and
//!   marks them undefined for Valgrind until pulled, so a plain field read
//!   of a stale value shows at once.
//! - **Introspection.** The graph is data: `depsOf`, `subsOf`, `dump`
//!   (text) and `dumpDot` (Graphviz); `counts` is how much was done and how
//!   long it took, `trace` what the last safepoint did, where the program
//!   asks for them (`measure.zig`).
//!
//! Dependencies: a step's are declared (`reads`, and through references
//! `via`) and known before it runs; a derived value's, and any extra read
//! a step makes, are recorded as it runs (`Ctx.get`). Object IDs are not
//! dependency edges (references only).
//!
//! Two parts (Mnemopyx, 2026-12-26: "Engine is code that operates on
//! context"): the definitions (`React`), one set for the program, and what
//! is kept of the objects (`Context`), one for each document or copy.

const std = @import("std");
const Allocator = std.mem.Allocator;
const model = @import("model.zig");
const txn = @import("txn.zig");
const Threads = @import("threads.zig").Threads;
const Taken = @import("threads.zig").Taken;
const measure = @import("measure.zig");
pub const Counts = measure.Counts;
pub const Update = measure.Update;
const Registry = model.Registry;
const Obj = model.Obj;
const RefSlot = model.RefSlot;
const TypeId = model.TypeId;
const Txns = txn.Txns;

/// Whether there may be threads: not in a page, where propagation and
/// deferred steps run on the calling thread, and the host settles between
/// frames (`Context.settle`).
const threaded = !@import("builtin").single_threaded;

pub const CellId = u32;

/// A node of the object-level graph: a cell (a `$state` field, a derived
/// value, a step, an effect) of one object.
pub const Key = struct { obj: Obj, cell: CellId };

pub const CellKind = enum { state, derived, step, effect, handler, source };

pub const Error = Allocator.Error || error{ WrittenOutsideTransaction, NotConverging, NoSuchType, NoSuchField, NotState, SecondWriter, ReadsOwnWrites, Cycle, WrittenByStep, NotWritable, NotInTransaction, Conflict, OutOfRange, WrongType };

/// When an effect runs at a transaction's end: `.pre` before propagation
/// (it sees the action's writes and the previous derived values), `.post`
/// after it (one settled state).
pub const When = enum { pre, post };

/// What an effect leaves to undo: run before the effect runs again for the
/// same object, when the object is destroyed, when the effect is removed,
/// and when the layer goes.
pub const Teardown = struct {
    ctx: ?*anyopaque = null,
    run: *const fn (ctx: ?*anyopaque) void,
};

const memo_align: std.mem.Alignment = .@"16";

const Via = struct {
    /// The cell read at the other end.
    target: CellId,
    /// The objects `obj`'s reference field refers to.
    targets: union(enum) {
        zig: *const fn (r: *const Registry, obj: Obj, al: Allocator, out: *std.ArrayList(Obj)) Allocator.Error!void,
        /// A field found in the type table: every reference it holds.
        field: struct { class: TypeId, offset: u32, type: TypeId },
    },

    fn find(v: Via, r: *const Registry, obj: Obj, al: Allocator, out: *std.ArrayList(Obj)) Allocator.Error!void {
        const f = switch (v.targets) {
            .zig => |f| return f(r, obj, al, out),
            .field => |f| f,
        };
        const part = r.part(obj, f.class) orelse return;
        const Found = struct {
            r: *const Registry,
            al: Allocator,
            out: *std.ArrayList(Obj),
            failed: bool = false,
            fn visit(c: *@This(), x: Registry.Visit) bool {
                const inf = c.r.get(x.type).?;
                if (inf.type != .ref) return inf.holds_refs;
                const slot: *const RefSlot = @ptrCast(@alignCast(x.ptr));
                if (slot.get()) |o| c.out.append(c.al, o) catch {
                    c.failed = true;
                };
                return false;
            }
        };
        var c: Found = .{ .r = r, .al = al, .out = out };
        const x: Registry.Visit = .{ .name = "", .type = f.type, .ptr = @ptrCast(part.ptr + f.offset), .depth = 0 };
        if (c.visit(x)) r.walkInside(x, &c, Found.visit);
        if (c.failed) return error.OutOfMemory;
    }
};

/// A function given at run time (a script's, compiled a moment ago): what
/// a derived value or a step of a run-time class calls.
pub const Call = struct {
    ctx: ?*anyopaque = null,
    /// A derived value's leaves its result in `out` (its type's size); a
    /// step's `out` is empty, and it writes with `Ctx.write`.
    run: *const fn (ctx: ?*anyopaque, c: *Ctx, obj: Obj, out: []u8) anyerror!void,
    /// Called only on the thread the host's calls come in on, never by a
    /// propagation's workers or the settler. Off for code that may run on
    /// any thread.
    serial: bool = true,
};

/// What a handler calls: `event` is the event's bytes, `ctx` the one given
/// here.
pub const Heard = struct {
    ctx: ?*anyopaque = null,
    run: *const fn (ctx: ?*anyopaque, cx: *Context, obj: Obj, event: *const anyopaque) anyerror!void,
};

/// A parameter's limits, as values of its field's type.
pub const Param = struct {
    min: ?[]const u8 = null,
    max: ?[]const u8 = null,
    /// `a <= b` (`atMost(T)`); needed where there is a limit.
    at_most: ?*const fn (a: []const u8, b: []const u8) bool = null,

    pub fn allows(p: Param, v: []const u8) bool {
        const le = p.at_most orelse return true;
        if (p.min) |m| if (!le(m, v)) return false;
        if (p.max) |m| if (!le(v, m)) return false;
        return true;
    }
};

/// `a <= b` for `Param`: numbers, and quantities (compared in one unit;
/// different dimensions: no).
pub fn atMost(comptime T: type) *const fn ([]const u8, []const u8) bool {
    return struct {
        fn f(a: []const u8, b: []const u8) bool {
            const x: *align(1) const T = @ptrCast(a.ptr);
            const y: *align(1) const T = @ptrCast(b.ptr);
            const v = x.*;
            const m = y.*;
            if (comptime @typeInfo(T) == .@"struct") return (v.in(m.unit) catch return false) <= m.v;
            return v <= m;
        }
    }.f;
}

/// A value found by name: its bytes where they are (a field's, or a
/// derived value's memo) and its type. Good until the next write or pull.
pub const Value = struct {
    bytes: []const u8,
    type: TypeId,

    /// It as a `T`; null if that is not its type.
    pub fn as(v: Value, r: *const Registry, comptime T: type) ?T {
        if ((r.idOf(T) orelse return null) != v.type) return null;
        return std.mem.bytesToValue(T, v.bytes);
    }
};

pub const Cell = struct {
    kind: CellKind,
    class: TypeId,
    name: []const u8,
    // state
    offset: u32 = 0,
    size: u32 = 0,
    /// Whether two values are the same (the cutoff).
    eql: *const fn (a: []const u8, b: []const u8) bool = bytesEql,
    writer: ?CellId = null,
    /// Meant to be set from outside, within these limits.
    param: ?Param = null,
    /// A derived value's or a step's function, given at run time (else
    /// `compute`, `run`).
    call: ?Call = null,
    // derived
    /// Its value's type (`.none`: a Zig type not in the type table).
    type: TypeId = .none,
    compute: ?*const fn (c: *Ctx, obj: Obj, out: []u8) anyerror!void = null,
    // step
    reads: []const CellId = &.{},
    via: []const Via = &.{},
    writes: []const CellId = &.{},
    run: ?*const fn (c: *Ctx, obj: Obj) anyerror!void = null,
    // effect
    when: When = .post,
    effect: ?*const fn (c: *Ctx, obj: Obj) anyerror!?Teardown = null,
    removed: bool = false,
    // handler
    event: TypeId = .none,
    /// The `bool` that says whether an object hears it; null: always.
    hears: ?CellId = null,
    heard: ?Heard = null,
    // source
    /// What it keeps up to date.
    of: CellId = 0,
    start: ?*const fn (cx: *Context, obj: Obj) anyerror!Teardown = null,
    deferred: ?DeferredOps = null,
    /// A step that opted in to iterative calculation (`.iterate`): a loop
    /// through it is run round until its writes stop changing (by their
    /// cutoffs), at most this many rounds; 0: loops are errors.
    iterate_rounds: u16 = 0,
};

pub const Node = struct {
    key: Key,
    /// Creation order: ties broken by it, so runs are deterministic.
    seq: u64,
    dirty: bool,
    computing: bool = false,
    ran: bool = false,
    changed_at: u64 = 0,
    verified_at: u64 = 0,
    /// Upstream: what it reads.
    deps: std.ArrayList(Key) = .empty,
    /// Of `deps`, those a step reads beyond its declaration (recorded).
    dyn: std.ArrayList(Key) = .empty,
    /// Downstream: what reads it.
    subs: std.ArrayList(Key) = .empty,
    memo: []align(16) u8 = &.{},
    subscribers: u32 = 0,
    /// It is in `Context.due`.
    queued: bool = false,
    err: ?anyerror = null,
    teardown: ?Teardown = null,
    /// A deferred step's job in flight.
    job: ?*DeferredJob = null,
    /// Settled in the background: its writes wait in `staged_results`.
    staged: bool = false,
    /// Iterating: it was read again while it was being computed.
    loop_hit: bool = false,
    /// Round limit of the loop through it, from the steps on it that can
    /// end the calculation (`.iterate`).
    loop_rounds: u16 = 0,
    /// Writes of it in this transaction that are marked downstream already.
    marked: u32 = 0,
    /// Its last run changed something it writes.
    changed_last: bool = false,
    /// Debug checks (`React.check_writes`): a `$state` field's bytes as the
    /// last safepoint left them.
    shadow: []u8 = &.{},
    /// Debug (`React.poison_dirty`): a dirty step output's real bytes while
    /// its field holds the poison pattern.
    stash: []u8 = &.{},
    /// Planning a concurrent propagation: its part and its place in order.
    comp: u32 = no_comp,
    order: u32 = 0,
};

const no_comp = std.math.maxInt(u32);

/// A deferred step's work: its inputs prepared on the calling thread, the
/// computation on a thread taken for it, committed later if still current.
pub const DeferredJob = struct {
    data: *anyopaque,
    /// Null: there was none, and it was computed on the calling thread.
    thread: ?*Taken = null,
    done: std.atomic.Value(bool) = .init(false),
    /// The clock when its inputs were taken.
    prepared_at: u64,
    compute: *const fn (data: *anyopaque) void,

    fn main(data: *anyopaque) void {
        const j: *DeferredJob = @ptrCast(@alignCast(data));
        j.compute(j.data);
        j.done.store(true, .release);
    }
};

const DeferredOps = struct {
    prepare: *const fn (c: *Ctx, obj: Obj) anyerror!*anyopaque,
    compute: *const fn (data: *anyopaque) void,
    commit: *const fn (c: *Ctx, obj: Obj, data: *anyopaque) anyerror!void,
    free: *const fn (al: Allocator, data: *anyopaque) void,
};

/// One thread's share of a concurrent propagation, and what it leaves to
/// apply after the rendezvous.
pub const Worker = struct {
    cx: *Context,
    /// What all of them share, each taking the next part until none is left.
    parts: []const std.ArrayList(*Node) = &.{},
    next: *std.atomic.Value(usize),
    /// The place in order of the node being run.
    at: u32 = 0,
    runs: u64 = 0,
    /// The longest any of its parts took.
    slowest: u64 = 0,
    retry: std.ArrayList(*Node) = .empty,
    deps: std.ArrayList(struct { n: *Node, deps: std.ArrayList(Key) }) = .empty,
    rewire: std.ArrayList(*Node) = .empty,
    trace: std.ArrayList(struct { order: u32, e: TraceEntry }) = .empty,
    problems: std.ArrayList(struct { order: u32, p: Problem }) = .empty,

    fn deinit(w: *Worker, al: Allocator) void {
        w.retry.deinit(al);
        for (w.deps.items) |*d| d.deps.deinit(al);
        w.deps.deinit(al);
        w.rewire.deinit(al);
        w.trace.deinit(al);
        w.problems.deinit(al);
    }
};

pub const Problem = struct { key: Key, err: anyerror };

pub const Event = enum { wrote, ran, cutoff, failed, cycle, effect };
pub const TraceEntry = struct { event: Event, key: Key };

/// A subscription: keeps a cell of an object observed.
pub const Sub = struct { key: Key };

const Staged = struct { cell: CellId, bytes: []u8 };

/// A step settled in the background: its writes and when its inputs were
/// read; published at the next safepoint if they are still current.
const StagedResult = struct { n: *Node, at: u64, writes: std.ArrayList(Staged) };

/// The host's say on background settling (power state, heat, a setting).
pub const SettlePolicy = struct {
    ctx: ?*anyopaque = null,
    allow: *const fn (ctx: ?*anyopaque) bool,
};

/// Given to derived functions and steps: reads (recorded as
/// dependencies), and a step's writes.
pub const Ctx = struct {
    cx: *Context,
    key: ?Key = null,
    track: bool = true,
    deps: ?*std.ArrayList(Key) = null,
    staged: ?*std.ArrayList(Staged) = null,
    allowed: []const CellId = &.{},
    /// A pre-update effect: derived values are read as they were, not
    /// brought up to date.
    no_pull: bool = false,
    is_effect: bool = false,
    /// Set when run by a worker thread of a concurrent propagation: reads
    /// of anything not yet up to date fail with `error.Conflict` (return
    /// it; the node is then run again in the serial pass).
    worker: ?*Worker = null,

    /// An effect's follow-up work: an action in a transaction of its own,
    /// after this one (effects never write state).
    pub fn dispatch(c: *Ctx, job: txn.Job) anyerror!void {
        if (!c.is_effect) return error.NotWritable;
        var j = job;
        if (j.origin == 0) j.origin = @truncate(std.hash.Wyhash.hash(0, std.mem.asBytes(&c.key.?)));
        try c.cx.txns.dispatch(j);
    }

    /// The object being computed for.
    pub fn self(c: *const Ctx) Obj {
        return c.key.?.obj;
    }

    /// The same, reading without making dependencies (`untrack`).
    pub fn untracked(c: *const Ctx) Ctx {
        var u = c.*;
        u.track = false;
        return u;
    }

    /// Whether a read now makes a dependency.
    pub fn tracking(c: *const Ctx) bool {
        return c.track and c.deps != null;
    }

    /// `C`'s field or derived value `name` of `obj`, up to date.
    pub fn get(c: *Ctx, obj: Obj, comptime C: type, comptime name: []const u8) anyerror!ValueOf(C, name) {
        const T = ValueOf(C, name);
        const cid = c.cx.rt.r.idOf(C) orelse return error.NoSuchType;
        if (comptime @hasField(C, name)) {
            const p = c.cx.rt.r.partAs(C, obj) orelse return error.NoSuchType;
            // A plain field (not reactive) is read as it is.
            if (c.cx.rt.findCell(cid, name)) |cell| try c.pull(.{ .obj = obj, .cell = cell });
            return @field(p, name);
        } else {
            const key: Key = .{ .obj = obj, .cell = c.cx.rt.findCell(cid, name) orelse return error.NoSuchField };
            const p: *const T = @ptrCast(@alignCast((try c.pullDerived(key)).ptr));
            return p.*;
        }
    }

    /// Field or derived value `name` of `obj`'s class or one above it, up
    /// to date: `get` for a class only the type table knows.
    pub fn read(c: *Ctx, obj: Obj, name: []const u8) anyerror!Value {
        const cx = c.cx;
        const f = cx.rt.r.fieldOf(obj, name);
        const cell = cx.cellNamed(obj, name, f) orelse {
            const at = f orelse return error.NoSuchField;
            return cx.valueAt(at);
        };
        const key: Key = .{ .obj = obj, .cell = cell };
        switch (cx.rt.cells.items[cell].kind) {
            .state => {
                try c.pull(key);
                return cx.valueAt(f.?);
            },
            .derived => return .{ .bytes = try c.pullDerived(key), .type = cx.rt.cells.items[cell].type },
            else => return error.NoSuchField,
        }
    }

    /// A `$state` field brought up to date, a dependency when tracking.
    fn pull(c: *Ctx, key: Key) anyerror!void {
        const cx = c.cx;
        if (c.tracking()) try c.depend(key);
        const n = cx.nodes.get(key) orelse return;
        if (n.dirty) {
            if (c.worker != null) return error.Conflict;
            cx.ensure(key);
        }
        // Settling: a field whose step has run but not published yet (or
        // could not run) is not up to date.
        if (cx.settling) if (n.dirty or cx.writerStaged(key)) return error.Conflict;
        cx.unpoison(n);
    }

    /// The same for a derived value: its bytes.
    fn pullDerived(c: *Ctx, key: Key) anyerror![]align(16) const u8 {
        const cx = c.cx;
        if (c.tracking()) try c.depend(key);
        const n = if (c.worker != null) (cx.nodes.get(key) orelse return error.Conflict) else try cx.nodeOf(key);
        if (c.worker != null and n.dirty) return error.Conflict;
        if (!c.no_pull) cx.ensure(key);
        if (cx.settling and n.dirty) return error.Conflict;
        if (n.err) |e| return e;
        if (!n.ran) return if (c.no_pull) error.NotComputed else error.Cycle;
        return n.memo;
    }

    /// `get` without making a dependency.
    pub fn peek(c: *Ctx, obj: Obj, comptime C: type, comptime name: []const u8) anyerror!ValueOf(C, name) {
        var u = c.untracked();
        return u.get(obj, C, name);
    }

    fn depend(c: *Ctx, key: Key) (Allocator.Error || error{Conflict})!void {
        const d = c.deps.?;
        for (d.items) |k| if (k.obj.eql(key.obj) and k.cell == key.cell) return;
        if (c.worker != null) {
            if (c.cx.nodes.get(key) == null) return error.Conflict;
        } else _ = try c.cx.nodeOf(key);
        try d.append(c.cx.txns.al, key);
    }

    /// A step's write of a `$state` field of its own object, applied when
    /// the step returns (dropped if it fails).
    pub fn set(c: *Ctx, comptime C: type, comptime name: []const u8, value: @FieldType(C, name)) anyerror!void {
        const cell = c.cx.rt.findCell(c.cx.rt.r.idOf(C) orelse return error.NoSuchType, name) orelse return error.NoSuchField;
        try c.stage(cell, name, std.mem.asBytes(&value));
    }

    /// `set` for a class only the type table knows: `value` is of type
    /// `ty`, which must be the field's.
    pub fn write(c: *Ctx, name: []const u8, ty: TypeId, value: []const u8) anyerror!void {
        const f = c.cx.rt.r.fieldOf(c.self(), name) orelse return error.NoSuchField;
        const cell = c.cx.cellNamed(c.self(), name, f) orelse return error.NotState;
        if (f.type != ty or c.cx.rt.cells.items[cell].size != value.len) return error.WrongType;
        try c.stage(cell, name, value);
    }

    fn stage(c: *Ctx, cell: CellId, name: []const u8, value: []const u8) anyerror!void {
        const cx = c.cx;
        const st = c.staged orelse return error.NotWritable;
        for (c.allowed) |a| {
            if (a == cell) break;
        } else {
            if (model.checks) std.debug.panic("gom4z: step writes {s}, which it does not declare", .{name});
            return error.NotWritable;
        }
        const b = try cx.txns.al.dupe(u8, value);
        errdefer cx.txns.al.free(b);
        try st.append(cx.txns.al, .{ .cell = cell, .bytes = b });
    }
};

/// The type `get` gives for `C`'s `name`: the field's, or the derived
/// function's result.
pub fn ValueOf(comptime C: type, comptime name: []const u8) type {
    if (@hasField(C, name)) return @FieldType(C, name);
    if (@hasDecl(C, "_react") and @hasField(@TypeOf(C._react), "derived") and @hasField(@TypeOf(C._react.derived), name))
        return Payload(@typeInfo(@TypeOf(@field(C._react.derived, name))).@"fn".return_type.?);
    @compileError(@typeName(C) ++ " has no field or derived value " ++ name);
}

fn Payload(comptime T: type) type {
    return switch (@typeInfo(T)) {
        .error_union => |e| e.payload,
        else => T,
    };
}

fn bytesEql(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

fn eqlOf(comptime T: type) *const fn ([]const u8, []const u8) bool {
    return struct {
        fn f(a: []const u8, b: []const u8) bool {
            const x: *align(1) const T = @ptrCast(a.ptr);
            const y: *align(1) const T = @ptrCast(b.ptr);
            return std.meta.eql(x.*, y.*);
        }
    }.f;
}

fn cutoffOf(comptime T: type, comptime within: anytype) *const fn ([]const u8, []const u8) bool {
    return struct {
        fn f(a: []const u8, b: []const u8) bool {
            const x: *align(1) const T = @ptrCast(a.ptr);
            const y: *align(1) const T = @ptrCast(b.ptr);
            return within(x.*, y.*);
        }
    }.f;
}

fn paramOf(comptime F: type, comptime spec: anytype) Param {
    const P = @TypeOf(spec);
    const L = struct {
        const min: F = if (@hasField(P, "min")) spec.min else undefined;
        const max: F = if (@hasField(P, "max")) spec.max else undefined;
    };
    const has_min = comptime @hasField(P, "min");
    const has_max = comptime @hasField(P, "max");
    return .{
        .min = if (has_min) std.mem.asBytes(&L.min) else null,
        .max = if (has_max) std.mem.asBytes(&L.max) else null,
        .at_most = if (has_min or has_max) atMost(F) else null,
    };
}

/// A tuple of names as an array.
fn nameList(comptime names: anytype) [names.len][]const u8 {
    var out: [names.len][]const u8 = undefined;
    for (&out, names) |*o, n| o.* = n;
    return out;
}

fn viaOf(comptime C: type, comptime field: []const u8) *const fn (*const Registry, Obj, Allocator, *std.ArrayList(Obj)) Allocator.Error!void {
    return struct {
        fn f(r: *const Registry, obj: Obj, al: Allocator, out: *std.ArrayList(Obj)) Allocator.Error!void {
            const p = r.partAs(C, obj) orelse return;
            const v = @field(p, field);
            const F = @TypeOf(v);
            if (comptime @typeInfo(F) == .@"struct" and @hasDecl(F, "gom_ref_target")) {
                if (v.obj()) |o| try out.append(al, o);
            } else if (comptime @typeInfo(F) == .pointer) {
                for (v) |x| if (x.obj()) |o| try out.append(al, o);
            } else if (comptime @typeInfo(F) == .optional) {
                if (v) |x| if (x.obj()) |o| try out.append(al, o);
            } else @compileError("via: " ++ field ++ " is not a Ref, a slice of Refs or an optional Ref");
        }
    }.f;
}

const ObjInfo = struct {
    seq: u64,
    keys: std.ArrayList(CellId) = .empty,
    /// Its steps, effects, handlers and sources are wired (a read alone
    /// makes an object known, no more).
    tracked: bool = false,
};

/// The definitions: which fields are `$state`, which values are derived,
/// the steps and effects, the settings and the background worker. One set
/// for a program (Mnemopyx, 2026-12-26: "Engine is code that operates on
/// context"): it knows nothing of any object. What the layer keeps of a
/// host's objects is a `Context`, and any number of them share this.
///
/// Definitions are made before contexts on other threads use them, or
/// while none does. A context takes in what was defined since at its next
/// use (`Context.refresh`). It must not move once a context is made.
pub const React = struct {
    r: *Registry,
    /// What the definitions are kept in.
    al: Allocator,

    cells: std.ArrayList(Cell) = .empty,
    names: std.AutoHashMapUnmanaged(struct { TypeId, u64 }, CellId) = .empty,
    offsets: std.AutoHashMapUnmanaged(struct { TypeId, u32 }, CellId) = .empty,
    /// Step cells in class-level order (a step before those reading what
    /// it writes).
    step_order: std.ArrayList(CellId) = .empty,
    /// How many effects were removed (`Context.refresh` looks for theirs).
    removals: u32 = 0,

    /// Threads for propagation at a transaction's end (1: on the calling
    /// thread only). Independent parts of what is observed run on separate
    /// threads; the transaction's end waits for all of them (the
    /// rendezvous). A context's allocator must then be thread-safe.
    threads: u16 = 1,
    /// Where those threads, and the ones for deferred steps, come from; the
    /// host may lend its own. Work given no thread runs on the calling one.
    /// (The settler has a thread of its own, if it is started.) Not changed
    /// while a context has a deferred step pending.
    lender: Threads = .started,
    /// Idle settling's worker.
    settler: Settler = .{},

    // Debugging aids (Mnemopyx, 2026-12-21: "any Zig runtime support we
    // can get for debugging").
    /// Each safepoint compares every `$state` field with the bytes the
    /// last one left: a field changed with no write logged (`g.level = 5`
    /// instead of `Txns.set`, so nothing propagated) is a problem,
    /// `error.WrittenOutsideTransaction`, and logged with its name. On in
    /// debug and safe builds.
    check_writes: bool = model.checks,
    /// After each safepoint, a step's output that is left dirty (nothing
    /// observes it, so it was not brought up to date) has its field filled
    /// with 0xaa, Zig's `undefined` pattern, and marked undefined for
    /// Valgrind's memcheck; its real bytes are put back when it is pulled
    /// (`get`) or at the next safepoint. A plain field read of a stale
    /// value then shows as garbage at once (under Valgrind: an error with
    /// the reader's stack where the value is used) instead of as a quietly
    /// old number. Off by default: anything that copies the object's bytes
    /// directly (a snapshot, a writer not going through `get`) sees the
    /// pattern too, which is the point in a test and a surprise elsewhere.
    poison_dirty: bool = false,

    /// Every context over it is gone by now.
    pub fn deinit(rt: *React) void {
        rt.stopSettler();
        for (rt.cells.items) |c| {
            rt.al.free(c.reads);
            rt.al.free(c.via);
            rt.al.free(c.writes);
        }
        rt.cells.deinit(rt.al);
        rt.names.deinit(rt.al);
        rt.offsets.deinit(rt.al);
        rt.step_order.deinit(rt.al);
    }

    // ------------------------------------------------------ registration

    // ------------------------------------------------------ registration

    fn nameKey(class: TypeId, name: []const u8) struct { TypeId, u64 } {
        return .{ class, std.hash.Wyhash.hash(0, name) };
    }

    /// The cell `name` of class `class` or of a class it extends.
    pub fn findCell(rt: *const React, class: TypeId, name: []const u8) ?CellId {
        var at = class;
        while (at != .none) {
            if (rt.names.get(nameKey(at, name))) |c| return c;
            const inf = rt.r.get(at) orelse return null;
            if (inf.type != .class) return null;
            at = inf.type.class.parent;
        }
        return null;
    }

    fn addCell(rt: *React, c: Cell) Error!CellId {
        if (rt.names.contains(nameKey(c.class, c.name))) return error.SecondWriter;
        const id: CellId = @intCast(rt.cells.items.len);
        try rt.cells.append(rt.al, c);
        errdefer _ = rt.cells.pop();
        try rt.names.put(rt.al, nameKey(c.class, c.name), id);
        if (c.kind == .state) try rt.offsets.put(rt.al, .{ c.class, c.offset }, id);
        return id;
    }

    /// Takes in class `C`'s `_react` tag: its `$state` fields and derived
    /// values. `C` must be in the registry.
    pub fn register(rt: *React, comptime C: type) Error!void {
        const cid = rt.r.idOf(C) orelse return error.NoSuchType;
        if (comptime !@hasDecl(C, "_react")) return;
        const R = C._react;
        const RT = @TypeOf(R);
        if (comptime @hasField(RT, "state")) inline for (R.state) |name| {
            const F = @FieldType(C, name);
            _ = try rt.addCell(.{
                .kind = .state,
                .class = cid,
                .name = name,
                .offset = @offsetOf(C, name),
                .size = @sizeOf(F),
                .eql = if (comptime @hasField(RT, "cutoff") and @hasField(@TypeOf(R.cutoff), name)) cutoffOf(F, @field(R.cutoff, name)) else eqlOf(F),
                .param = if (comptime @hasField(RT, "param") and @hasField(@TypeOf(R.param), name)) paramOf(F, @field(R.param, name)) else null,
            });
        };
        if (comptime @hasField(RT, "derived")) inline for (comptime std.meta.fieldNames(@TypeOf(R.derived))) |name| {
            const f = @field(R.derived, name);
            const T = ValueOf(C, name);
            comptime std.debug.assert(@alignOf(T) <= 16);
            const W = struct {
                fn compute(c: *Ctx, obj: Obj, out: []u8) anyerror!void {
                    const p = c.cx.rt.r.partAs(C, obj).?;
                    const v: T = if (comptime @typeInfo(@typeInfo(@TypeOf(f)).@"fn".return_type.?) == .error_union) try f(c, p) else f(c, p);
                    @memcpy(out, std.mem.asBytes(&v));
                }
            };
            _ = try rt.addCell(.{
                .kind = .derived,
                .class = cid,
                .name = name,
                .size = @sizeOf(T),
                .type = rt.r.idOf(T) orelse .none,
                .compute = W.compute,
                .eql = if (comptime @hasField(RT, "cutoff") and @hasField(@TypeOf(R.cutoff), name)) cutoffOf(T, @field(R.cutoff, name)) else eqlOf(T),
            });
        };
    }

    /// A `$state` field of a class known at run time.
    pub const StateDef = struct {
        name: []const u8,
        param: ?Param = null,
        /// The cutoff; by default the same bytes.
        eql: *const fn (a: []const u8, b: []const u8) bool = bytesEql,
    };
    /// A derived value of one.
    pub const DerivedDef = struct {
        name: []const u8,
        type: TypeId,
        call: Call,
        eql: *const fn (a: []const u8, b: []const u8) bool = bytesEql,
    };

    /// What a Zig class's `_react` tag says, as data, for class `class`
    /// (`Registry.define`): fields of its own part, and values derived
    /// from its objects. The names and limits are kept as given, not
    /// copied, as the type table keeps names. Nothing is taken in if
    /// something is refused.
    pub fn registerClass(rt: *React, class: TypeId, state: []const StateDef, derived: []const DerivedDef) Error!void {
        const inf = rt.r.get(class) orelse return error.NoSuchType;
        if (inf.type != .class) return error.NoSuchType;
        const own = rt.r.get(inf.type.class.part).?.type.@"struct".fields;
        const first = rt.cells.items.len;
        errdefer while (rt.cells.items.len > first) {
            const c = rt.cells.pop().?;
            _ = rt.names.remove(nameKey(c.class, c.name));
            if (c.kind == .state) _ = rt.offsets.remove(.{ c.class, c.offset });
        };
        for (state) |d| {
            const f = for (own) |f| {
                if (std.mem.eql(u8, f.name, d.name)) break f;
            } else return error.NoSuchField;
            const size = rt.r.get(f.type).?.size;
            if (d.param) |p| {
                if (p.min) |m| if (m.len != size) return error.WrongType;
                if (p.max) |m| if (m.len != size) return error.WrongType;
            }
            _ = try rt.addCell(.{ .kind = .state, .class = class, .name = f.name, .offset = f.offset, .size = size, .eql = d.eql, .param = d.param });
        }
        for (derived) |d| {
            const t = rt.r.get(d.type) orelse return error.NoSuchType;
            if (t.alignment.toByteUnits() > 16) return error.WrongType;
            for (own) |f| if (std.mem.eql(u8, f.name, d.name)) return error.SecondWriter;
            _ = try rt.addCell(.{ .kind = .derived, .class = class, .name = d.name, .size = t.size, .type = d.type, .call = d.call, .eql = d.eql });
        }
    }

    /// A step as data.
    pub const StepDef = struct {
        name: []const u8,
        on: TypeId,
        reads: []const []const u8 = &.{},
        via: []const ViaDef = &.{},
        writes: []const []const u8 = &.{},
        call: Call,
        /// Rounds a loop through it may take (`.iterate`); 0: no loops.
        iterate_rounds: u16 = 0,
    };
    /// A field read at the other end of a reference: `field` holds the
    /// references, to objects of `target`.
    pub const ViaDef = struct { field: []const u8, target: TypeId, name: []const u8 };

    /// `step` for a class known at run time, or a function made then. What
    /// it reads beyond `reads` and `via` is recorded as it runs, so both
    /// may be left empty. It runs when something it writes, or the step
    /// itself (`subscribeTo` its name), is observed.
    pub fn addStep(rt: *React, def: StepDef) Error!CellId {
        const inf = rt.r.get(def.on) orelse return error.NoSuchType;
        if (inf.type != .class) return error.NoSuchType;
        const reads = try rt.resolveNames(def.on, def.reads);
        errdefer rt.al.free(reads);
        const writes = try rt.resolveNames(def.on, def.writes);
        errdefer rt.al.free(writes);
        const via = try rt.al.alloc(Via, def.via.len);
        errdefer rt.al.free(via);
        for (via, def.via) |*v, d| {
            const target = rt.findCell(d.target, d.name) orelse return error.NoSuchField;
            v.* = .{ .target = target, .targets = .{ .field = at: {
                var level = def.on;
                while (level != .none) {
                    const c = rt.r.get(level).?.type.class;
                    for (rt.r.get(c.part).?.type.@"struct".fields) |f| if (std.mem.eql(u8, f.name, d.field)) {
                        if (!rt.r.get(f.type).?.holds_refs and rt.r.get(f.type).?.type != .ref) return error.WrongType;
                        break :at .{ .class = level, .offset = f.offset, .type = f.type };
                    };
                    level = c.parent;
                }
                return error.NoSuchField;
            } } };
        }
        return rt.enterStep(.{ .kind = .step, .class = def.on, .name = def.name, .reads = reads, .via = via, .writes = writes, .call = def.call, .iterate_rounds = def.iterate_rounds });
    }

    /// The parameters of `class`, those of the classes above it first, each
    /// class's in the order given. `out` is appended to.
    pub fn params(rt: *const React, class: TypeId, al: Allocator, out: *std.ArrayList(CellId)) Allocator.Error!void {
        var buf: [32]TypeId = undefined;
        for (rt.r.chain(class, &buf)) |level| for (rt.cells.items, 0..) |c, i| {
            if (c.class == level and c.param != null) try out.append(al, @intCast(i));
        };
    }

    fn resolveNames(rt: *React, cid: TypeId, names: []const []const u8) Error![]CellId {
        var out = try rt.al.alloc(CellId, names.len);
        errdefer rt.al.free(out);
        for (names, 0..) |n, i| {
            const c = rt.findCell(cid, n) orelse return error.NoSuchField;
            if (rt.cells.items[c].kind != .state) return error.NotState;
            out[i] = c;
        }
        return out;
    }

    fn deferredOps(comptime C: type, comptime d: anytype) DeferredOps {
        const J = Payload(@typeInfo(@TypeOf(d.prepare)).@"fn".return_type.?);
        const W = struct {
            fn prepare(c: *Ctx, obj: Obj) anyerror!*anyopaque {
                const j = try c.cx.txns.al.create(J);
                errdefer c.cx.txns.al.destroy(j);
                j.* = try d.prepare(c, c.cx.rt.r.partAs(C, obj).?);
                return j;
            }
            fn compute(data: *anyopaque) void {
                d.compute(@as(*J, @ptrCast(@alignCast(data))));
            }
            fn commit(c: *Ctx, obj: Obj, data: *anyopaque) anyerror!void {
                return d.commit(c, c.cx.rt.r.partAs(C, obj).?, @as(*J, @ptrCast(@alignCast(data))));
            }
            fn free(al: Allocator, data: *anyopaque) void {
                const j: *J = @ptrCast(@alignCast(data));
                if (comptime @hasField(@TypeOf(d), "free")) d.free(j);
                al.destroy(j);
            }
        };
        return .{ .prepare = W.prepare, .compute = W.compute, .commit = W.commit, .free = W.free };
    }

    /// Registers a step: `spec` is `.{ .name, .on = C, .reads = .{"f"},
    /// .via = .{ .{ "ref_field", Target, "field" } }, .writes = .{"g"},
    /// .run = fn (*Ctx, *C) anyerror!void }` (`reads`, `via` optional).
    pub fn step(rt: *React, comptime spec: anytype) Error!CellId {
        const S = @TypeOf(spec);
        const C = spec.on;
        const cid = rt.r.idOf(C) orelse return error.NoSuchType;
        const reads = if (comptime @hasField(S, "reads")) try rt.resolveNames(cid, &comptime nameList(spec.reads)) else try rt.al.alloc(CellId, 0);
        errdefer rt.al.free(reads);
        const writes = try rt.resolveNames(cid, &comptime nameList(spec.writes));
        errdefer rt.al.free(writes);
        const via_n = if (comptime @hasField(S, "via")) spec.via.len else 0;
        var via = try rt.al.alloc(Via, via_n);
        errdefer rt.al.free(via);
        if (comptime @hasField(S, "via")) inline for (spec.via, 0..) |v, i| {
            const tid = rt.r.idOf(v[1]) orelse return error.NoSuchType;
            via[i] = .{ .target = rt.findCell(tid, v[2]) orelse return error.NoSuchField, .targets = .{ .zig = viaOf(C, v[0]) } };
        };
        const has_run = comptime @hasField(S, "run");
        const W = struct {
            fn run(c: *Ctx, obj: Obj) anyerror!void {
                if (comptime has_run) return spec.run(c, c.cx.rt.r.partAs(C, obj).?);
                unreachable;
            }
        };
        const deferred: ?DeferredOps = if (comptime @hasField(S, "deferred")) deferredOps(C, spec.deferred) else null;
        const rounds: u16 = if (comptime @hasField(S, "iterate")) (if (comptime @TypeOf(spec.iterate) == bool) (if (spec.iterate) 100 else 0) else spec.iterate.rounds) else 0;
        return rt.enterStep(.{ .kind = .step, .class = cid, .name = spec.name, .reads = reads, .via = via, .writes = writes, .run = if (has_run) W.run else null, .deferred = deferred, .iterate_rounds = rounds });
    }

    fn enterStep(rt: *React, c: Cell) Error!CellId {
        const writes = c.writes;
        for (writes) |w| {
            if (rt.cells.items[w].writer != null) return error.SecondWriter;
            for (c.reads) |x| if (x == w) return error.ReadsOwnWrites;
        }
        const id = try rt.addCell(c);
        for (writes) |w| rt.cells.items[w].writer = id;
        rt.orderSteps(id) catch |e| {
            for (writes) |w| rt.cells.items[w].writer = null;
            _ = rt.names.remove(nameKey(c.class, c.name));
            _ = rt.cells.pop();
            return e;
        };
        return id;
    }

    /// Whether step `a` writes something step `b` reads (directly or at
    /// the other end of a reference).
    fn feeds(rt: *const React, a: CellId, b: CellId) bool {
        for (rt.cells.items[a].writes) |w| {
            for (rt.cells.items[b].reads) |x| if (x == w) return true;
            for (rt.cells.items[b].via) |v| if (v.target == w) return true;
            // Through a derived value of the same class: conservatively an edge.
        }
        return false;
    }

    /// An ordering edge: `a` feeds `b`, unless `a` can end a loop's
    /// calculation (`.iterate`): a loop through such a step is allowed and
    /// iterates at run time, so its writes do not order it.
    fn orderEdge(rt: *const React, a: CellId, b: CellId) bool {
        return rt.cells.items[a].iterate_rounds == 0 and rt.feeds(a, b);
    }

    /// Puts the steps in class-level order with `new` among them; refuses
    /// a cycle (a step reaching itself through others; a step reading its
    /// own field on other objects through a reference is allowed) unless
    /// a step on it can end the calculation (`.iterate`).
    fn orderSteps(rt: *React, new: CellId) Error!void {
        var all: std.ArrayList(CellId) = .empty;
        defer all.deinit(rt.al);
        try all.appendSlice(rt.al, rt.step_order.items);
        try all.append(rt.al, new);
        // Kahn's algorithm, ties by registration order.
        var indeg = try rt.al.alloc(u32, all.items.len);
        defer rt.al.free(indeg);
        @memset(indeg, 0);
        for (all.items, 0..) |a, i| for (all.items, 0..) |b, j| {
            if (i != j and rt.orderEdge(b, a)) indeg[i] += 1;
        };
        var done = try rt.al.alloc(bool, all.items.len);
        defer rt.al.free(done);
        @memset(done, false);
        var out: std.ArrayList(CellId) = .empty;
        errdefer out.deinit(rt.al);
        while (out.items.len < all.items.len) {
            var pick: ?usize = null;
            var best: CellId = std.math.maxInt(CellId);
            for (all.items, 0..) |a, i| if (!done[i] and indeg[i] == 0 and a < best) {
                best = a;
                pick = i;
            };
            const i = pick orelse return error.Cycle;
            done[i] = true;
            try out.append(rt.al, all.items[i]);
            for (all.items, 0..) |b, j| if (!done[j] and j != i and rt.orderEdge(all.items[i], b)) {
                indeg[j] -= 1;
            };
        }
        rt.step_order.deinit(rt.al);
        rt.step_order = out;
    }

    /// Registers an effect: `spec` is `.{ .name, .on = C, .when = .post,
    /// .reads, .via, .run = fn (*Ctx, *C) anyerror!?Teardown }`; without
    /// `.on`, one effect for the whole model, `run = fn (*Ctx)
    /// anyerror!?Teardown` (an effect root). What it reads beyond its
    /// declaration is recorded as it runs. It runs at the end of the next
    /// transaction, then whenever something it read changed.
    pub fn effect(rt: *React, comptime spec: anytype) Error!CellId {
        const S = @TypeOf(spec);
        const has_on = comptime @hasField(S, "on");
        const cid: TypeId = if (has_on) (rt.r.idOf(spec.on) orelse return error.NoSuchType) else .none;
        const reads = if (comptime @hasField(S, "reads")) try rt.resolveAny(cid, &comptime nameList(spec.reads)) else try rt.al.alloc(CellId, 0);
        errdefer rt.al.free(reads);
        const via_n = if (comptime @hasField(S, "via")) spec.via.len else 0;
        var via = try rt.al.alloc(Via, via_n);
        errdefer rt.al.free(via);
        if (comptime @hasField(S, "via")) inline for (spec.via, 0..) |v, i| {
            const tid = rt.r.idOf(v[1]) orelse return error.NoSuchType;
            via[i] = .{ .target = rt.findCell(tid, v[2]) orelse return error.NoSuchField, .targets = .{ .zig = viaOf(spec.on, v[0]) } };
        };
        const W = struct {
            fn run(c: *Ctx, obj: Obj) anyerror!?Teardown {
                if (comptime has_on) return spec.run(c, c.cx.rt.r.partAs(spec.on, obj).?);
                return spec.run(c);
            }
        };
        const when: When = if (comptime @hasField(S, "when")) spec.when else .post;
        return rt.addCell(.{ .kind = .effect, .class = cid, .name = spec.name, .reads = reads, .via = via, .writes = try rt.al.alloc(CellId, 0), .when = when, .effect = W.run });
    }

    fn resolveAny(rt: *React, cid: TypeId, names: []const []const u8) Error![]CellId {
        var out = try rt.al.alloc(CellId, names.len);
        errdefer rt.al.free(out);
        for (names, 0..) |n, i| out[i] = rt.findCell(cid, n) orelse return error.NoSuchField;
        return out;
    }

    /// Registers a handler: `spec` is `.{ .name, .on = C, .event = E,
    /// .hears = "open", .run = fn (*Context, *C, *const E) anyerror!void }`
    /// (`hears` optional: a `$state` field or derived value of `C`'s, a
    /// `bool`). It is called once for each `E` sent, inside the sender's
    /// transaction, and may write as an action may (`Context.set`). `E` is a
    /// type in the registry.
    pub fn handler(rt: *React, comptime spec: anytype) Error!CellId {
        const C = spec.on;
        const E = spec.event;
        const gated = comptime @hasField(@TypeOf(spec), "hears");
        if (gated and ValueOf(C, spec.hears) != bool) @compileError("handler: " ++ spec.hears ++ " is not a bool");
        const W = struct {
            fn run(_: ?*anyopaque, cx: *Context, obj: Obj, event: *const anyopaque) anyerror!void {
                return spec.run(cx, cx.rt.r.partAs(C, obj).?, @as(*const E, @ptrCast(@alignCast(event))));
            }
        };
        return rt.addHandler(.{
            .name = spec.name,
            .on = rt.r.idOf(C) orelse return error.NoSuchType,
            .event = rt.r.idOf(E) orelse return error.NoSuchType,
            .hears = if (gated) spec.hears else null,
            .call = .{ .run = W.run },
        });
    }

    /// A handler as data: for a class or an event known at run time.
    pub const HandlerDef = struct {
        name: []const u8,
        on: TypeId,
        event: TypeId,
        hears: ?[]const u8 = null,
        call: Heard,
    };

    pub fn addHandler(rt: *React, def: HandlerDef) Error!CellId {
        const inf = rt.r.get(def.on) orelse return error.NoSuchType;
        if (inf.type != .class or rt.r.get(def.event) == null) return error.NoSuchType;
        const hears: ?CellId = if (def.hears) |n| rt.findCell(def.on, n) orelse return error.NoSuchField else null;
        if (hears) |h| switch (rt.cells.items[h].kind) {
            .state, .derived => if (rt.cells.items[h].size != @sizeOf(bool)) return error.WrongType,
            else => return error.NotState,
        };
        return rt.addCell(.{ .kind = .handler, .class = def.on, .name = def.name, .event = def.event, .hears = hears, .heard = def.call });
    }

    /// Registers a source (Svelte's `createSubscriber`): `spec` is `.{ .name,
    /// .on = C, .of = "temperature", .start = fn (*Context, *C)
    /// anyerror!Teardown }`. `start` is called when the first subscriber or
    /// effect comes to depend on `of`, and its teardown run when the last
    /// has gone. It writes nothing itself: what it starts does, later, in a
    /// transaction.
    pub fn source(rt: *React, comptime spec: anytype) Error!CellId {
        const C = spec.on;
        const cid = rt.r.idOf(C) orelse return error.NoSuchType;
        const W = struct {
            fn start(cx: *Context, obj: Obj) anyerror!Teardown {
                return spec.start(cx, cx.rt.r.partAs(C, obj).?);
            }
        };
        const of = rt.findCell(cid, spec.of) orelse return error.NoSuchField;
        return rt.addCell(.{ .kind = .source, .class = cid, .name = spec.name, .of = of, .start = W.start });
    }

    /// The class-level step order, by name.
    pub fn stepNames(rt: *const React, out: [][]const u8) [][]const u8 {
        const n = @min(out.len, rt.step_order.items.len);
        for (rt.step_order.items[0..n], 0..) |c, i| out[i] = rt.cells.items[c].name;
        return out[0..n];
    }

    /// Removes an effect, a handler or a source: it never runs again, and
    /// each context runs its objects' teardowns when it next takes in the
    /// definitions.
    pub fn remove(rt: *React, id: CellId) void {
        std.debug.assert(switch (rt.cells.items[id].kind) {
            .effect, .handler, .source => true,
            else => false,
        });
        // (Another may have its name.)
        _ = rt.names.remove(nameKey(rt.cells.items[id].class, rt.cells.items[id].name));
        rt.cells.items[id].removed = true;
        rt.removals += 1;
    }

    // ------------------------------------------------------ idle settling

    /// Starts the settler thread (lowest priority is the host's to set, as
    /// the platform allows). Where there are no threads it starts none:
    /// `Context.settle` does the same work a little at a time.
    pub fn startSettler(rt: *React, io: std.Io) std.Thread.SpawnError!void {
        if (!threaded) return;
        const s = &rt.settler;
        if (s.thread != null) return;
        s.io = io;
        s.stop.store(false, .release);
        // The generation the thread starts from is taken here, so an `idle`
        // right after this is not missed.
        s.thread = try std.Thread.spawn(.{}, Settler.main, .{ s, s.wake.load(.acquire) });
    }

    pub fn stopSettler(rt: *React) void {
        if (!threaded) return;
        const s = &rt.settler;
        const t = s.thread orelse return;
        s.stop.store(true, .release);
        _ = s.wake.fetchAdd(1, .acq_rel);
        s.io.?.futexWake(u32, &s.wake.raw, 1);
        t.join();
        s.thread = null;
        s.of.store(null, .release);
    }
};

/// The worker of idle settling: dirty branches no subscriber observes,
/// brought up to date on a low-priority thread while a host is idle. One
/// for the program, on one context at a time: the last to say it is idle.
pub const Settler = struct {
    thread: ?std.Thread = null,
    io: ?std.Io = null,
    /// The context it works on; null: none. Changed only with `lock` held.
    of: std.atomic.Value(?*Context) = .init(null),
    /// Held while it computes a node.
    lock: std.Io.Mutex = .init,
    /// Hosts waiting for `lock`: it starts no other node until they had it.
    waiting: std.atomic.Value(u32) = .init(0),
    stop: std.atomic.Value(bool) = .init(false),
    wake: std.atomic.Value(u32) = .init(0),
    /// The last `wake` it finished with.
    done: std.atomic.Value(u32) = .init(0),
    /// Asked before each node: whether settling may go on (power, heat).
    policy: ?SettlePolicy = null,
    /// Nodes per idle period (0: no limit).
    budget: u32 = 0,

    /// Puts it on `to`, off `from` (null: whatever it was on), between two
    /// nodes.
    fn put(s: *Settler, from: ?*Context, to: ?*Context) void {
        const io = s.io.?;
        _ = s.waiting.fetchAdd(1, .acq_rel);
        s.lock.lockUncancelable(io);
        if (from == null or s.of.load(.acquire) == from) s.of.store(to, .release);
        s.lock.unlock(io);
        _ = s.waiting.fetchSub(1, .acq_rel);
    }

    fn main(s: *Settler, start: u32) void {
        const io = s.io.?;
        var seen: u32 = start;
        while (true) {
            io.futexWaitUncancelable(u32, &s.wake.raw, seen);
            seen = s.wake.load(.acquire);
            var budget = s.budget;
            while (!s.stop.load(.acquire)) {
                if (s.waiting.load(.acquire) != 0) {
                    std.Thread.yield() catch {};
                    continue;
                }
                if (s.policy) |p| if (!p.allow(p.ctx)) break;
                if (s.budget != 0) {
                    if (budget == 0) break;
                    budget -= 1;
                }
                s.lock.lockUncancelable(io);
                defer s.lock.unlock(io);
                const cx = s.of.load(.acquire) orelse break;
                if (!cx.settleOne()) break;
            }
            s.done.store(seen, .release);
            if (s.stop.load(.acquire)) return;
        }
    }
};

/// What the layer keeps of one set of objects (a document's, a
/// background job's copy's): its transactions, which cell reads which,
/// what is dirty and what is observed. The functions here are the engine's,
/// working on the context they are given; what they do with a class is
/// in the definitions (`rt`), which contexts share and none changes.
///
/// One thread at a time uses a context; different contexts over the same
/// definitions may be used on different threads.
pub const Context = struct {
    /// The definitions.
    rt: *React,
    txns: Txns,

    nodes: std.AutoHashMapUnmanaged(Key, *Node) = .empty,
    objects: std.AutoArrayHashMapUnmanaged(Obj, ObjInfo) = .empty,
    clock: u64 = 0,
    next_seq: u64 = 0,
    /// Dirty nodes that somebody waits for: effects, and what is
    /// subscribed to. A transaction's end looks at no others.
    due: std.ArrayList(Key) = .empty,
    /// There was no memory to put one in `due`: the next end looks for them.
    due_lost: bool = false,
    /// Who has a handler for each type of event, in the order they came.
    hearing: std.AutoHashMapUnmanaged(TypeId, std.ArrayList(Key)) = .empty,
    /// An event is being heard; a transaction is ending.
    sending: bool = false,
    ending: bool = false,
    /// What each source keeps up to date, and what stops it where it is at
    /// work.
    sources: std.ArrayList(struct { key: Key, of: Key, stop: ?Teardown = null }) = .empty,
    /// Who depends on what may have changed since `sources` were looked at.
    readers_changed: bool = false,
    /// How many of the definitions' cells, and of the effects removed, it
    /// has taken in (`refresh`).
    cells_taken: u32 = 0,
    removals_taken: u32 = 0,
    /// What the settler left to publish, the nodes it could not do this
    /// idle period, and the objects to settle first (`hint`).
    staged_results: std.ArrayList(StagedResult) = .empty,
    settle_skip: std.AutoHashMapUnmanaged(*Node, void) = .empty,
    hints: std.AutoHashMapUnmanaged(Obj, u32) = .empty,

    // One update's: started over at each safepoint.
    problems: std.ArrayList(Problem) = .empty,
    trace: std.ArrayList(TraceEntry) = .empty,
    /// The nodes being computed, outermost first (to see what a loop runs
    /// through).
    stack: std.ArrayList(Key) = .empty,
    /// True while the settler computes (the host is paused): steps' writes
    /// are staged, not applied.
    settling: bool = false,

    /// What was done since `takeCounts`, and in the update under way, as
    /// far as the program has chosen to have it recorded (`measure.zig`).
    counts: Counts = .{},
    update: Update = .{},

    /// The layer's hook into transactions, and rules with it alone. A host
    /// with hooks of its own, or other limits, gives rules holding it.
    pub const hook: txn.Hook = .{ .begin = beginHook, .end = endHook, .cut = cutHook };
    pub const rules: txn.Rules = .{ .hooks = &.{hook} };

    /// Stands for "no object" in the keys of effects on the whole model.
    var root_byte: u8 = 0;

    /// A context over `rt`'s definitions, what it holds kept in `al`.
    pub fn init(rt: *React, al: Allocator) Context {
        return .{ .rt = rt, .txns = .{ .r = rt.r, .al = al, .rules = &rules } };
    }

    pub fn deinit(cx: *Context) void {
        const al = cx.txns.al;
        cx.quiet();
        for (cx.staged_results.items) |*x| freeStaged(al, &x.writes);
        cx.staged_results.deinit(al);
        cx.settle_skip.deinit(al);
        cx.hints.deinit(al);
        var jd = cx.nodes.valueIterator();
        while (jd.next()) |n| cx.dropJob(n.*);
        var td = cx.nodes.valueIterator();
        while (td.next()) |n| if (n.*.teardown) |t| {
            n.*.teardown = null;
            t.run(t.ctx);
        };
        var it = cx.nodes.valueIterator();
        while (it.next()) |n| cx.freeNode(n.*);
        cx.nodes.deinit(al);
        for (cx.objects.values()) |*o| o.keys.deinit(al);
        cx.objects.deinit(al);
        cx.due.deinit(al);
        var hi = cx.hearing.valueIterator();
        while (hi.next()) |l| l.deinit(al);
        cx.hearing.deinit(al);
        for (cx.sources.items) |x| if (x.stop) |t| t.run(t.ctx);
        cx.sources.deinit(al);
        cx.problems.deinit(al);
        cx.trace.deinit(al);
        cx.stack.deinit(al);
        cx.txns.deinit();
    }

    fn beginHook(t: *Txns) void {
        const cx: *Context = @alignCast(@fieldParentPtr("txns", t));
        cx.quiet();
    }

    fn endHook(t: *Txns, rec: *const txn.Record) anyerror!void {
        const cx: *Context = @alignCast(@fieldParentPtr("txns", t));
        cx.ending = true;
        defer cx.ending = false;
        try cx.safepoint(rec);
    }

    /// Part of the transaction is undone before its end: what was worked
    /// out from it meanwhile is worked out again when next read, and comes
    /// to what it was, so nobody observing it is told.
    fn cutHook(t: *Txns, rec: *const txn.Record) void {
        const cx: *Context = @alignCast(@fieldParentPtr("txns", t));
        for (rec.writes) |w| {
            const c = cx.rt.offsets.get(.{ w.class, w.offset }) orelse continue;
            const n = cx.nodes.get(.{ .obj = w.obj, .cell = c }) orelse continue;
            n.marked -|= 1;
            cx.changed(n.key, null);
            // The value is as it was; its bytes need not be (a growable
            // list that got more room).
            if (cx.fieldOf(n)) |f| if (n.shadow.len == f.len) @memcpy(n.shadow, f);
        }
        for (rec.changes) |c| switch (c) {
            .created => |o| cx.untrack(o),
            else => {},
        };
    }

    /// Takes in what was defined, and lets go the effects removed, since
    /// it last did. Done by itself at each transaction's end and wherever
    /// objects are taken in, read or subscribed to.
    pub fn refresh(cx: *Context) Allocator.Error!void {
        cx.quiet();
        const cells = cx.rt.cells.items;
        while (cx.cells_taken < cells.len) : (cx.cells_taken += 1) {
            const id = cx.cells_taken;
            if (cells[id].kind == .effect and cells[id].class == .none) {
                if (!cells[id].removed) _ = try cx.nodeOf(.{ .obj = rootObj(), .cell = id });
            } else for (cx.objects.keys()) |o| try cx.wireCell(o, id);
        }
        if (cx.removals_taken != cx.rt.removals) try cx.dropRemoved();
    }

    fn dropRemoved(cx: *Context) Allocator.Error!void {
        const al = cx.txns.al;
        var gone: std.ArrayList(Key) = .empty;
        defer gone.deinit(al);
        var it = cx.nodes.keyIterator();
        while (it.next()) |k| if (cx.rt.cells.items[k.cell].removed) try gone.append(al, k.*);
        for (gone.items) |k| {
            const n = (cx.nodes.fetchRemove(k) orelse continue).value;
            if (n.teardown) |t| t.run(t.ctx);
            for (n.deps.items) |d| if (cx.nodes.get(d)) |dn| removeKey(&dn.subs, k);
            if (cx.objects.getPtr(k.obj)) |info| {
                for (info.keys.items, 0..) |c, i| if (c == k.cell) {
                    _ = info.keys.swapRemove(i);
                    break;
                };
            }
            cx.freeNode(n);
        }
        var hi = cx.hearing.valueIterator();
        while (hi.next()) |l| {
            var i: usize = 0;
            while (i < l.items.len) if (cx.rt.cells.items[l.items[i].cell].removed) {
                _ = l.orderedRemove(i);
            } else {
                i += 1;
            };
        }
        var i: usize = 0;
        while (i < cx.sources.items.len) if (cx.rt.cells.items[cx.sources.items[i].key.cell].removed) {
            cx.dropSource(i);
        } else {
            i += 1;
        };
        cx.readers_changed = true;
        cx.removals_taken = cx.rt.removals;
    }

    fn dropSource(cx: *Context, i: usize) void {
        const x = cx.sources.orderedRemove(i);
        if (x.stop) |t| t.run(t.ctx);
    }

    /// Whether `n` is to be looked at at the transaction's end.
    fn awaited(cx: *const Context, n: *const Node) bool {
        return n.dirty and (cx.rt.cells.items[n.key.cell].kind == .effect or n.subscribers > 0);
    }

    /// Called wherever `n` becomes dirty, or has its first subscriber.
    fn markDue(cx: *Context, n: *Node) void {
        if (n.queued or !cx.awaited(n)) return;
        cx.due.append(cx.txns.al, n.key) catch {
            cx.due_lost = true;
            return;
        };
        n.queued = true;
    }

    /// Takes out what is up to date, or nobody waits for any more.
    fn keepDue(cx: *Context) void {
        var kept: usize = 0;
        for (cx.due.items) |k| {
            const n = cx.nodes.get(k) orelse continue;
            // (A node made anew for the same key is in it once more.)
            n.queued = cx.awaited(n) and !hasKey(cx.due.items[0..kept], k);
            if (!n.queued) continue;
            cx.due.items[kept] = k;
            kept += 1;
        }
        cx.due.shrinkRetainingCapacity(kept);
    }

    fn rootObj() Obj {
        return .{ .ptr = &root_byte, .type = .none };
    }

    fn freeNode(cx: *Context, n: *Node) void {
        n.deps.deinit(cx.txns.al);
        n.dyn.deinit(cx.txns.al);
        n.subs.deinit(cx.txns.al);
        if (n.memo.len > 0) cx.txns.al.free(n.memo);
        if (n.shadow.len > 0) cx.txns.al.free(n.shadow);
        if (n.stash.len > 0) cx.txns.al.free(n.stash);
        cx.txns.al.destroy(n);
    }

    fn tick(cx: *Context) u64 {
        // (A 32-bit target with one thread may have no 64-bit atomics.)
        if (!threaded) {
            cx.clock += 1;
            return cx.clock;
        }
        return @atomicRmw(u64, &cx.clock, .Add, 1, .monotonic) + 1;
    }

    fn now(cx: *const Context) u64 {
        return if (threaded) @atomicLoad(u64, &cx.clock, .monotonic) else cx.clock;
    }

    // ------------------------------------------------------------ nodes

    fn nodeOf(cx: *Context, key: Key) Allocator.Error!*Node {
        if (cx.nodes.get(key)) |n| return n;
        const al = cx.txns.al;
        try cx.nodes.ensureUnusedCapacity(al, 1);
        const g = try cx.objects.getOrPut(al, key.obj);
        if (!g.found_existing) g.value_ptr.* = .{ .seq = cx.next_seq + 1 };
        try g.value_ptr.keys.ensureUnusedCapacity(al, 1);
        const n = try al.create(Node);
        const kind = cx.rt.cells.items[key.cell].kind;
        n.* = .{ .key = key, .seq = cx.next_seq, .dirty = kind != .state or cx.rt.cells.items[key.cell].writer != null };
        cx.next_seq += if (g.found_existing) 1 else 2;
        cx.nodes.putAssumeCapacity(key, n);
        cx.markDue(n);
        g.value_ptr.keys.appendAssumeCapacity(key.cell);
        return n;
    }

    /// The object-level node for `C`'s `name` of `obj`.
    pub fn keyOf(cx: *const Context, obj: Obj, comptime C: type, comptime name: []const u8) ?Key {
        const c = cx.rt.findCell(cx.rt.r.idOf(C) orelse return null, name) orelse return null;
        return .{ .obj = obj, .cell = c };
    }

    /// Upstream of `key`: what it reads.
    pub fn depsOf(cx: *const Context, key: Key) []const Key {
        const n = cx.nodes.get(key) orelse return &.{};
        return n.deps.items;
    }

    /// Downstream of `key`: what reads it.
    pub fn subsOf(cx: *const Context, key: Key) []const Key {
        const n = cx.nodes.get(key) orelse return &.{};
        return n.subs.items;
    }

    pub fn isDirty(cx: *const Context, key: Key) bool {
        const n = cx.nodes.get(key) orelse return false;
        return n.dirty;
    }

    fn removeKey(list: *std.ArrayList(Key), key: Key) void {
        for (list.items, 0..) |k, i| if (k.obj.eql(key.obj) and k.cell == key.cell) {
            _ = list.orderedRemove(i);
            return;
        };
    }

    fn hasKey(list: []const Key, key: Key) bool {
        for (list) |k| if (k.obj.eql(key.obj) and k.cell == key.cell) return true;
        return false;
    }

    /// `n`'s upstream set to `new` (taken), downstream lists kept in step.
    fn setDeps(cx: *Context, n: *Node, new: *std.ArrayList(Key)) Allocator.Error!void {
        // All of it or nothing: room first.
        for (new.items) |d| if (!hasKey(n.deps.items, d)) try (try cx.nodeOf(d)).subs.ensureUnusedCapacity(cx.txns.al, 1);
        for (n.deps.items) |d| if (!hasKey(new.items, d)) {
            if (cx.nodes.get(d)) |dn| removeKey(&dn.subs, n.key);
        };
        for (new.items) |d| if (!hasKey(n.deps.items, d)) cx.nodes.get(d).?.subs.appendAssumeCapacity(n.key);
        if (cx.sources.items.len > 0) cx.readers_changed = true;
        n.deps.deinit(cx.txns.al);
        n.deps = new.*;
        new.* = .empty;
    }

    /// A step's declared upstream for `obj`, plus what it read beyond.
    fn staticDeps(cx: *Context, n: *Node, out: *std.ArrayList(Key)) Allocator.Error!void {
        try cx.declaredDeps(n, out);
        for (n.dyn.items) |k| if (!hasKey(out.items, k)) try out.append(cx.txns.al, k);
    }

    fn declaredDeps(cx: *Context, n: *Node, out: *std.ArrayList(Key)) Allocator.Error!void {
        const cell = cx.rt.cells.items[n.key.cell];
        for (cell.reads) |c| try out.append(cx.txns.al, .{ .obj = n.key.obj, .cell = c });
        var ts: std.ArrayList(Obj) = .empty;
        defer ts.deinit(cx.txns.al);
        for (cell.via) |v| {
            ts.clearRetainingCapacity();
            try v.find(cx.rt.r, n.key.obj, cx.txns.al, &ts);
            for (ts.items) |t| if (cx.rt.r.isA(t.type, cx.rt.cells.items[v.target].class)) {
                const k: Key = .{ .obj = t, .cell = v.target };
                if (!hasKey(out.items, k)) try out.append(cx.txns.al, k);
            };
        }
    }

    fn wireStep(cx: *Context, n: *Node) Allocator.Error!void {
        var deps: std.ArrayList(Key) = .empty;
        errdefer deps.deinit(cx.txns.al);
        try cx.staticDeps(n, &deps);
        try cx.setDeps(n, &deps);
    }

    fn wireCell(cx: *Context, obj: Obj, c: CellId) Allocator.Error!void {
        const cell = cx.rt.cells.items[c];
        if (obj.eql(rootObj()) or cell.class == .none or !cx.rt.r.isA(obj.type, cell.class)) return;
        switch (cell.kind) {
            .step => {
                const n = try cx.nodeOf(.{ .obj = obj, .cell = c });
                try cx.wireStep(n);
                for (cell.writes) |w| {
                    const wn = try cx.nodeOf(.{ .obj = obj, .cell = w });
                    wn.dirty = true;
                    cx.markDue(wn);
                    var d: std.ArrayList(Key) = .empty;
                    errdefer d.deinit(cx.txns.al);
                    try d.append(cx.txns.al, n.key);
                    try cx.setDeps(wn, &d);
                }
            },
            .effect => {
                if (cell.class == .none or cell.removed) return;
                const n = try cx.nodeOf(.{ .obj = obj, .cell = c });
                try cx.wireStep(n);
                cx.readers_changed = true;
            },
            .handler => {
                if (cell.removed) return;
                const g = try cx.hearing.getOrPut(cx.txns.al, cell.event);
                if (!g.found_existing) g.value_ptr.* = .empty;
                const key: Key = .{ .obj = obj, .cell = c };
                if (!hasKey(g.value_ptr.items, key)) try g.value_ptr.append(cx.txns.al, key);
            },
            .source => {
                if (cell.removed) return;
                const key: Key = .{ .obj = obj, .cell = c };
                for (cx.sources.items) |x| if (x.key.cell == c and x.key.obj.eql(obj)) return;
                try cx.sources.append(cx.txns.al, .{ .key = key, .of = .{ .obj = obj, .cell = cell.of } });
                cx.readers_changed = true;
            },
            else => {},
        }
    }

    /// Takes in an object made before this layer saw it (objects made in a
    /// transaction are taken in at its end).
    pub fn track(cx: *Context, obj: Obj) Allocator.Error!void {
        try cx.refresh();
        const g = try cx.objects.getOrPut(cx.txns.al, obj);
        if (!g.found_existing) {
            g.value_ptr.* = .{ .seq = cx.next_seq };
            cx.next_seq += 1;
        }
        g.value_ptr.tracked = true;
        for (cx.rt.cells.items, 0..) |_, i| try cx.wireCell(obj, @intCast(i));
    }

    fn untrack(cx: *Context, obj: Obj) void {
        const kv = cx.objects.fetchOrderedRemove(obj) orelse return;
        var info = kv.value;
        defer info.keys.deinit(cx.txns.al);
        cx.readers_changed = true;
        for (cx.rt.cells.items, 0..) |c, i| if (c.kind == .handler or c.kind == .source) {
            if (!cx.rt.r.isA(obj.type, c.class)) continue;
            const key: Key = .{ .obj = obj, .cell = @intCast(i) };
            if (c.kind == .handler) {
                if (cx.hearing.getPtr(c.event)) |l| removeKey(l, key);
            } else for (cx.sources.items, 0..) |x, at| if (x.key.cell == key.cell and x.key.obj.eql(obj)) {
                cx.dropSource(at);
                break;
            };
        };
        for (info.keys.items) |c| {
            const key: Key = .{ .obj = obj, .cell = c };
            const n = (cx.nodes.fetchRemove(key) orelse continue).value;
            if (n.teardown) |t| t.run(t.ctx);
            cx.dropJob(n);
            cx.dropStaged(n);
            cx.markFrom(n);
            for (n.deps.items) |d| if (cx.nodes.get(d)) |dn| removeKey(&dn.subs, key);
            for (n.subs.items) |s| if (cx.nodes.get(s)) |sn| {
                removeKey(&sn.deps, key);
                removeKey(&sn.dyn, key);
            };
            cx.freeNode(n);
        }
    }

    // ------------------------------------------------------ propagation

    /// Marks everything downstream of `n` dirty (push): nothing is
    /// recomputed.
    fn markFrom(cx: *Context, n: *const Node) void {
        var stack: std.ArrayList(Key) = .empty;
        defer stack.deinit(cx.txns.al);
        stack.appendSlice(cx.txns.al, n.subs.items) catch return cx.markAllSlow(n);
        while (stack.pop()) |k| {
            const sn = cx.nodes.get(k) orelse continue;
            if (sn.dirty) continue;
            sn.dirty = true;
            cx.markDue(sn);
            stack.appendSlice(cx.txns.al, sn.subs.items) catch cx.markAllSlow(sn);
        }
    }

    fn markAllSlow(cx: *Context, n: *const Node) void {
        for (n.subs.items) |k| if (cx.nodes.get(k)) |sn| {
            if (!sn.dirty) {
                sn.dirty = true;
                cx.markDue(sn);
                cx.markAllSlow(sn);
            }
        };
    }

    fn changed(cx: *Context, key: Key, w: ?*Worker) void {
        const n = cx.nodes.get(key) orelse return;
        n.changed_at = cx.tick();
        // In a worker, downstream is dirty already (the push at the
        // transaction's end marked it), and nodes downstream in its part
        // come later in its order: nothing to mark.
        if (w == null) cx.markFrom(n);
    }

    fn problem(cx: *Context, key: Key, err: anyerror) void {
        cx.problemIn(null, key, err);
    }

    fn problemIn(cx: *Context, w: ?*Worker, key: Key, err: anyerror) void {
        if (w) |wk| {
            wk.problems.append(cx.txns.al, .{ .order = wk.at, .p = .{ .key = key, .err = err } }) catch {};
        } else cx.problems.append(cx.txns.al, .{ .key = key, .err = err }) catch {};
        cx.noteIn(w, if (err == error.Cycle) .cycle else .failed, key);
    }

    /// What was done since this was last asked (a host asks after each
    /// frame); nothing where the program does not have it recorded.
    pub fn takeCounts(cx: *Context) Counts {
        cx.quiet();
        defer cx.counts = .{};
        return cx.counts;
    }

    fn ranOne(cx: *Context, w: ?*Worker) void {
        if (!measure.counting) return;
        if (w) |wk| wk.runs += 1 else cx.counts.runs += 1;
    }

    fn note(cx: *Context, ev: Event, key: Key) void {
        cx.noteIn(null, ev, key);
    }

    fn noteIn(cx: *Context, w: ?*Worker, ev: Event, key: Key) void {
        if (!measure.tracing) return;
        if (w) |wk| {
            wk.trace.append(cx.txns.al, .{ .order = wk.at, .e = .{ .event = ev, .key = key } }) catch {};
        } else cx.trace.append(cx.txns.al, .{ .event = ev, .key = key }) catch {};
    }

    /// The problem flagged on `key` since the last safepoint began, if any.
    pub fn problemOf(cx: *const Context, key: Key) ?anyerror {
        for (cx.problems.items) |p| if (p.key.obj.eql(key.obj) and p.key.cell == key.cell) return p.err;
        return null;
    }

    /// Brings `key` up to date (pull): what is dirty upstream first, then
    /// it, only if something it read changed.
    pub fn ensure(cx: *Context, key: Key) void {
        const n = cx.nodes.get(key) orelse return;
        // A field whose writing step is running now: reached round a loop
        // (dirty or not, as on the first run, before anything was marked).
        const kc = cx.rt.cells.items[key.cell];
        if (kc.kind == .state) if (kc.writer) |wc| {
            const wk: Key = .{ .obj = key.obj, .cell = wc };
            if (cx.nodes.get(wk)) |wn| if (wn.computing) {
                cx.closeLoop(wk, wn);
                return;
            };
        };
        if (!n.dirty) return;
        if (n.computing) {
            // A loop. Allowed only when every step on it opted in to
            // iterative calculation: then this read sees the value from the
            // last round, and the outer run goes round again.
            cx.closeLoop(key, n);
            return;
        }
        n.computing = true;
        defer n.computing = false;
        const depth = cx.stack.items.len;
        cx.stack.append(cx.txns.al, key) catch {};
        defer cx.stack.shrinkRetainingCapacity(depth);
        const cell = cx.rt.cells.items[key.cell];
        switch (cell.kind) {
            .state => {
                if (cell.writer) |w| cx.ensure(.{ .obj = key.obj, .cell = w });
                n.dirty = false;
            },
            .derived, .step => {
                cx.pullOnce(n, cell);
                if (!n.loop_hit) return;
                const rounds = n.loop_rounds;
                // Iterating: round again while the writes change.
                var round: u16 = 1;
                while (n.loop_hit and n.changed_last) : (round += 1) {
                    if (round >= rounds) {
                        cx.problem(key, error.NotConverging);
                        break;
                    }
                    n.loop_hit = false;
                    n.dirty = true;
                    cx.markDue(n);
                    cx.markFrom(n);
                    cx.pullOnce(n, cell);
                }
                n.loop_hit = false;
                n.loop_rounds = 0;
            },
            .effect, .handler, .source => {},
        }
    }

    fn pullOnce(cx: *Context, n: *Node, cell: Cell) void {
        var any = !n.ran;
        var i: usize = 0;
        while (i < n.deps.items.len) : (i += 1) {
            const d = n.deps.items[i];
            cx.ensure(d);
            if (cx.nodes.get(d)) |dn| if (dn.changed_at > n.verified_at) {
                any = true;
            };
        }
        if (!any) {
            n.dirty = false;
            n.changed_last = false;
            n.verified_at = cx.now();
            return;
        }
        _ = if (cell.kind == .derived) cx.runDerived(n, cell, null) else cx.runStep(n, cell, null);
    }

    /// A read reached `key` while it runs: a loop. Allowed when at least
    /// one step on it can end the calculation (opted in with `.iterate`):
    /// this read sees the last round's value and `key` goes round again
    /// (in `ensure`) until nothing it writes changes. Otherwise a cycle.
    fn closeLoop(cx: *Context, key: Key, n: *Node) void {
        const rounds = cx.loopRounds(key);
        if (rounds == 0) return cx.problem(key, error.Cycle);
        n.loop_hit = true;
        n.loop_rounds = @max(n.loop_rounds, rounds);
    }

    /// The largest round limit among the steps on the loop from `key` to
    /// the top of the pull stack; 0 if none of them opted in.
    fn loopRounds(cx: *const Context, key: Key) u16 {
        var rounds: u16 = 0;
        var i = cx.stack.items.len;
        while (i > 0) {
            i -= 1;
            const k = cx.stack.items[i];
            const c = cx.rt.cells.items[k.cell];
            if (c.kind == .step) rounds = @max(rounds, c.iterate_rounds);
            if (k.obj.eql(key.obj) and k.cell == key.cell) return rounds;
        }
        return 0;
    }

    /// Runs a derived value; false if a worker must leave it to the serial
    /// pass (it read something not yet up to date in its part).
    fn runDerived(cx: *Context, n: *Node, cell: Cell, w: ?*Worker) bool {
        if (cell.call) |f| if (f.serial and (w != null or cx.settling)) return false;
        const buf = cx.txns.al.alignedAlloc(u8, memo_align, cell.size) catch {
            // (Still dirty: the next to read it tries again.)
            n.err = error.OutOfMemory;
            cx.problemIn(w, n.key, error.OutOfMemory);
            return true;
        };
        var deps: std.ArrayList(Key) = .empty;
        defer deps.deinit(cx.txns.al);
        var ctx: Ctx = .{ .cx = cx, .key = n.key, .deps = &deps, .worker = w };
        const had_err = n.err != null;
        const res = if (cell.call) |f| f.run(f.ctx, &ctx, n.key.obj, buf) else cell.compute.?(&ctx, n.key.obj, buf);
        if (w != null or cx.settling) if (res) |_| {} else |e| if (e == error.Conflict) {
            cx.txns.al.free(buf);
            return false;
        };
        cx.ranOne(w);
        if (w) |wk| {
            wk.deps.append(cx.txns.al, .{ .n = n, .deps = deps }) catch cx.problemIn(w, n.key, error.OutOfMemory);
            deps = .empty;
            n.dirty = false;
        } else if (cx.setDeps(n, &deps)) |_| {
            n.dirty = false;
        } else |e| {
            // What it goes by is not noted, so it may not be relied on.
            cx.problem(n.key, e);
        }
        if (res) |_| {
            n.err = null;
            if (n.ran and !had_err and cell.eql(n.memo, buf)) {
                cx.txns.al.free(buf);
                n.changed_last = false;
                cx.noteIn(w, .cutoff, n.key);
            } else {
                if (n.memo.len > 0) cx.txns.al.free(n.memo);
                n.memo = buf;
                n.changed_last = true;
                n.changed_at = cx.tick();
                cx.noteIn(w, .ran, n.key);
            }
        } else |e| {
            cx.txns.al.free(buf);
            if (!had_err or n.err.? != e) n.changed_at = cx.tick();
            n.err = e;
            cx.problemIn(w, n.key, e);
        }
        n.ran = true;
        n.verified_at = cx.now();
        return true;
    }

    /// Runs a step (or, for a deferred step, starts its job); false as
    /// `runDerived`.
    fn runStep(cx: *Context, n: *Node, cell: Cell, w: ?*Worker) bool {
        if (cell.deferred != null) {
            // Costly steps are never started by the settler.
            if (cx.settling) return false;
            return cx.startDeferred(n, cell, w);
        }
        if (cell.call) |f| if (f.serial and (w != null or cx.settling)) return false;
        var staged: std.ArrayList(Staged) = .empty;
        defer {
            for (staged.items) |s| cx.txns.al.free(s.bytes);
            staged.deinit(cx.txns.al);
        }
        var dyn: std.ArrayList(Key) = .empty;
        defer dyn.deinit(cx.txns.al);
        var ctx: Ctx = .{ .cx = cx, .key = n.key, .deps = &dyn, .staged = &staged, .allowed = cell.writes, .worker = w };
        const res = if (cell.call) |f| f.run(f.ctx, &ctx, n.key.obj, &.{}) else cell.run.?(&ctx, n.key.obj);
        if (w != null or cx.settling) if (res) |_| {} else |e| if (e == error.Conflict) return false;
        cx.ranOne(w);
        cx.recordDyn(n, dyn.items, w);
        n.dirty = false;
        n.ran = true;
        n.verified_at = cx.now();
        if (res) |_| {
            n.err = null;
            cx.noteIn(w, .ran, n.key);
            if (cx.settling) {
                // Not written in place: kept for the next safepoint.
                if (cx.anyDiffers(n.key.obj, staged.items)) {
                    cx.staged_results.append(cx.txns.al, .{ .n = n, .at = n.verified_at, .writes = staged }) catch return true;
                    staged = .empty;
                    n.staged = true;
                }
            } else {
                n.changed_last = cx.anyDiffers(n.key.obj, staged.items);
                cx.applyStaged(n.key.obj, staged.items, w);
            }
        } else |e| {
            n.err = e;
            cx.problemIn(w, n.key, e);
        }
        return true;
    }

    /// Reads beyond a step's declaration become dependencies too.
    fn recordDyn(cx: *Context, n: *Node, was_read: []const Key, w: ?*Worker) void {
        var declared: std.ArrayList(Key) = .empty;
        defer declared.deinit(cx.txns.al);
        cx.declaredDeps(n, &declared) catch {};
        var extra: std.ArrayList(Key) = .empty;
        for (was_read) |k| if (!hasKey(declared.items, k)) {
            extra.append(cx.txns.al, k) catch {};
        };
        n.dyn.deinit(cx.txns.al);
        n.dyn = extra;
        if (w) |wk| {
            wk.rewire.append(cx.txns.al, n) catch cx.problemIn(w, n.key, error.OutOfMemory);
        } else cx.wireStep(n) catch |e| cx.problem(n.key, e);
    }

    fn applyStaged(cx: *Context, obj: Obj, staged: []const Staged, w: ?*Worker) void {
        for (staged) |s| {
            const wc = cx.rt.cells.items[s.cell];
            const part = cx.rt.r.part(obj, wc.class) orelse continue;
            const field = part[wc.offset..][0..wc.size];
            const key: Key = .{ .obj = obj, .cell = s.cell };
            const wn = cx.nodes.get(key);
            if (wn) |n| cx.unpoison(n);
            if (wc.eql(field, s.bytes)) {
                cx.noteIn(w, .cutoff, key);
                continue;
            }
            @memcpy(field, s.bytes);
            if (wn) |n| if (n.shadow.len == field.len) @memcpy(n.shadow, field);
            cx.noteIn(w, .wrote, key);
            cx.changed(key, w);
        }
    }

    // ------------------------------------------------------- public API

    /// `C`'s field or derived value `name` of `obj`, up to date (a pull).
    pub fn get(cx: *Context, obj: Obj, comptime C: type, comptime name: []const u8) anyerror!ValueOf(C, name) {
        try cx.refresh();
        var c: Ctx = .{ .cx = cx };
        return c.get(obj, C, name);
    }

    /// `get` by name alone, for a class only the type table knows.
    pub fn read(cx: *Context, obj: Obj, name: []const u8) anyerror!Value {
        try cx.refresh();
        var c: Ctx = .{ .cx = cx };
        return c.read(obj, name);
    }

    /// The value a derived value had when it could last be worked out, as it
    /// is, not brought up to date: what to show while `read` gives an error.
    /// Null: it never could be.
    pub fn last(cx: *const Context, obj: Obj, name: []const u8) ?Value {
        const id = cx.rt.findCell(obj.type, name) orelse return null;
        const cell = cx.rt.cells.items[id];
        const n = cx.nodes.get(.{ .obj = obj, .cell = id }) orelse return null;
        if (cell.kind != .derived or !n.ran or (n.memo.len == 0 and cell.size > 0)) return null;
        return .{ .bytes = n.memo, .type = cell.type };
    }

    /// The cell `name` of `obj`, `f` being the field of that name if there
    /// is one: null when that field is no `$state`, also when it hides one
    /// of a class above.
    fn cellNamed(cx: *const Context, obj: Obj, name: []const u8, f: ?model.FieldAt) ?CellId {
        const id = cx.rt.findCell(obj.type, name) orelse return null;
        const at = f orelse return id;
        const c = cx.rt.cells.items[id];
        if (c.kind != .state) return null;
        return if (@intFromPtr(cx.rt.r.part(obj, c.class).?.ptr) + c.offset == @intFromPtr(at.ptr)) id else null;
    }

    fn valueAt(cx: *const Context, at: model.FieldAt) Value {
        const p: [*]const u8 = @ptrCast(at.ptr);
        return .{ .bytes = p[0..cx.rt.r.get(at.type).?.size], .type = at.type };
    }

    /// `set` by name: `value` is of type `ty`, which must be the field's.
    pub fn write(cx: *Context, obj: Obj, name: []const u8, ty: TypeId, value: []const u8) Error!void {
        if (!cx.txns.isOpen()) return error.NotInTransaction;
        const f = cx.rt.r.fieldOf(obj, name) orelse return error.NoSuchField;
        const c = cx.rt.cells.items[cx.cellNamed(obj, name, f) orelse return error.NotState];
        if (c.writer != null) return error.WrittenByStep;
        if (f.type != ty or value.len != c.size) return error.WrongType;
        if (c.param) |p| if (!p.allows(value)) return error.OutOfRange;
        const to = cx.rt.r.part(obj, c.class).?[c.offset..][0..c.size];
        // The value it has: nothing to follow.
        if (std.mem.eql(u8, to, value)) return;
        try cx.txns.writes.ensureUnusedCapacity(cx.txns.al, 1);
        @memcpy(to, value);
        try cx.wroteNow(obj, c);
    }

    /// `write` of a `$state` field that is a reference.
    pub fn writeRef(cx: *Context, obj: Obj, name: []const u8, to: ?Obj) Error!void {
        if (!cx.txns.isOpen()) return error.NotInTransaction;
        const f = cx.rt.r.fieldOf(obj, name) orelse return error.NoSuchField;
        const target = switch (cx.rt.r.get(f.type).?.type) {
            .ref => |t| t,
            else => return error.WrongType,
        };
        if (to) |o| if (target != .none and !cx.rt.r.isA(o.type, target)) return error.WrongType;
        const c = cx.rt.cells.items[cx.cellNamed(obj, name, f) orelse return error.NotState];
        if (c.writer != null) return error.WrittenByStep;
        try cx.txns.setRef(obj, @ptrCast(@alignCast(f.ptr)), to);
        try cx.wroteNow(obj, c);
    }

    /// Whether an action may write `value` at `offset` of class `class`'s
    /// part: no for what a step writes, and for a parameter past its limits.
    /// What is no `$state` may be written.
    pub fn mayWrite(cx: *const Context, class: TypeId, offset: u32, value: []const u8) error{ WrittenByStep, OutOfRange }!void {
        const c = cx.rt.cells.items[cx.rt.offsets.get(.{ class, offset }) orelse return];
        if (c.writer != null) return error.WrittenByStep;
        if (c.param) |p| if (!p.allows(value)) return error.OutOfRange;
    }

    /// `Txns.wrote` for a host that writes fields itself (an undo log's):
    /// a read later in the same transaction sees what was written.
    pub fn wrote(cx: *Context, obj: Obj, class: TypeId, offset: u32, size: u32) Allocator.Error!void {
        try cx.txns.wrote(obj, class, offset, size);
        const key: Key = .{ .obj = obj, .cell = cx.rt.offsets.get(.{ class, offset }) orelse return };
        const n = cx.nodes.get(key) orelse return;
        n.marked += 1;
        cx.changed(key, null);
    }

    /// Logs a write, and marks what is downstream at once.
    fn wroteNow(cx: *Context, obj: Obj, c: Cell) Error!void {
        try cx.wrote(obj, c.class, c.offset, c.size);
    }

    /// `subscribe` by name; a step's name keeps the step itself run.
    pub fn subscribeTo(cx: *Context, obj: Obj, name: []const u8) Error!Sub {
        try cx.refresh();
        return cx.observe(.{ .obj = obj, .cell = cx.rt.findCell(obj.type, name) orelse return error.NoSuchField });
    }

    fn observe(cx: *Context, key: Key) Allocator.Error!Sub {
        const on = try cx.nodeOf(key);
        on.subscribers += 1;
        cx.markDue(on);
        cx.readersChanged();
        return .{ .key = key };
    }

    /// An action's write of a `$state` field (inside a transaction),
    /// within its limits if it is a parameter.
    pub fn set(cx: *Context, obj: Obj, comptime C: type, comptime name: []const u8, value: @FieldType(C, name)) Error!void {
        if (!cx.txns.isOpen()) return error.NotInTransaction;
        if (cx.rt.findCell(cx.rt.r.idOf(C) orelse return error.NoSuchType, name)) |c| {
            if (cx.rt.cells.items[c].writer != null) return error.WrittenByStep;
            if (cx.rt.cells.items[c].param) |p| if (!p.allows(std.mem.asBytes(&value))) return error.OutOfRange;
        }
        try cx.txns.set(obj, C, name, value);
        const n = cx.nodes.get(cx.keyOf(obj, C, name) orelse return) orelse return;
        n.marked += 1;
        cx.changed(n.key, null);
    }

    /// Keeps `C`'s `name` of `obj` observed: it is brought up to date at
    /// each transaction's end.
    pub fn subscribe(cx: *Context, obj: Obj, comptime C: type, comptime name: []const u8) Error!Sub {
        try cx.refresh();
        return cx.observe(cx.keyOf(obj, C, name) orelse return error.NoSuchField);
    }

    pub fn unsubscribe(cx: *Context, s: Sub) void {
        cx.quiet();
        const n = cx.nodes.get(s.key) orelse return;
        n.subscribers -|= 1;
        cx.readersChanged();
    }

    // ----------------------------------------------------------- events

    /// Sends `event` to every object with a handler for its type that hears
    /// it now, and returns how many did. Who they are is settled first, so
    /// what one of them changes counts from the next event on. All are
    /// called, in the order they came; then the first error is returned.
    /// What a handler wrote before it failed stands.
    ///
    /// It is a transaction, or part of the open one. Not from a handler, nor
    /// as a transaction ends (`error.Busy`): what an effect has to tell
    /// others it dispatches (`Ctx.dispatch`). An object made in the open
    /// transaction hears what is sent to all from its end on.
    pub fn send(cx: *Context, event: anytype) anyerror!usize {
        return cx.sendValue(null, cx.rt.r.idOf(@TypeOf(event)) orelse return error.NoSuchType, &event);
    }

    /// `send` to `obj` alone: whether it heard.
    pub fn sendTo(cx: *Context, obj: Obj, event: anytype) anyerror!bool {
        return try cx.sendValue(obj, cx.rt.r.idOf(@TypeOf(event)) orelse return error.NoSuchType, &event) > 0;
    }

    /// The same for a value of type `ty`, which may be known only at run
    /// time; `to` null: to all.
    pub fn sendValue(cx: *Context, to: ?Obj, ty: TypeId, event: *const anyopaque) anyerror!usize {
        if (cx.sending or cx.ending) return error.Busy;
        cx.txns.begin();
        defer cx.txns.end();
        try cx.refresh();
        // (Made in this transaction, and sent to already.)
        if (to) |o| {
            const known = cx.objects.get(o);
            if (known == null or !known.?.tracked) try cx.track(o);
        }
        var buf: [16]Key = undefined;
        var more: std.ArrayList(Key) = .empty;
        defer more.deinit(cx.txns.al);
        var n: usize = 0;
        for ((cx.hearing.get(ty) orelse return 0).items) |k| {
            if (to) |o| if (!o.eql(k.obj)) continue;
            if (!try cx.hearsNow(k)) continue;
            if (n < buf.len) buf[n] = k else try more.append(cx.txns.al, k);
            n += 1;
        }
        cx.sending = true;
        defer cx.sending = false;
        var failed: ?anyerror = null;
        const began = measure.now();
        for (0..n) |i| {
            const k = if (i < buf.len) buf[i] else more.items[i - buf.len];
            const call = cx.rt.cells.items[k.cell].heard.?;
            const from = measure.now();
            call.run(call.ctx, cx, k.obj, event) catch |e| {
                if (failed == null) failed = e;
            };
            if (measure.timing) cx.counts.heardFor(k.cell, measure.now() -| from);
        }
        if (measure.counting) {
            cx.counts.events += 1;
            cx.counts.heard += n;
            cx.counts.hearing += measure.now() -| began;
        }
        return failed orelse n;
    }

    /// Whether `obj` has a handler for events of type `ty` that hears them
    /// now.
    pub fn hears(cx: *Context, obj: Obj, ty: TypeId) anyerror!bool {
        try cx.refresh();
        for ((cx.hearing.get(ty) orelse return false).items) |k| if (k.obj.eql(obj) and try cx.hearsNow(k)) return true;
        return false;
    }

    fn hearsNow(cx: *Context, k: Key) anyerror!bool {
        const gate = cx.rt.cells.items[k.cell].hears orelse return true;
        const g: Key = .{ .obj = k.obj, .cell = gate };
        var c: Ctx = .{ .cx = cx };
        if (cx.rt.cells.items[gate].kind == .derived) return (try c.pullDerived(g))[0] != 0;
        try c.pull(g);
        return cx.rt.r.part(k.obj, cx.rt.cells.items[gate].class).?[cx.rt.cells.items[gate].offset] != 0;
    }

    // ---------------------------------------------------------- sources

    fn readersChanged(cx: *Context) void {
        cx.readers_changed = true;
        if (!cx.txns.isOpen() and !cx.ending) cx.tendSources();
    }

    /// Starts the sources somebody has come to depend on, and stops those
    /// nobody does any more.
    fn tendSources(cx: *Context) void {
        if (!cx.readers_changed) return;
        cx.readers_changed = false;
        for (cx.sources.items) |*x| {
            const on = cx.isObserved(x.of) catch {
                cx.readers_changed = true; // (No memory: later.)
                return;
            };
            if (on == (x.stop != null)) continue;
            if (x.stop) |t| {
                x.stop = null;
                t.run(t.ctx);
            } else x.stop = cx.rt.cells.items[x.key.cell].start.?(cx, x.key.obj) catch |e| {
                cx.problem(x.key, e);
                continue;
            };
        }
    }

    /// Whether a subscriber or an effect depends on `key`, directly or not.
    pub fn isObserved(cx: *const Context, key: Key) Allocator.Error!bool {
        var seen: std.AutoHashMapUnmanaged(Key, void) = .empty;
        defer seen.deinit(cx.txns.al);
        var stack: std.ArrayList(Key) = .empty;
        defer stack.deinit(cx.txns.al);
        try stack.append(cx.txns.al, key);
        while (stack.pop()) |k| {
            const n = cx.nodes.get(k) orelse continue;
            if ((try seen.getOrPut(cx.txns.al, k)).found_existing) continue;
            const c = &cx.rt.cells.items[k.cell];
            if (n.subscribers > 0 or (c.kind == .effect and !c.removed)) return true;
            try stack.appendSlice(cx.txns.al, n.subs.items);
        }
        return false;
    }

    /// The transaction's end: structure, then push, then observed pulls.
    fn safepoint(cx: *Context, rec: *const txn.Record) !void {
        const began = measure.now();
        const ran = cx.counts.runs;
        if (measure.counting) cx.update = .{};
        defer if (measure.counting) {
            cx.update.runs = cx.counts.runs - ran;
            cx.counts.add(cx.update);
        };
        try cx.refresh();
        cx.trace.clearRetainingCapacity();
        cx.problems.clearRetainingCapacity();
        cx.unpoisonAll();
        if (cx.rt.check_writes) try cx.checkOutsideWrites(rec);
        cx.publishStaged();
        for (rec.changes) |c| switch (c) {
            .created => |o| try cx.track(o),
            .ref => |x| try cx.rewire(x.holder),
            .refs => |o| try cx.rewire(o),
            .destroyed => |o| cx.untrack(o),
        };
        for (rec.writes) |w| {
            const c = cx.rt.offsets.get(.{ w.class, w.offset }) orelse continue;
            const key: Key = .{ .obj = w.obj, .cell = c };
            if (cx.nodes.get(key) == null) continue;
            cx.note(.wrote, key);
            const n = cx.nodes.get(key).?;
            if (n.marked > 0) n.marked -= 1 else cx.changed(key, null);
        }
        if (cx.due_lost) {
            cx.due_lost = false;
            var it = cx.nodes.valueIterator();
            while (it.next()) |n| cx.markDue(n.*);
        }
        const marked = measure.now();
        try cx.runEffects(.pre);
        const readied = measure.now();
        try cx.pullObserved();
        const pulled = measure.now();
        try cx.runEffects(.post);
        cx.keepDue();
        cx.tendSources();
        if (measure.timing) {
            cx.update.marking = marked -| began;
            cx.update.before = readied -| marked;
            cx.update.updating = (pulled -| readied) -| cx.update.planning;
            cx.update.after = measure.now() -| pulled;
        }
        if (cx.rt.check_writes) try cx.takeShadows();
        if (cx.rt.poison_dirty and cx.rt.settler.thread == null) try cx.poisonDirty();
    }

    // --------------------------------------------------- debugging aids

    /// A `$state` node's field bytes; null if the object no longer has it.
    fn fieldOf(cx: *const Context, n: *const Node) ?[]u8 {
        const c = cx.rt.cells.items[n.key.cell];
        if (c.kind != .state or n.key.obj.type == .none) return null;
        const part = cx.rt.r.part(n.key.obj, c.class) orelse return null;
        return part[c.offset..][0..c.size];
    }

    const poison_byte: u8 = 0xaa;

    /// Puts a poisoned field's real bytes back.
    fn unpoison(cx: *Context, n: *Node) void {
        if (n.stash.len == 0) return;
        if (cx.fieldOf(n)) |f| {
            std.valgrind.memcheck.makeMemDefined(f);
            if (std.mem.allEqual(u8, f, poison_byte)) @memcpy(f, n.stash);
        }
        cx.txns.al.free(n.stash);
        n.stash = &.{};
    }

    fn unpoisonAll(cx: *Context) void {
        if (!cx.rt.poison_dirty) return;
        var it = cx.nodes.valueIterator();
        while (it.next()) |n| cx.unpoison(n.*);
    }

    /// Fills every dirty step output with the poison pattern (its bytes
    /// kept aside).
    fn poisonDirty(cx: *Context) Allocator.Error!void {
        var it = cx.nodes.valueIterator();
        while (it.next()) |np| {
            const n = np.*;
            if (!n.dirty or n.stash.len != 0 or n.job != null or n.staged) continue;
            if (cx.rt.cells.items[n.key.cell].writer == null) continue;
            const f = cx.fieldOf(n) orelse continue;
            n.stash = try cx.txns.al.dupe(u8, f);
            @memset(f, poison_byte);
            std.valgrind.memcheck.makeMemUndefined(f);
        }
    }

    /// Every `$state` field's bytes, as this safepoint leaves them.
    fn takeShadows(cx: *Context) Allocator.Error!void {
        var it = cx.nodes.valueIterator();
        while (it.next()) |np| {
            const n = np.*;
            const f = cx.fieldOf(n) orelse continue;
            if (n.shadow.len != f.len) {
                if (n.shadow.len > 0) cx.txns.al.free(n.shadow);
                n.shadow = &.{};
                n.shadow = try cx.txns.al.dupe(u8, f);
            } else @memcpy(n.shadow, f);
        }
    }

    /// A `$state` field written on purpose without propagating (what reads
    /// it is not marked): the write outside a transaction `check_writes`
    /// would otherwise report. For a host recording a value its steps
    /// already took into account.
    pub fn setQuiet(cx: *Context, obj: Obj, comptime C: type, comptime name: []const u8, value: @FieldType(C, name)) void {
        const p = cx.rt.r.partAs(C, obj) orelse @panic("gom4z: setQuiet on an object that is not a " ++ @typeName(C));
        @field(p, name) = value;
        const cid = cx.rt.r.idOf(C) orelse return;
        const cell = cx.rt.findCell(cid, name) orelse return;
        const n = cx.nodes.get(.{ .obj = obj, .cell = cell }) orelse return;
        if (n.shadow.len == @sizeOf(@FieldType(C, name))) @memcpy(n.shadow, std.mem.asBytes(&@field(p, name)));
    }

    /// `$state` fields changed since the last safepoint with no write
    /// logged: problems, and logged.
    fn checkOutsideWrites(cx: *Context, rec: *const txn.Record) Allocator.Error!void {
        var logged: std.AutoHashMapUnmanaged(Key, void) = .empty;
        defer logged.deinit(cx.txns.al);
        for (rec.writes) |w| {
            const c = cx.rt.offsets.get(.{ w.class, w.offset }) orelse continue;
            try logged.put(cx.txns.al, .{ .obj = w.obj, .cell = c }, {});
        }
        var destroyed: std.AutoHashMapUnmanaged(Obj, void) = .empty;
        defer destroyed.deinit(cx.txns.al);
        for (rec.changes) |c| switch (c) {
            .destroyed => |o| try destroyed.put(cx.txns.al, o, {}),
            else => {},
        };
        var it = cx.nodes.valueIterator();
        while (it.next()) |np| {
            const n = np.*;
            if (n.shadow.len == 0 or logged.contains(n.key) or destroyed.contains(n.key.obj)) continue;
            const f = cx.fieldOf(n) orelse continue;
            if (std.mem.eql(u8, f, n.shadow)) continue;
            if (measure.counting) cx.counts.outside_writes += 1;
            cx.problem(n.key, error.WrittenOutsideTransaction);
            var b: [160]u8 = undefined;
            std.log.scoped(.gom).warn("$state {s} changed outside a transaction (not propagated): write it with Txns.set", .{cx.cellName(n.key, &b)});
            // Reported only: a debug check never changes what runs (a
            // release build would not see it either).
            @memcpy(n.shadow, f);
        }
    }

    /// The dirty effects of one kind, in creation order: each runs (its
    /// last teardown first) if something it read changed.
    fn runEffects(cx: *Context, when: When) Allocator.Error!void {
        var due: std.ArrayList(*Node) = .empty;
        defer due.deinit(cx.txns.al);
        for (cx.due.items) |dk| {
            const n = cx.nodes.get(dk) orelse continue;
            const cell = cx.rt.cells.items[n.key.cell];
            if (cell.kind == .effect and cell.when == when and !cell.removed and n.dirty) try due.append(cx.txns.al, n);
        }
        std.mem.sort(*Node, due.items, {}, lessSeq);
        for (due.items) |n| {
            const cell = cx.rt.cells.items[n.key.cell];
            var any = !n.ran;
            for (n.deps.items) |d| {
                if (when == .post) cx.ensure(d);
                if (cx.nodes.get(d)) |dn| if (dn.changed_at > n.verified_at) {
                    any = true;
                };
            }
            if (any) cx.runEffect(n, cell, when == .pre) else {
                n.dirty = false;
                n.verified_at = cx.now();
            }
        }
    }

    fn runEffect(cx: *Context, n: *Node, cell: Cell, pre: bool) void {
        if (n.teardown) |t| {
            n.teardown = null;
            t.run(t.ctx);
        }
        cx.ranOne(null);
        var dyn: std.ArrayList(Key) = .empty;
        defer dyn.deinit(cx.txns.al);
        var ctx: Ctx = .{ .cx = cx, .key = n.key, .deps = &dyn, .no_pull = pre, .is_effect = true };
        const res = cell.effect.?(&ctx, n.key.obj);
        var declared: std.ArrayList(Key) = .empty;
        defer declared.deinit(cx.txns.al);
        cx.declaredDeps(n, &declared) catch {};
        var extra: std.ArrayList(Key) = .empty;
        for (dyn.items) |k| if (!hasKey(declared.items, k)) {
            extra.append(cx.txns.al, k) catch {};
        };
        n.dyn.deinit(cx.txns.al);
        n.dyn = extra;
        cx.wireStep(n) catch |e| cx.problem(n.key, e);
        n.dirty = false;
        n.ran = true;
        n.verified_at = cx.now();
        if (res) |td| {
            n.err = null;
            n.teardown = td;
            cx.note(.effect, n.key);
        } else |e| {
            n.err = e;
            cx.problem(n.key, e);
        }
    }

    fn rewire(cx: *Context, holder: Obj) Allocator.Error!void {
        const info = cx.objects.getPtr(holder) orelse return;
        for (info.keys.items) |c| if (cx.rt.cells.items[c].kind == .step) {
            const n = cx.nodes.get(.{ .obj = holder, .cell = c }) orelse continue;
            const before = try cx.txns.al.dupe(Key, n.deps.items);
            defer cx.txns.al.free(before);
            try cx.wireStep(n);
            // Reading other objects (or in another order): run again even
            // if nothing it now reads was written since it last ran.
            const same = before.len == n.deps.items.len and for (before, n.deps.items) |a, b| {
                if (!a.obj.eql(b.obj) or a.cell != b.cell) break false;
            } else true;
            if (!same) n.ran = false;
            n.dirty = true;
            cx.markDue(n);
            cx.markFrom(n);
        };
    }

    fn lessSeq(_: void, a: *Node, b: *Node) bool {
        return a.seq < b.seq;
    }

    /// Every dirty node an active subscriber observes (and what dirty
    /// post-update effects read), brought up to date: independent parts on
    /// separate threads when `threads` > 1, then the rest in creation
    /// order.
    fn pullObserved(cx: *Context) Allocator.Error!void {
        var want: std.ArrayList(*Node) = .empty;
        defer want.deinit(cx.txns.al);
        for (cx.due.items) |dk| {
            const n = cx.nodes.get(dk) orelse continue;
            if (!n.dirty) continue;
            const cell = cx.rt.cells.items[n.key.cell];
            if (cell.kind == .effect) {
                if (cell.when == .post and !cell.removed) for (n.deps.items) |d| if (cx.nodes.get(d)) |dn| if (dn.dirty) try want.append(cx.txns.al, dn);
            } else if (n.subscribers > 0) try want.append(cx.txns.al, n);
        }
        std.mem.sort(*Node, want.items, {}, lessSeq);
        const concurrently = threaded and cx.rt.threads > 1 and want.items.len > 1;
        if (!concurrently and (!measure.counting or want.items.len == 0)) {
            for (want.items) |n| cx.ensure(n.key);
            return;
        }
        const began = measure.now();
        var plan: Plan = .{};
        defer plan.deinit(cx.txns.al);
        cx.makePlan(&plan, want.items) catch |e| {
            // (Only to count: no memory for that is no reason to stop.)
            if (concurrently) return e;
            for (want.items) |n| cx.ensure(n.key);
            return;
        };
        if (measure.counting) {
            cx.update.groups = @intCast(plan.parts.items.len);
            for (plan.parts.items) |part| {
                var steps: u32 = 0;
                for (part.items) |n| steps += @intFromBool(cx.rt.cells.items[n.key.cell].kind != .state);
                cx.update.largest = @max(cx.update.largest, steps);
            }
            cx.update.planning = measure.now() -| began;
        }
        if (concurrently and plan.parts.items.len > 1) {
            try cx.concurrent(&plan);
            for (want.items) |n| cx.ensure(n.key);
            return;
        }
        // One at a time: a part's time is that of all in it somebody wants.
        for (want.items) |n| {
            const from = measure.now();
            cx.ensure(n.key);
            if (measure.timing and n.comp != no_comp) {
                const took = &plan.times.items[n.comp];
                took.* += measure.now() -| from;
                cx.update.slowest = @max(cx.update.slowest, took.*);
            }
        }
    }

    /// What an update has to work out: everything dirty upstream of what is
    /// wanted, upstream first, and its parts, which share no node.
    const Plan = struct {
        order: std.ArrayList(*Node) = .empty,
        parts: std.ArrayList(std.ArrayList(*Node)) = .empty,
        /// How long each part took (kept only where it is timed).
        times: std.ArrayList(u64) = .empty,

        fn deinit(p: *Plan, al: Allocator) void {
            for (p.order.items) |n| n.comp = no_comp;
            for (p.parts.items) |*x| x.deinit(al);
            p.parts.deinit(al);
            p.order.deinit(al);
            p.times.deinit(al);
        }
    };

    fn visit(cx: *Context, n: *Node, seen: *std.AutoHashMapUnmanaged(*Node, u8), order: *std.ArrayList(*Node)) Allocator.Error!void {
        if (!n.dirty or cx.rt.cells.items[n.key.cell].kind == .effect) return;
        const g = try seen.getOrPut(cx.txns.al, n);
        if (g.found_existing) return; // done, or on the path (a loop: left to the serial pass)
        g.value_ptr.* = 1;
        for (n.deps.items) |d| if (cx.nodes.get(d)) |dn| try cx.visit(dn, seen, order);
        seen.putAssumeCapacity(n, 2);
        n.order = @intCast(order.items.len);
        try order.append(cx.txns.al, n);
    }

    fn find(parent: []u32, i: u32) u32 {
        var x = i;
        while (parent[x] != x) {
            parent[x] = parent[parent[x]];
            x = parent[x];
        }
        return x;
    }

    fn makePlan(cx: *Context, plan: *Plan, roots: []const *Node) Allocator.Error!void {
        const al = cx.txns.al;
        var seen: std.AutoHashMapUnmanaged(*Node, u8) = .empty;
        defer seen.deinit(al);
        for (roots) |n| try cx.visit(n, &seen, &plan.order);
        const order = plan.order.items;
        const parent = try al.alloc(u32, order.len);
        defer al.free(parent);
        for (parent, 0..) |*p, i| p.* = @intCast(i);
        for (order, 0..) |n, i| for (n.deps.items) |d| if (cx.nodes.get(d)) |dn| if ((seen.get(dn) orelse 0) == 2) {
            const a = find(parent, @intCast(i));
            const b = find(parent, dn.order);
            if (a != b) parent[@max(a, b)] = @min(a, b);
        };
        // Parts, numbered by their first node in order.
        const index = try al.alloc(u32, order.len);
        defer al.free(index);
        @memset(index, no_comp);
        for (order, 0..) |n, i| {
            const root = find(parent, @intCast(i));
            if (index[root] == no_comp) {
                index[root] = @intCast(plan.parts.items.len);
                try plan.parts.append(al, .empty);
                if (measure.timing) try plan.times.append(al, 0);
            }
            n.comp = index[root];
            try plan.parts.items[index[root]].append(al, n);
        }
    }

    /// Runs the parts of a plan on several threads, and waits for all of
    /// them (the rendezvous). What a worker could not run (it read something
    /// of another part, or not yet up to date) is then run serially.
    fn concurrent(cx: *Context, plan: *const Plan) Allocator.Error!void {
        const parts = plan.parts.items;
        const nw = @min(cx.rt.threads, parts.len);
        var next: std.atomic.Value(usize) = .init(0);
        const workers = try cx.txns.al.alloc(Worker, nw);
        defer {
            for (workers) |*w| w.deinit(cx.txns.al);
            cx.txns.al.free(workers);
        }
        for (workers) |*w| w.* = .{ .cx = cx, .parts = parts, .next = &next };
        const threads = try cx.txns.al.alloc(?*Taken, nw);
        defer cx.txns.al.free(threads);
        @memset(threads, null);
        const lender = cx.rt.lender;
        for (threads[1..], workers[1..]) |*t, *w| {
            t.* = lender.take(lender.ctx, .{ .kind = .propagation, .run = work, .data = w });
            if (t.* == null) break; // the others share its part
            if (measure.counting) cx.update.threads += 1;
        }
        work(&workers[0]);
        const done = measure.now();
        for (threads) |t| if (t) |th| lender.release(lender.ctx, th); // the rendezvous
        if (measure.timing) cx.update.waiting = measure.now() -| done;

        // Applied in order, on this thread: recorded dependencies, the
        // trace and problems, then what must run serially.
        var retry: std.ArrayList(*Node) = .empty;
        defer retry.deinit(cx.txns.al);
        var trace: std.ArrayList(struct { order: u32, e: TraceEntry }) = .empty;
        defer trace.deinit(cx.txns.al);
        var probs: std.ArrayList(struct { order: u32, p: Problem }) = .empty;
        defer probs.deinit(cx.txns.al);
        for (workers) |*w| {
            if (measure.counting) {
                cx.counts.runs += w.runs;
                cx.update.redone += @intCast(w.retry.items.len);
                cx.update.slowest = @max(cx.update.slowest, w.slowest);
            }
            for (w.deps.items) |*d| cx.setDeps(d.n, &d.deps) catch {};
            for (w.rewire.items) |n| cx.wireStep(n) catch {};
            try retry.appendSlice(cx.txns.al, w.retry.items);
            for (w.trace.items) |t| try trace.append(cx.txns.al, .{ .order = t.order, .e = t.e });
            for (w.problems.items) |p| try probs.append(cx.txns.al, .{ .order = p.order, .p = p.p });
        }
        const T = @TypeOf(trace.items[0]);
        std.mem.sort(T, trace.items, {}, struct {
            fn f(_: void, a: T, b: T) bool {
                return a.order < b.order;
            }
        }.f);
        for (trace.items) |t| try cx.trace.append(cx.txns.al, t.e);
        const P = @TypeOf(probs.items[0]);
        std.mem.sort(P, probs.items, {}, struct {
            fn f(_: void, a: P, b: P) bool {
                return a.order < b.order;
            }
        }.f);
        for (probs.items) |p| try cx.problems.append(cx.txns.al, p.p);
        std.mem.sort(*Node, retry.items, {}, struct {
            fn f(_: void, a: *Node, b: *Node) bool {
                return a.order < b.order;
            }
        }.f);
        for (retry.items) |n| cx.ensure(n.key);
    }

    fn work(data: *anyopaque) void {
        const w: *Worker = @ptrCast(@alignCast(data));
        const cx = w.cx;
        while (true) {
            const i = w.next.fetchAdd(1, .acq_rel);
            if (i >= w.parts.len) return;
            const began = measure.now();
            defer if (measure.timing) {
                w.slowest = @max(w.slowest, measure.now() -| began);
            };
            nodes: for (w.parts[i].items) |n| {
                w.at = n.order;
                if (!n.dirty) continue;
                var any = !n.ran;
                for (n.deps.items) |d| if (cx.nodes.get(d)) |dn| {
                    if (dn.dirty) {
                        w.retry.append(cx.txns.al, n) catch {};
                        continue :nodes;
                    }
                    if (dn.changed_at > n.verified_at) any = true;
                };
                const cell = cx.rt.cells.items[n.key.cell];
                switch (cell.kind) {
                    .state => n.dirty = false,
                    .derived, .step => {
                        if (!any) {
                            n.dirty = false;
                            n.verified_at = cx.now();
                            continue;
                        }
                        const ok = if (cell.kind == .derived) cx.runDerived(n, cell, w) else cx.runStep(n, cell, w);
                        if (!ok) w.retry.append(cx.txns.al, n) catch {};
                    },
                    .effect, .handler, .source => {},
                }
            }
        }
    }

    // ---------------------------------------------------- deferred steps

    fn startDeferred(cx: *Context, n: *Node, cell: Cell, w: ?*Worker) bool {
        if (n.job != null) {
            // Still running: its result is checked against its inputs when
            // it arrives.
            n.dirty = false;
            return true;
        }
        var dyn: std.ArrayList(Key) = .empty;
        defer dyn.deinit(cx.txns.al);
        var ctx: Ctx = .{ .cx = cx, .key = n.key, .deps = &dyn, .worker = w };
        const at = cx.now();
        const data = cell.deferred.?.prepare(&ctx, n.key.obj) catch |e| {
            if (e == error.Conflict and w != null) return false;
            cx.recordDyn(n, dyn.items, w);
            n.dirty = false;
            n.ran = true;
            n.err = e;
            cx.problemIn(w, n.key, e);
            return true;
        };
        cx.ranOne(w);
        cx.recordDyn(n, dyn.items, w);
        n.dirty = false;
        n.ran = true;
        n.verified_at = at;
        const job = cx.txns.al.create(DeferredJob) catch {
            cell.deferred.?.free(cx.txns.al, data);
            cx.problemIn(w, n.key, error.OutOfMemory);
            return true;
        };
        job.* = .{ .data = data, .prepared_at = at, .compute = cell.deferred.?.compute };
        const lender = cx.rt.lender;
        if (threaded) job.thread = lender.take(lender.ctx, .{ .kind = .deferred, .run = DeferredJob.main, .data = job });
        if (job.thread == null) DeferredJob.main(job); // no thread: computed here
        n.job = job;
        cx.noteIn(w, .ran, n.key);
        return true;
    }

    fn releaseThread(cx: *Context, job: *DeferredJob) void {
        const t = job.thread orelse return;
        job.thread = null;
        cx.rt.lender.release(cx.rt.lender.ctx, t);
    }

    fn dropJob(cx: *Context, n: *Node) void {
        const job = n.job orelse return;
        cx.releaseThread(job);
        cx.rt.cells.items[n.key.cell].deferred.?.free(cx.txns.al, job.data);
        cx.txns.al.destroy(job);
        n.job = null;
    }

    /// Whether `key` (a deferred step, or a field one writes) is waiting
    /// for a result.
    pub fn isPending(cx: *const Context, key: Key) bool {
        const n = cx.nodes.get(key) orelse return false;
        if (n.job != null) return true;
        const w = cx.rt.cells.items[key.cell].writer orelse return false;
        const sn = cx.nodes.get(.{ .obj = key.obj, .cell = w }) orelse return false;
        return sn.job != null;
    }

    /// Commits the deferred results that have arrived (call it from the
    /// host's loop, outside a transaction): in a transaction of the layer's
    /// own, each result whose inputs have not changed since it was
    /// prepared is written and propagates; a stale one is dropped and its
    /// step runs again if observed. Returns how many arrived.
    pub fn poll(cx: *Context) usize {
        cx.quiet();
        var ready: std.ArrayList(*Node) = .empty;
        defer ready.deinit(cx.txns.al);
        var it = cx.nodes.valueIterator();
        while (it.next()) |np| if (np.*.job) |j| if (j.done.load(.acquire)) ready.append(cx.txns.al, np.*) catch {};
        if (ready.items.len == 0) return 0;
        std.mem.sort(*Node, ready.items, {}, lessSeq);
        cx.txns.begin();
        for (ready.items) |n| {
            const job = n.job.?;
            cx.releaseThread(job);
            var stale = false;
            for (n.deps.items) |d| if (cx.nodes.get(d)) |dn| if (dn.changed_at > job.prepared_at) {
                stale = true;
            };
            const cell = cx.rt.cells.items[n.key.cell];
            if (stale) {
                cx.dropJob(n);
                n.dirty = true;
                cx.markDue(n);
                cx.markFrom(n);
                continue;
            }
            var staged: std.ArrayList(Staged) = .empty;
            defer {
                for (staged.items) |x| cx.txns.al.free(x.bytes);
                staged.deinit(cx.txns.al);
            }
            var ctx: Ctx = .{ .cx = cx, .key = n.key, .staged = &staged, .allowed = cell.writes };
            if (cell.deferred.?.commit(&ctx, n.key.obj, job.data)) |_| {
                cx.applyStaged(n.key.obj, staged.items, null);
            } else |e| {
                n.err = e;
                cx.problem(n.key, e);
            }
            cx.dropJob(n);
        }
        cx.txns.end();
        return ready.items.len;
    }

    /// Waits for every deferred step in flight and commits them, until none
    /// is left (tests, saving, export).
    pub fn settled(cx: *Context) void {
        while (true) {
            var any = false;
            var it = cx.nodes.valueIterator();
            while (it.next()) |np| if (np.*.job) |j| {
                any = true;
                if (threaded) while (!j.done.load(.acquire)) std.Thread.yield() catch {};
            };
            if (!any) return;
            _ = cx.poll();
        }
    }

    // ------------------------------------------------------ idle settling

    fn freeStaged(al: Allocator, l: *std.ArrayList(Staged)) void {
        for (l.items) |x| al.free(x.bytes);
        l.deinit(al);
    }

    fn anyDiffers(cx: *Context, obj: Obj, staged: []const Staged) bool {
        for (staged) |x| if (cx.nodes.get(.{ .obj = obj, .cell = x.cell })) |n| cx.unpoison(n);
        for (staged) |x| {
            const wc = cx.rt.cells.items[x.cell];
            const part = cx.rt.r.part(obj, wc.class) orelse continue;
            if (!wc.eql(part[wc.offset..][0..wc.size], x.bytes)) return true;
        }
        return false;
    }

    fn writerStaged(cx: *const Context, key: Key) bool {
        const w = cx.rt.cells.items[key.cell].writer orelse return false;
        const sn = cx.nodes.get(.{ .obj = key.obj, .cell = w }) orelse return false;
        return sn.staged;
    }

    fn dropStaged(cx: *Context, n: *Node) void {
        var i: usize = 0;
        while (i < cx.staged_results.items.len) {
            if (cx.staged_results.items[i].n == n) {
                var x = cx.staged_results.orderedRemove(i);
                freeStaged(cx.txns.al, &x.writes);
            } else i += 1;
        }
        n.staged = false;
    }

    /// The settler's staged writes, at a safepoint: each written if what
    /// its step read has not changed since, else dropped (the step is
    /// dirty again already: the push that changed its input marked it).
    fn publishStaged(cx: *Context) void {
        const list = cx.staged_results.items;
        defer cx.staged_results.clearRetainingCapacity();
        for (list) |*x| {
            defer freeStaged(cx.txns.al, &x.writes);
            x.n.staged = false;
            var stale = x.n.dirty;
            for (x.n.deps.items) |d| if (cx.nodes.get(d)) |dn| if (dn.changed_at > x.at) {
                stale = true;
            };
            if (stale) {
                x.n.dirty = true;
                cx.markDue(x.n);
                continue;
            }
            cx.applyStaged(x.n.key.obj, x.writes.items, null);
        }
    }

    /// The dirty node nobody observes most likely to be read next: by hint,
    /// then creation order.
    fn nextToSettle(cx: *Context) ?*Node {
        var best: ?*Node = null;
        var best_p: u32 = 0;
        var it = cx.nodes.valueIterator();
        while (it.next()) |np| {
            const n = np.*;
            if (!n.dirty or n.subscribers > 0 or n.staged or n.job != null) continue;
            const cell = cx.rt.cells.items[n.key.cell];
            if (cell.kind != .derived and cell.kind != .step) continue;
            if (cell.deferred != null or cx.settle_skip.contains(n)) continue;
            const p = cx.hints.get(n.key.obj) orelse 0;
            if (best == null or p > best_p or (p == best_p and n.seq < best.?.seq)) {
                best = n;
                best_p = p;
            }
        }
        return best;
    }

    // ---------------------------------------------------- introspection

    pub fn cellName(cx: *const Context, key: Key, buf: []u8) []const u8 {
        const c = cx.rt.cells.items[key.cell];
        var tb: [128]u8 = undefined;
        const tn = cx.rt.r.qualifiedName(c.class, &tb);
        return std.fmt.bufPrint(buf, "{s}#{d}.{s}", .{ tn, cx.objSeq(key.obj), c.name }) catch buf[0..0];
    }

    fn objSeq(cx: *const Context, obj: Obj) u64 {
        return if (cx.objects.get(obj)) |o| o.seq else 0;
    }

    fn sortedNodes(cx: *Context) Allocator.Error!std.ArrayList(*Node) {
        var all: std.ArrayList(*Node) = .empty;
        var it = cx.nodes.valueIterator();
        while (it.next()) |n| try all.append(cx.txns.al, n.*);
        std.mem.sort(*Node, all.items, {}, lessSeq);
        return all;
    }

    /// The object-level graph as text: each node, its state, and what it
    /// reads (upstream).
    pub fn dump(cx: *Context, w: *std.Io.Writer) !void {
        cx.quiet();
        var all = try cx.sortedNodes();
        defer all.deinit(cx.txns.al);
        var a: [192]u8 = undefined;
        var b: [192]u8 = undefined;
        for (all.items) |n| {
            try w.print("{s} [{s}{s}{s}]", .{
                cx.cellName(n.key, &a),
                @tagName(cx.rt.cells.items[n.key.cell].kind),
                if (n.dirty) ", dirty" else "",
                if (n.subscribers > 0) ", observed" else "",
            });
            if (n.deps.items.len > 0) {
                try w.writeAll(" <-");
                for (n.deps.items) |d| try w.print(" {s}", .{cx.cellName(d, &b)});
            }
            try w.writeAll("\n");
        }
    }

    /// The object-level graph for Graphviz: edges point downstream.
    pub fn dumpDot(cx: *Context, w: *std.Io.Writer) !void {
        var all = try cx.sortedNodes();
        defer all.deinit(cx.txns.al);
        var a: [192]u8 = undefined;
        var b: [192]u8 = undefined;
        try w.writeAll("digraph gom {\n");
        for (all.items) |n| {
            try w.print("  \"{s}\"{s};\n", .{ cx.cellName(n.key, &a), if (n.dirty) " [style=dashed]" else "" });
            for (n.deps.items) |d| try w.print("  \"{s}\" -> \"{s}\";\n", .{ cx.cellName(d, &b), cx.cellName(n.key, &a) });
        }
        try w.writeAll("}\n");
    }

    /// Debug: the number of steps whose recorded upstream differs from a
    /// fresh walk of their declarations and references.
    pub fn check(cx: *Context) Allocator.Error!usize {
        var bad: usize = 0;
        var it = cx.nodes.valueIterator();
        while (it.next()) |np| {
            const n = np.*;
            if (cx.rt.cells.items[n.key.cell].kind != .step) continue;
            var fresh: std.ArrayList(Key) = .empty;
            defer fresh.deinit(cx.txns.al);
            try cx.staticDeps(n, &fresh);
            if (fresh.items.len != n.deps.items.len) {
                bad += 1;
                continue;
            }
            for (fresh.items) |k| if (!hasKey(n.deps.items, k)) {
                bad += 1;
                break;
            };
        }
        return bad;
    }

    /// Takes the settler off this context, at the end of the node it is on
    /// (it comes back at the next `idle`). Every call on the host's side
    /// does this first.
    pub fn quiet(cx: *Context) void {
        const s = &cx.rt.settler;
        if (s.of.load(.acquire) != cx) return;
        s.put(cx, null);
    }

    /// The host is idle (no transaction pending, no input for a while):
    /// settling may run until the next call on the host's side.
    pub fn idle(cx: *Context) void {
        if (!threaded) return;
        const s = &cx.rt.settler;
        if (s.thread == null) return;
        cx.quiet();
        cx.publishSettled();
        s.put(null, cx);
        _ = s.wake.fetchAdd(1, .acq_rel);
        s.io.?.futexWake(u32, &s.wake.raw, 1);
    }

    /// Publishes what was settled last time, as a transaction of the
    /// layer's own (it may make more to settle).
    fn publishSettled(cx: *Context) void {
        if (cx.staged_results.items.len > 0) {
            cx.txns.begin();
            cx.txns.end();
        }
        cx.settle_skip.clearRetainingCapacity();
    }

    /// Idle settling without the settler's thread: on the calling thread,
    /// outside a transaction, `most` nodes at the most, so that a page can
    /// do a little between frames. What it settled is published first thing
    /// the next time, as `idle` does. How many it did; 0: nothing is left,
    /// or the policy says no.
    pub fn settle(cx: *Context, most: u32) u32 {
        std.debug.assert(!cx.txns.isOpen() and cx.rt.settler.thread == null);
        cx.publishSettled();
        var n: u32 = 0;
        while (n < most) : (n += 1) {
            if (cx.rt.settler.policy) |p| if (!p.allow(p.ctx)) break;
            if (!cx.settleOne()) break;
        }
        return n;
    }

    /// Waits until the settler has finished with the last `idle` (tests).
    pub fn waitIdle(cx: *Context) void {
        if (!threaded) return;
        const s = &cx.rt.settler;
        if (s.thread == null) return;
        while (s.done.load(.acquire) != s.wake.load(.acquire)) std.Thread.yield() catch {};
    }

    /// Settles `obj`'s dirty values before others' (higher first): views in
    /// hidden tabs, recent contexts, what an autosave will need.
    pub fn hint(cx: *Context, obj: Obj, priority: u32) Allocator.Error!void {
        cx.quiet();
        if (priority == 0) {
            _ = cx.hints.remove(obj);
        } else try cx.hints.put(cx.txns.al, obj, priority);
    }

    /// The settler's: one node brought up to date; false: none is left.
    fn settleOne(cx: *Context) bool {
        const n = cx.nextToSettle() orelse return false;
        cx.settling = true;
        cx.ensure(n.key);
        cx.settling = false;
        if (n.dirty) {
            cx.settle_skip.put(cx.txns.al, n, {}) catch return false;
        } else if (measure.counting) {
            cx.counts.settled += 1;
        }
        return true;
    }
};

// ----------------------------------------------------------------- tests

const testing = std.testing;

const Cellar = struct {
    pub const _class = .{};
    pub const _react = .{
        .state = .{ "a", "b" },
        .derived = .{ .sum = sum, .double = double },
    };
    a: i64 = 0,
    b: i64 = 0,
    label: u8 = 0,

    var sums: usize = 0;
    fn sum(c: *Ctx, s: *Cellar) anyerror!i64 {
        _ = s;
        sums += 1;
        return (try c.get(c.self(), Cellar, "a")) + (try c.get(c.self(), Cellar, "b"));
    }
    fn double(c: *Ctx, _: *Cellar) anyerror!i64 {
        return 2 * try c.get(c.self(), Cellar, "sum");
    }
};

const Sheet = struct {
    pub const _class = .{};
    pub const _react = .{ .state = .{ "input", "values" } };
    input: i64 = 0,
    /// Computed by the step `sheet.calc`: input plus each source's values.
    values: i64 = 0,
    sources: []model.Ref(Sheet) = &.{},
};

fn calcSheet(c: *Ctx, s: *Sheet) anyerror!void {
    var total = try c.get(c.self(), Sheet, "input");
    for (s.sources) |src| if (src.obj()) |o| {
        total += try c.get(o, Sheet, "values");
    };
    try c.set(Sheet, "values", total);
}

const Fixture = struct {
    r: Registry = .{},
    rt: React = undefined,
    cx: Context = undefined,

    fn init(f: *Fixture, comptime classes: anytype) !void {
        const al = testing.allocator;
        try model.Static(classes).register(&f.r);
        f.r.structure_guard = true;
        f.rt = .{ .r = &f.r, .al = al };
        f.cx = .init(&f.rt, al);
    }

    fn deinit(f: *Fixture) void {
        f.cx.deinit();
        f.rt.deinit();
        f.r.deinit(testing.allocator);
    }
};

test "react: derived values are memoized, pulled when read, cut off when unchanged" {
    var f: Fixture = .{};
    try f.init(.{Cellar});
    defer f.deinit();
    try f.rt.register(Cellar);
    const cx = &f.cx;

    f.cx.txns.begin();
    const o = try f.cx.txns.createAs(Cellar);
    try cx.set(o, Cellar, "a", 2);
    try cx.set(o, Cellar, "b", 3);
    f.cx.txns.end();

    Cellar.sums = 0;
    try testing.expectEqual(@as(i64, 10), try cx.get(o, Cellar, "double"));
    try testing.expectEqual(@as(i64, 5), try cx.get(o, Cellar, "sum"));
    try testing.expectEqual(@as(usize, 1), Cellar.sums); // memoized

    // Nothing observes it: a write only marks it dirty.
    f.cx.txns.begin();
    try cx.set(o, Cellar, "a", 4);
    f.cx.txns.end();
    try testing.expectEqual(@as(usize, 1), Cellar.sums);
    try testing.expect(cx.isDirty(cx.keyOf(o, Cellar, "double").?));
    try testing.expectEqual(@as(i64, 14), try cx.get(o, Cellar, "double"));
    try testing.expectEqual(@as(usize, 2), Cellar.sums);

    // A change that leaves the sum the same stops at it: double is not run.
    const runs = cx.counts.runs;
    f.cx.txns.begin();
    try cx.set(o, Cellar, "a", 3);
    try cx.set(o, Cellar, "b", 4);
    f.cx.txns.end();
    try testing.expectEqual(@as(i64, 14), try cx.get(o, Cellar, "double"));
    try testing.expectEqual(runs + 1, cx.counts.runs);

    // Subscribed: recomputed at the transaction's end.
    const sub = try cx.subscribe(o, Cellar, "double");
    f.cx.txns.begin();
    try cx.set(o, Cellar, "b", 10);
    f.cx.txns.end();
    try testing.expect(!cx.isDirty(sub.key));
    try testing.expectEqual(@as(usize, 4), Cellar.sums);
    cx.unsubscribe(sub);

    f.cx.txns.begin();
    try f.cx.txns.destroy(o);
    f.cx.txns.end();
}

test "react: steps chain state through references, in order, cut off when unchanged" {
    var f: Fixture = .{};
    try f.init(.{Sheet});
    defer f.deinit();
    try f.rt.register(Sheet);
    const rt = &f.rt;
    const cx = &f.cx;
    _ = try rt.step(.{ .name = "sheet.calc", .on = Sheet, .reads = .{"input"}, .via = .{.{ "sources", Sheet, "values" }}, .writes = .{"values"}, .run = calcSheet });

    // a <- b <- c (c reads b's values, b reads a's).
    f.cx.txns.begin();
    const a = try f.cx.txns.createAs(Sheet);
    const b = try f.cx.txns.createAs(Sheet);
    const c = try f.cx.txns.createAs(Sheet);
    var bsrc = [_]model.Ref(Sheet){.of(a)};
    var csrc = [_]model.Ref(Sheet){.of(b)};
    f.r.partAs(Sheet, b).?.sources = &bsrc;
    f.r.partAs(Sheet, c).?.sources = &csrc;
    try cx.set(a, Sheet, "input", 1);
    try cx.set(b, Sheet, "input", 10);
    try cx.set(c, Sheet, "input", 100);
    f.cx.txns.end();
    // References set by hand before the objects were taken in: wired at
    // the end of the transaction that made them.
    try testing.expectEqual(@as(usize, 0), try cx.check());

    const sub = try cx.subscribe(c, Sheet, "values");
    f.cx.txns.begin();
    try cx.set(a, Sheet, "input", 2);
    f.cx.txns.end();
    try testing.expectEqual(@as(i64, 112), f.r.partAs(Sheet, c).?.values);
    try testing.expectEqual(@as(i64, 12), f.r.partAs(Sheet, b).?.values);

    // Writing a step's field directly is refused.
    f.cx.txns.begin();
    try testing.expectError(error.WrittenByStep, cx.set(a, Sheet, "values", 1));
    f.cx.txns.end();

    // A loop between objects: a reads c. Flagged, values written so far stand.
    var asrc = [_]model.Ref(Sheet){.of(c)};
    f.cx.txns.begin();
    f.r.partAs(Sheet, a).?.sources = &asrc;
    try f.cx.txns.setRef(a, asrc[0].slot(), c); // logged: a's step is wired again
    try cx.set(a, Sheet, "input", 3);
    f.cx.txns.end();
    var cycles: usize = 0;
    for (cx.problems.items) |p| if (p.err == error.Cycle) {
        cycles += 1;
    };
    try testing.expect(cycles > 0);
    cx.unsubscribe(sub);

    var buf: [4096]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try cx.dump(&w);
    try testing.expect(std.mem.indexOf(u8, w.buffered(), "sheet.calc") != null);

    f.cx.txns.begin();
    f.r.partAs(Sheet, a).?.sources = &.{};
    f.r.partAs(Sheet, b).?.sources = &.{};
    f.r.partAs(Sheet, c).?.sources = &.{};
    try f.cx.txns.destroy(a);
    try f.cx.txns.destroy(b);
    try f.cx.txns.destroy(c);
    f.cx.txns.end();
}

const Pair = struct {
    pub const _class = .{};
    pub const _react = .{ .state = .{ "x", "y", "z" } };
    x: i64 = 0,
    y: i64 = 0,
    z: i64 = 0,
};

fn xToY(c: *Ctx, p: *Pair) anyerror!void {
    try c.set(Pair, "y", p.x);
}
fn yToX(c: *Ctx, p: *Pair) anyerror!void {
    try c.set(Pair, "x", p.y);
}
fn yToZ(c: *Ctx, p: *Pair) anyerror!void {
    try c.set(Pair, "z", p.y);
}

test "react: steps refused when they would loop, write twice or read their own writes" {
    var f: Fixture = .{};
    try f.init(.{Pair});
    defer f.deinit();
    try f.rt.register(Pair);
    const rt = &f.rt;
    const cx = &f.cx;
    const s1 = try rt.step(.{ .name = "x>y", .on = Pair, .reads = .{"x"}, .writes = .{"y"}, .run = xToY });
    _ = s1;
    try testing.expectError(error.Cycle, rt.step(.{ .name = "y>x", .on = Pair, .reads = .{"y"}, .writes = .{"x"}, .run = yToX }));
    try testing.expectError(error.SecondWriter, rt.step(.{ .name = "x>y again", .on = Pair, .reads = .{"x"}, .writes = .{"y"}, .run = xToY }));
    try testing.expectError(error.ReadsOwnWrites, rt.step(.{ .name = "z>z", .on = Pair, .reads = .{"z"}, .writes = .{"z"}, .run = yToZ }));
    _ = try rt.step(.{ .name = "y>z", .on = Pair, .reads = .{"y"}, .writes = .{"z"}, .run = yToZ });
    var names: [4][]const u8 = undefined;
    const order = rt.stepNames(&names);
    try testing.expectEqualStrings("x>y", order[0]);
    try testing.expectEqualStrings("y>z", order[1]);

    f.cx.txns.begin();
    const p = try f.cx.txns.createAs(Pair);
    try cx.set(p, Pair, "x", 7);
    f.cx.txns.end();
    try testing.expectEqual(@as(i64, 7), try cx.get(p, Pair, "z"));
    f.cx.txns.begin();
    try f.cx.txns.destroy(p);
    f.cx.txns.end();
}

const Gauge = struct {
    pub const _class = .{};
    pub const _react = .{ .state = .{"level"}, .derived = .{ .shown = shown } };
    level: i64 = 0,

    fn shown(c: *Ctx, _: *Gauge) anyerror!i64 {
        return 10 * try c.get(c.self(), Gauge, "level");
    }

    var seen_post: [8]i64 = @splat(0);
    var n_post: usize = 0;
    var seen_pre: [8]i64 = @splat(0);
    var n_pre: usize = 0;
    var teardowns: usize = 0;
    var root_runs: usize = 0;

    fn drop(_: ?*anyopaque) void {
        teardowns += 1;
    }
    fn post(c: *Ctx, _: *Gauge) anyerror!?Teardown {
        const v = try c.get(c.self(), Gauge, "shown");
        seen_post[n_post] = v;
        n_post += 1;
        // Too high: ask for an action that brings it back (effects never
        // write state themselves).
        if (v > 500) {
            clamp_obj = c.self();
            try c.dispatch(.{ .run = clamp });
        }
        return .{ .run = drop };
    }
    fn pre(c: *Ctx, _: *Gauge) anyerror!?Teardown {
        _ = try c.get(c.self(), Gauge, "level"); // the dependency
        seen_pre[n_pre] = c.peek(c.self(), Gauge, "shown") catch -1;
        n_pre += 1;
        return null;
    }
    var clamp_obj: Obj = undefined;
    fn clamp(_: ?*anyopaque, t: *Txns) anyerror!void {
        try t.set(clamp_obj, Gauge, "level", 50);
    }
    fn whole(_: *Ctx) anyerror!?Teardown {
        root_runs += 1;
        return null;
    }
};

test "react: effects run before and after propagation, tear down, queue actions instead of writing" {
    var f: Fixture = .{};
    try f.init(.{Gauge});
    defer f.deinit();
    try f.rt.register(Gauge);
    const rt = &f.rt;
    const cx = &f.cx;
    const post = try rt.effect(.{ .name = "gauge.redraw", .on = Gauge, .run = Gauge.post });
    _ = try rt.effect(.{ .name = "gauge.before", .on = Gauge, .when = .pre, .run = Gauge.pre });
    _ = try rt.effect(.{ .name = "model.changed", .run = Gauge.whole });

    f.cx.txns.begin();
    const g = try f.cx.txns.createAs(Gauge);
    try cx.set(g, Gauge, "level", 3);
    f.cx.txns.end();
    // First run of each at the end of the transaction that made it.
    try testing.expectEqual(@as(usize, 1), Gauge.n_post);
    try testing.expectEqual(@as(i64, 30), Gauge.seen_post[0]);
    try testing.expectEqual(@as(usize, 1), Gauge.root_runs);

    f.cx.txns.begin();
    try cx.set(g, Gauge, "level", 4);
    f.cx.txns.end();
    // Post: the settled value, after its last teardown.
    try testing.expectEqual(@as(i64, 40), Gauge.seen_post[1]);
    try testing.expectEqual(@as(usize, 1), Gauge.teardowns);
    // Pre: ran before propagation, so it saw the derived value as it was.
    try testing.expectEqual(@as(i64, 30), Gauge.seen_pre[Gauge.n_pre - 1]);

    // An effect asking for an action: it runs after, in its own
    // transaction, and the effect sees its result.
    f.cx.txns.begin();
    try cx.set(g, Gauge, "level", 99);
    f.cx.txns.end();
    try testing.expectEqual(@as(i64, 990), Gauge.seen_post[2]);
    try testing.expectEqual(@as(i64, 500), Gauge.seen_post[3]);
    try testing.expectEqual(@as(i64, 50), f.r.partAs(Gauge, g).?.level);

    // Removing the effect tears it down; destroying the object too.
    const before = Gauge.teardowns;
    rt.remove(post);
    try cx.refresh();
    try testing.expectEqual(before + 1, Gauge.teardowns);
    f.cx.txns.begin();
    try cx.set(g, Gauge, "level", 5);
    try f.cx.txns.destroy(g);
    f.cx.txns.end();
    try testing.expectEqual(@as(usize, 4), Gauge.n_post);
}

test "react: independent parts propagate on separate threads, the end waits for all, results as if serial" {
    if (!threaded) return error.SkipZigTest;
    var f: Fixture = .{};
    try f.init(.{Sheet});
    defer f.deinit();
    try f.rt.register(Sheet);
    const rt = &f.rt;
    const cx = &f.cx;
    rt.threads = 4;
    _ = try rt.step(.{ .name = "sheet.calc", .on = Sheet, .reads = .{"input"}, .via = .{.{ "sources", Sheet, "values" }}, .writes = .{"values"}, .run = calcSheet });

    // Eight chains a <- b <- c, independent of each other.
    const chains = 8;
    var objs: [chains][3]Obj = undefined;
    var refs: [chains][2][1]model.Ref(Sheet) = undefined;
    f.cx.txns.begin();
    for (0..chains) |i| {
        for (0..3) |j| objs[i][j] = try f.cx.txns.createAs(Sheet);
        for (0..2) |j| {
            refs[i][j] = .{.of(objs[i][j])};
            f.r.partAs(Sheet, objs[i][j + 1]).?.sources = &refs[i][j];
        }
    }
    f.cx.txns.end();
    var subs: [chains]Sub = undefined;
    for (0..chains) |i| subs[i] = try cx.subscribe(objs[i][2], Sheet, "values");

    f.cx.txns.begin();
    for (0..chains) |i| for (0..3) |j| try cx.set(objs[i][j], Sheet, "input", @intCast(i * 100 + j));
    f.cx.txns.end();
    try testing.expectEqual(@as(u32, chains), cx.counts.last.groups);
    for (0..chains) |i| {
        const base: i64 = @intCast(i * 100);
        try testing.expectEqual(3 * base + 3, f.r.partAs(Sheet, objs[i][2]).?.values);
        try testing.expect(!cx.isDirty(subs[i].key));
    }
    try testing.expectEqual(@as(usize, 0), try cx.check());

    // The same done serially gives the same values and the same trace.
    var traced: std.ArrayList(TraceEntry) = .empty;
    defer traced.deinit(testing.allocator);
    f.cx.txns.begin();
    for (0..chains) |i| try cx.set(objs[i][0], Sheet, "input", 7);
    f.cx.txns.end();
    try traced.appendSlice(testing.allocator, cx.trace.items);
    var par: [chains]i64 = undefined;
    for (0..chains) |i| par[i] = f.r.partAs(Sheet, objs[i][2]).?.values;
    rt.threads = 1;
    f.cx.txns.begin();
    for (0..chains) |i| try cx.set(objs[i][0], Sheet, "input", 6);
    f.cx.txns.end();
    f.cx.txns.begin();
    for (0..chains) |i| try cx.set(objs[i][0], Sheet, "input", 7);
    f.cx.txns.end();
    for (0..chains) |i| try testing.expectEqual(par[i], f.r.partAs(Sheet, objs[i][2]).?.values);
    try testing.expectEqual(traced.items.len, cx.trace.items.len);

    f.cx.txns.begin();
    for (0..chains) |i| for (0..3) |j| {
        f.r.partAs(Sheet, objs[i][j]).?.sources = &.{};
        try f.cx.txns.destroy(objs[i][j]);
    };
    f.cx.txns.end();
}

const Part = struct {
    pub const _class = .{};
    pub const _react = .{ .state = .{ "size", "solid" } };
    size: i64 = 0,
    /// "Solved" by the deferred step `part.solve`: twice the size.
    solid: i64 = 0,
};

const Solve = struct {
    size: i64,
    out: i64 = 0,

    fn prepare(c: *Ctx, _: *Part) anyerror!Solve {
        return .{ .size = try c.get(c.self(), Part, "size") };
    }
    fn compute(j: *Solve) void {
        var x: u64 = 0;
        for (0..300_000) |i| x +%= i *% i;
        std.mem.doNotOptimizeAway(x);
        j.out = 2 * j.size;
    }
    fn commit(c: *Ctx, _: *Part, j: *Solve) anyerror!void {
        try c.set(Part, "solid", j.out);
    }
};

test "react: deferred steps run off the safepoint, commit only if their inputs are still current" {
    var f: Fixture = .{};
    try f.init(.{Part});
    defer f.deinit();
    try f.rt.register(Part);
    const rt = &f.rt;
    const cx = &f.cx;
    _ = try rt.step(.{ .name = "part.solve", .on = Part, .reads = .{"size"}, .writes = .{"solid"}, .deferred = .{ .prepare = Solve.prepare, .compute = Solve.compute, .commit = Solve.commit } });

    f.cx.txns.begin();
    const p = try f.cx.txns.createAs(Part);
    try cx.set(p, Part, "size", 5);
    f.cx.txns.end();
    const sub = try cx.subscribe(p, Part, "solid");
    f.cx.txns.begin();
    try cx.set(p, Part, "size", 6);
    f.cx.txns.end();
    // The transaction ended without waiting: the old value, marked pending.
    try testing.expect(cx.isPending(sub.key));
    cx.settled();
    try testing.expect(!cx.isPending(sub.key));
    try testing.expectEqual(@as(i64, 12), f.r.partAs(Part, p).?.solid);

    // Two quick changes: the first result is stale on arrival, dropped,
    // and the step runs again for the second.
    f.cx.txns.begin();
    try cx.set(p, Part, "size", 7);
    f.cx.txns.end();
    f.cx.txns.begin();
    try cx.set(p, Part, "size", 8);
    f.cx.txns.end();
    cx.settled();
    try testing.expectEqual(@as(i64, 16), f.r.partAs(Part, p).?.solid);
    cx.unsubscribe(sub);
    f.cx.txns.begin();
    try f.cx.txns.destroy(p);
    f.cx.txns.end();
}

test "react: idle settling brings unobserved branches up to date in the background, staged steps published at the next safepoint" {
    if (!threaded) return error.SkipZigTest;
    var f: Fixture = .{};
    try f.init(.{ Cellar, Sheet });
    defer f.deinit();
    try f.rt.register(Cellar);
    try f.rt.register(Sheet);
    const rt = &f.rt;
    const cx = &f.cx;
    _ = try rt.step(.{ .name = "sheet.calc", .on = Sheet, .reads = .{"input"}, .via = .{.{ "sources", Sheet, "values" }}, .writes = .{"values"}, .run = calcSheet });

    f.cx.txns.begin();
    const c1 = try f.cx.txns.createAs(Cellar);
    const c2 = try f.cx.txns.createAs(Cellar);
    const a = try f.cx.txns.createAs(Sheet);
    const b = try f.cx.txns.createAs(Sheet);
    var bsrc = [_]model.Ref(Sheet){.of(a)};
    f.r.partAs(Sheet, b).?.sources = &bsrc;
    try cx.set(c1, Cellar, "a", 1);
    try cx.set(c2, Cellar, "a", 2);
    try cx.set(a, Sheet, "input", 5);
    try cx.set(b, Sheet, "input", 1);
    f.cx.txns.end();
    // Nobody observes anything: all of it is dirty.
    const d1 = cx.keyOf(c1, Cellar, "double").?;
    _ = try cx.nodeOf(d1);
    _ = try cx.nodeOf(cx.keyOf(c2, Cellar, "double").?);
    try testing.expect(cx.isDirty(d1));

    // A policy saying no (on battery, say): nothing is settled.
    const No = struct {
        fn allow(_: ?*anyopaque) bool {
            return false;
        }
    };
    try rt.startSettler(testing.io);
    rt.settler.policy = .{ .allow = No.allow };
    cx.idle();
    cx.waitIdle();
    try testing.expect(cx.isDirty(d1));
    rt.settler.policy = null;

    try cx.hint(c2, 5);
    cx.idle();
    cx.waitIdle();
    try testing.expect(!cx.isDirty(d1));
    try testing.expect(!cx.isDirty(cx.keyOf(c2, Cellar, "double").?));
    // Already computed: reading it runs nothing.
    const runs = cx.counts.runs;
    try testing.expectEqual(@as(i64, 4), try cx.get(c2, Cellar, "double"));
    try testing.expectEqual(runs, cx.counts.runs);

    // The first sheet's step ran in the background, its write staged (the
    // field as it was); the second could not run yet.
    try testing.expectEqual(@as(i64, 0), f.r.partAs(Sheet, a).?.values);
    try testing.expect(cx.isDirty(cx.keyOf(b, Sheet, "values").?));
    // The next idle publishes it (a safepoint), then settles what follows.
    cx.idle();
    cx.waitIdle();
    try testing.expectEqual(@as(i64, 5), f.r.partAs(Sheet, a).?.values);
    cx.idle();
    cx.waitIdle();
    try testing.expectEqual(@as(i64, 6), f.r.partAs(Sheet, b).?.values);
    try testing.expect(cx.counts.settled >= 4);

    // A transaction stops it; a stale staged result is dropped.
    f.cx.txns.begin();
    try cx.set(a, Sheet, "input", 9);
    f.cx.txns.end();
    rt.stopSettler();
    try testing.expectEqual(@as(i64, 10), try cx.get(b, Sheet, "values"));

    f.cx.txns.begin();
    f.r.partAs(Sheet, b).?.sources = &.{};
    try f.cx.txns.destroy(a);
    try f.cx.txns.destroy(b);
    try f.cx.txns.destroy(c1);
    try f.cx.txns.destroy(c2);
    f.cx.txns.end();
}

const Loopy = struct {
    pub const _class = .{};
    pub const _react = .{ .state = .{ "input", "value" }, .cutoff = .{ .value = near } };
    input: f64 = 0,
    value: f64 = 0,
    gain: f64 = 0.5,
    other: model.Ref(Loopy) = .{},

    fn near(a: f64, b: f64) bool {
        return @abs(a - b) < 1e-9;
    }
};

fn loopyStep(c: *Ctx, l: *Loopy) anyerror!void {
    const o = try c.get(l.other.obj().?, Loopy, "value");
    try c.set(Loopy, "value", (try c.get(c.self(), Loopy, "input")) + l.gain * o);
}

test "react: loops through steps that opt in iterate to convergence, else are flagged" {
    var f: Fixture = .{};
    try f.init(.{Loopy});
    defer f.deinit();
    try f.rt.register(Loopy);
    const rt = &f.rt;
    const cx = &f.cx;
    _ = try rt.step(.{ .name = "loopy", .on = Loopy, .reads = .{"input"}, .via = .{.{ "other", Loopy, "value" }}, .writes = .{"value"}, .run = loopyStep, .iterate = .{ .rounds = 200 } });

    // a = 1 + b/2, b = 1 + a/2: both 2 at the fixed point.
    f.cx.txns.begin();
    const a = try f.cx.txns.createAs(Loopy);
    const b = try f.cx.txns.createAs(Loopy);
    f.r.partAs(Loopy, a).?.other = .of(b);
    f.r.partAs(Loopy, b).?.other = .of(a);
    try cx.set(a, Loopy, "input", 1);
    try cx.set(b, Loopy, "input", 1);
    f.cx.txns.end();
    try testing.expectApproxEqAbs(@as(f64, 2), try cx.get(a, Loopy, "value"), 1e-6);
    try testing.expectApproxEqAbs(@as(f64, 2), f.r.partAs(Loopy, b).?.value, 1e-6);
    try testing.expect(cx.problemOf(cx.keyOf(a, Loopy, "loopy").?) == null);

    // A gain over 1 never settles: flagged, the last round's values stand.
    const sub = try cx.subscribe(a, Loopy, "value");
    f.cx.txns.begin();
    f.r.partAs(Loopy, a).?.gain = 2;
    f.r.partAs(Loopy, b).?.gain = 2;
    try cx.set(a, Loopy, "input", 3);
    f.cx.txns.end();
    var flagged = false;
    for (cx.problems.items) |p| if (p.err == error.NotConverging) {
        flagged = true;
    };
    try testing.expect(flagged);
    cx.unsubscribe(sub);

    f.cx.txns.begin();
    try f.cx.txns.destroy(a);
    try f.cx.txns.destroy(b);
    f.cx.txns.end();
}

const Half = struct {
    pub const _class = .{};
    pub const _react = .{ .state = .{"value"}, .cutoff = .{ .value = Loopy.near } };
    value: f64 = 0,
    copy: model.Ref(Copy) = .{},
};

const Copy = struct {
    pub const _class = .{};
    pub const _react = .{ .state = .{"value"} };
    value: f64 = 0,
    half: model.Ref(Half) = .{},
};

fn halfStep(c: *Ctx, h: *Half) anyerror!void {
    try c.set(Half, "value", 1 + 0.5 * try c.get(h.copy.obj().?, Copy, "value"));
}

fn copyStep(c: *Ctx, k: *Copy) anyerror!void {
    try c.set(Copy, "value", try c.get(k.half.obj().?, Half, "value"));
}

fn loopPair(comptime opt_in: bool) !void {
    var f: Fixture = .{};
    try f.init(.{ Half, Copy });
    defer f.deinit();
    try f.rt.register(Half);
    try f.rt.register(Copy);
    const rt = &f.rt;
    const cx = &f.cx;
    _ = try rt.step(.{ .name = "half", .on = Half, .via = .{.{ "copy", Copy, "value" }}, .writes = .{"value"}, .run = halfStep, .iterate = opt_in });
    const copy = rt.step(.{ .name = "copy", .on = Copy, .via = .{.{ "half", Half, "value" }}, .writes = .{"value"}, .run = copyStep });
    // Without a step that can end it, the loop is refused when it is made.
    if (!opt_in) return testing.expectError(error.Cycle, copy);
    _ = try copy;

    f.cx.txns.begin();
    const h = try f.cx.txns.createAs(Half);
    const k = try f.cx.txns.createAs(Copy);
    f.r.partAs(Half, h).?.copy = .of(k);
    f.r.partAs(Copy, k).?.half = .of(h);
    f.cx.txns.end();
    const v = try cx.get(h, Half, "value");
    var cycle = false;
    for (cx.problems.items) |p| if (p.err == error.Cycle) {
        cycle = true;
    };
    try testing.expectApproxEqAbs(@as(f64, 2), v, 1e-6);
    try testing.expect(!cycle);

    f.cx.txns.begin();
    try f.cx.txns.destroy(h);
    try f.cx.txns.destroy(k);
    f.cx.txns.end();
}

test "react: one step on a loop that can end the calculation is enough to iterate" {
    try loopPair(true);
    try loopPair(false);
}

test "react: a slice of references replaced by hand and reported rewires the steps reading through it" {
    var f: Fixture = .{};
    try f.init(.{Sheet});
    defer f.deinit();
    try f.rt.register(Sheet);
    const rt = &f.rt;
    const cx = &f.cx;
    _ = try rt.step(.{ .name = "sheet.calc", .on = Sheet, .reads = .{"input"}, .via = .{.{ "sources", Sheet, "values" }}, .writes = .{"values"}, .run = calcSheet });
    f.cx.txns.begin();
    const a = try f.cx.txns.createAs(Sheet);
    const b = try f.cx.txns.createAs(Sheet);
    try cx.set(a, Sheet, "input", 5);
    try cx.set(b, Sheet, "input", 1);
    f.cx.txns.end();
    try testing.expectEqual(@as(i64, 1), try cx.get(b, Sheet, "values"));
    var src = [_]model.Ref(Sheet){.of(a)};
    f.cx.txns.begin();
    f.r.partAs(Sheet, b).?.sources = &src;
    try f.cx.txns.rewired(b);
    f.cx.txns.end();
    try testing.expectEqual(@as(i64, 6), try cx.get(b, Sheet, "values"));
    f.cx.txns.begin();
    try cx.set(a, Sheet, "input", 7);
    f.cx.txns.end();
    try testing.expectEqual(@as(i64, 8), try cx.get(b, Sheet, "values"));
    f.cx.txns.begin();
    f.r.partAs(Sheet, b).?.sources = &.{};
    try f.cx.txns.destroy(a);
    try f.cx.txns.destroy(b);
    f.cx.txns.end();
}

test "react: a $state field changed outside a transaction is caught at the next safepoint" {
    var f: Fixture = .{};
    try f.init(.{Sheet});
    defer f.deinit();
    try f.rt.register(Sheet);
    const rt = &f.rt;
    const cx = &f.cx;
    rt.check_writes = true;
    _ = try rt.step(.{ .name = "sheet.calc", .on = Sheet, .reads = .{"input"}, .via = .{.{ "sources", Sheet, "values" }}, .writes = .{"values"}, .run = calcSheet });

    f.cx.txns.begin();
    const a = try f.cx.txns.createAs(Sheet);
    try cx.set(a, Sheet, "input", 1);
    f.cx.txns.end();
    const sub = try cx.subscribe(a, Sheet, "values");
    defer cx.unsubscribe(sub);
    f.cx.txns.begin();
    try cx.set(a, Sheet, "input", 2);
    f.cx.txns.end();
    try testing.expectEqual(@as(usize, 0), cx.counts.outside_writes);
    try testing.expectEqual(@as(i64, 2), f.r.partAs(Sheet, a).?.values);

    // The mistake: a plain write, nothing logged.
    f.r.partAs(Sheet, a).?.input = 7;
    f.cx.txns.begin();
    f.cx.txns.end();
    try testing.expectEqual(@as(usize, 1), cx.counts.outside_writes);
    try testing.expectEqual(@as(usize, 1), cx.problems.items.len);
    try testing.expectEqual(error.WrittenOutsideTransaction, cx.problems.items[0].err);
    // Reported only: nothing ran because of it.
    try testing.expectEqual(@as(i64, 2), f.r.partAs(Sheet, a).?.values);
    // A write meant to be quiet is not reported.
    cx.setQuiet(a, Sheet, "input", 9);
    f.cx.txns.begin();
    f.cx.txns.end();
    try testing.expectEqual(@as(usize, 1), cx.counts.outside_writes);
    f.cx.txns.begin();
    try f.cx.txns.destroy(a);
    f.cx.txns.end();
}

test "react: a dirty step output nobody observes is poisoned until pulled" {
    var f: Fixture = .{};
    try f.init(.{Sheet});
    defer f.deinit();
    try f.rt.register(Sheet);
    const rt = &f.rt;
    const cx = &f.cx;
    rt.poison_dirty = true;
    _ = try rt.step(.{ .name = "sheet.calc", .on = Sheet, .reads = .{"input"}, .via = .{.{ "sources", Sheet, "values" }}, .writes = .{"values"}, .run = calcSheet });

    f.cx.txns.begin();
    const a = try f.cx.txns.createAs(Sheet);
    try cx.set(a, Sheet, "input", 5);
    f.cx.txns.end();
    // Nothing observes `values`: left dirty, and its bytes poisoned.
    const poisoned: i64 = @bitCast(@as(u64, 0xaaaaaaaaaaaaaaaa));
    try testing.expectEqual(poisoned, f.r.partAs(Sheet, a).?.values);
    // `get` brings it up to date, the real value in place.
    try testing.expectEqual(@as(i64, 5), try cx.get(a, Sheet, "values"));
    try testing.expectEqual(@as(i64, 5), f.r.partAs(Sheet, a).?.values);

    // Dirty again; the next safepoint puts the old bytes back before
    // anything compares them.
    f.cx.txns.begin();
    try cx.set(a, Sheet, "input", 6);
    f.cx.txns.end();
    try testing.expectEqual(poisoned, f.r.partAs(Sheet, a).?.values);
    f.cx.txns.begin();
    f.cx.txns.end();
    try testing.expectEqual(@as(i64, 6), try cx.get(a, Sheet, "values"));
    f.cx.txns.begin();
    try f.cx.txns.destroy(a);
    f.cx.txns.end();
}

/// The design's link (a bar with a hole at each end) as a compiler of
/// scripts would define it: nothing of it known at compile time.
const LinkDef = struct {
    const units = @import("units.zig");
    const Length = units.Length;
    const min: Length = .{ .v = 20, .unit = units.mm };
    const max: Length = .{ .v = 120, .unit = units.mm };
    const reach: Length = .{ .v = 60, .unit = units.mm };
    const rim: Length = .{ .v = 9, .unit = units.mm };

    holds: usize = 0,
    fail: bool = false,
    length_t: TypeId = .none,
    f64_t: TypeId = .none,
    link: TypeId = .none,

    fn mmOf(c: *Ctx, obj: Obj, name: []const u8) !f64 {
        const v = try c.read(obj, name);
        return v.as(c.cx.rt.r, Length).?.in(units.mm);
    }
    /// `$derived(reach + 2 * rim)`
    fn long(ctx: ?*anyopaque, c: *Ctx, obj: Obj, out: []u8) anyerror!void {
        if (@as(*LinkDef, @ptrCast(@alignCast(ctx))).fail) {
            _ = try mmOf(c, obj, "reach");
            return error.Contradiction;
        }
        const v: Length = .{ .v = try mmOf(c, obj, "reach") + 2 * try mmOf(c, obj, "rim"), .unit = units.mm };
        @memcpy(out, std.mem.asBytes(&v));
    }
    /// `hold()`: starts from where it is, reads what it likes.
    fn hold(ctx: ?*anyopaque, c: *Ctx, obj: Obj, _: []u8) anyerror!void {
        const d: *LinkDef = @ptrCast(@alignCast(ctx));
        d.holds += 1;
        const x = try mmOf(c, obj, "long") / 2;
        if (d.fail) return error.Contradiction;
        try c.write("end", d.f64_t, std.mem.asBytes(&x));
    }

    fn define(d: *LinkDef, f: *Fixture, serial: bool) !void {
        const al = testing.allocator;
        d.length_t = try f.r.valueType(al, Length);
        d.f64_t = try f.r.valueType(al, f64);
        d.link = try f.r.define(al, &.{ .name = "Link", .kind = .{ .class = .{ .fields = &.{
            .{ .name = "reach", .type = .of(Length), .default_value_ptr = &reach },
            .{ .name = "rim", .type = .of(Length), .default_value_ptr = &rim },
            .{ .name = "end", .type = .of(f64) },
            .{ .name = "note", .type = .of(f64) },
        } } } });
        try f.rt.registerClass(d.link, &.{
            .{ .name = "reach", .param = .{ .min = std.mem.asBytes(&min), .max = std.mem.asBytes(&max), .at_most = atMost(Length) } },
            .{ .name = "rim" },
            .{ .name = "end" },
        }, &.{.{ .name = "long", .type = d.length_t, .call = .{ .ctx = d, .run = long, .serial = serial } }});
        _ = try f.rt.addStep(.{ .name = "hold", .on = d.link, .writes = &.{"end"}, .call = .{ .ctx = d, .run = hold, .serial = serial } });
    }

    fn setLength(d: *LinkDef, cx: *Context, o: Obj, name: []const u8, v: f64, u: units.Unit) !void {
        const x: Length = .{ .v = v, .unit = u };
        try cx.write(o, name, d.length_t, std.mem.asBytes(&x));
    }
    fn endOf(cx: *Context, o: Obj) !f64 {
        return (try cx.read(o, "end")).as(cx.rt.r, f64).?;
    }
};

test "react: a class made at run time: state, limits, derived values, a step" {
    var f: Fixture = .{};
    try f.init(.{});
    defer f.deinit();
    var d: LinkDef = .{};
    try d.define(&f, true);
    const rt = &f.rt;
    const cx = &f.cx;

    f.cx.txns.begin();
    const o = try f.cx.txns.create(d.link);
    f.cx.txns.end();
    // Its fields' defaults; nothing runs until it is read.
    try testing.expectEqual(@as(usize, 0), d.holds);
    try testing.expectEqual(@as(f64, 39), try LinkDef.endOf(cx, o));
    try testing.expectEqual(@as(usize, 1), d.holds);

    // Read in the transaction that wrote what it depends on.
    f.cx.txns.begin();
    try d.setLength(cx, o, "reach", 62, LinkDef.units.mm);
    try testing.expectEqual(@as(f64, 40), try LinkDef.endOf(cx, o));
    f.cx.txns.end();
    try testing.expectEqual(@as(f64, 40), try LinkDef.endOf(cx, o));
    try testing.expectEqual(@as(usize, 2), d.holds);
    d.holds = 1;

    // Observed: run at the transaction's end, once, whatever it read.
    const sub = try cx.subscribeTo(o, "hold");
    f.cx.txns.begin();
    try d.setLength(cx, o, "reach", 90, LinkDef.units.mm);
    try d.setLength(cx, o, "rim", 1, LinkDef.units.inch);
    f.cx.txns.end();
    try testing.expectEqual(@as(usize, 2), d.holds);
    try testing.expectApproxEqAbs(@as(f64, 70.4), try LinkDef.endOf(cx, o), 1e-9);

    // The same length in other parts: `long` comes out the same, so the
    // step is not run again.
    f.cx.txns.begin();
    try d.setLength(cx, o, "rim", 25.4, LinkDef.units.mm);
    f.cx.txns.end();
    try testing.expectEqual(@as(usize, 2), d.holds);

    // What is refused.
    try testing.expectError(error.NotInTransaction, d.setLength(cx, o, "reach", 50, LinkDef.units.mm));
    f.cx.txns.begin();
    try testing.expectError(error.OutOfRange, d.setLength(cx, o, "reach", 5, LinkDef.units.mm));
    try testing.expectError(error.OutOfRange, d.setLength(cx, o, "reach", 5, LinkDef.units.inch));
    try testing.expectError(error.OutOfRange, d.setLength(cx, o, "reach", std.math.nan(f64), LinkDef.units.mm));
    const bare: f64 = 50;
    try testing.expectError(error.WrongType, cx.write(o, "reach", d.f64_t, std.mem.asBytes(&bare)));
    try testing.expectError(error.WrittenByStep, cx.write(o, "end", d.f64_t, std.mem.asBytes(&bare)));
    try testing.expectError(error.NotState, cx.write(o, "note", d.f64_t, std.mem.asBytes(&bare)));
    try testing.expectError(error.NoSuchField, cx.write(o, "long", d.length_t, std.mem.asBytes(&LinkDef.min)));
    try testing.expectError(error.NoSuchField, cx.write(o, "nothing", d.f64_t, std.mem.asBytes(&bare)));
    f.cx.txns.end();
    try testing.expectEqual(@as(usize, 2), d.holds);

    // A step that fails keeps the last result, and says so.
    d.fail = true;
    f.cx.txns.begin();
    try d.setLength(cx, o, "reach", 30, LinkDef.units.mm);
    f.cx.txns.end();
    try testing.expectEqual(@as(?anyerror, error.Contradiction), cx.problemOf(sub.key));
    try testing.expectApproxEqAbs(@as(f64, 70.4), cx.rt.r.number(cx.rt.r.fieldOf(o, "end").?.ptr, d.f64_t).?, 1e-9);
    // So does a derived value, which is an error to read.
    try testing.expectError(error.Contradiction, cx.read(o, "long"));
    try testing.expectApproxEqAbs(@as(f64, 140.8), cx.last(o, "long").?.as(cx.rt.r, LinkDef.Length).?.v, 1e-9);
    d.fail = false;
    f.cx.txns.begin();
    try d.setLength(cx, o, "reach", 40, LinkDef.units.mm);
    f.cx.txns.end();
    try testing.expectApproxEqAbs(@as(f64, 45.4), try LinkDef.endOf(cx, o), 1e-9);

    // Its parameters, for a command line or a property sheet.
    var ps: std.ArrayList(CellId) = .empty;
    defer ps.deinit(testing.allocator);
    try rt.params(d.link, testing.allocator, &ps);
    try testing.expectEqual(@as(usize, 1), ps.items.len);
    try testing.expectEqualStrings("reach", rt.cells.items[ps.items[0]].name);

    // Registered whole or not at all.
    const cells = rt.cells.items.len;
    const other = try f.r.define(testing.allocator, &.{ .name = "Other", .kind = .{ .class = .{ .fields = &.{.{ .name = "a", .type = .of(f64) }} } } });
    try testing.expectError(error.NoSuchField, rt.registerClass(other, &.{ .{ .name = "a" }, .{ .name = "b" } }, &.{}));
    try testing.expectEqual(cells, rt.cells.items.len);
    try rt.registerClass(other, &.{.{ .name = "a" }}, &.{});
    try testing.expectError(error.SecondWriter, rt.addStep(.{ .name = "hold 2", .on = d.link, .writes = &.{"end"}, .call = .{ .run = LinkDef.hold } }));

    f.cx.txns.begin();
    try f.cx.txns.destroy(o);
    f.cx.txns.end();
}

test "react: a run-time class over a Zig one, and read through references" {
    var f: Fixture = .{};
    try f.init(.{ Cellar, Sheet });
    defer f.deinit();
    const al = testing.allocator;
    const rt = &f.rt;
    const cx = &f.cx;
    try rt.register(Cellar);
    try rt.register(Sheet);
    const i64_t = try f.r.valueType(al, i64);
    const slot_t = try f.r.valueType(al, model.Ref(Cellar));
    const Fns = struct {
        fn triple(ctx: ?*anyopaque, c: *Ctx, obj: Obj, out: []u8) anyerror!void {
            const n: *usize = @ptrCast(@alignCast(ctx));
            n.* += 1;
            // The Zig class's derived value and field, by name.
            const v = (try c.read(obj, "sum")).as(c.cx.rt.r, i64).? + (try c.read(obj, "a")).as(c.cx.rt.r, i64).?;
            @memcpy(out, std.mem.asBytes(&v));
        }
        fn copy(_: ?*anyopaque, c: *Ctx, obj: Obj, _: []u8) anyerror!void {
            const at: *const model.Ref(Cellar) = @ptrCast(@alignCast(c.cx.rt.r.fieldOf(obj, "from").?.ptr));
            const v: i64 = if (at.obj()) |o| (try c.read(o, "a")).as(c.cx.rt.r, i64).? else -1;
            try c.write("got", c.cx.rt.r.idOf(i64).?, std.mem.asBytes(&v));
        }
    };
    var n: usize = 0;
    const sub = try f.r.define(al, &.{ .name = "SubCellar", .kind = .{ .class = .{ .parent = .of(Cellar) } } });
    try rt.registerClass(sub, &.{}, &.{.{ .name = "triple", .type = i64_t, .call = .{ .ctx = &n, .run = Fns.triple } }});
    const taker = try f.r.define(al, &.{ .name = "Taker", .kind = .{ .class = .{ .fields = &.{
        .{ .name = "from", .type = .{ .id = slot_t } },
        .{ .name = "got", .type = .of(i64) },
    } } } });
    try rt.registerClass(taker, &.{.{ .name = "got" }}, &.{});
    _ = try rt.addStep(.{ .name = "copy", .on = taker, .via = &.{.{ .field = "from", .target = f.r.idOf(Cellar).?, .name = "a" }}, .writes = &.{"got"}, .call = .{ .run = Fns.copy } });

    f.cx.txns.begin();
    const o = try f.cx.txns.create(sub);
    const t = try f.cx.txns.create(taker);
    try cx.set(o, Cellar, "a", 2);
    try cx.set(o, Cellar, "b", 3);
    f.cx.txns.end();
    _ = try cx.subscribeTo(t, "got");
    try testing.expectEqual(@as(i64, 7), (try cx.read(o, "triple")).as(&f.r, i64).?);
    try testing.expectEqual(@as(i64, 7), (try cx.read(o, "triple")).as(&f.r, i64).?);
    try testing.expectEqual(@as(usize, 1), n);
    try testing.expectEqual(@as(i64, -1), (try cx.read(t, "got")).as(&f.r, i64).?);

    // Pointed at it: its declared dependency follows the reference.
    f.cx.txns.begin();
    try f.cx.txns.setRef(t, @ptrCast(@alignCast(f.r.fieldOf(t, "from").?.ptr)), o);
    f.cx.txns.end();
    try testing.expectEqual(@as(i64, 2), (try cx.read(t, "got")).as(&f.r, i64).?);
    f.cx.txns.begin();
    try cx.set(o, Cellar, "a", 9);
    f.cx.txns.end();
    try testing.expectEqual(@as(i64, 9), (try cx.read(t, "got")).as(&f.r, i64).?);
    try testing.expectEqual(@as(i64, 21), (try cx.read(o, "triple")).as(&f.r, i64).?);

    f.cx.txns.begin();
    try f.cx.txns.destroy(t);
    try f.cx.txns.destroy(o);
    f.cx.txns.end();
}

test "react: a script's functions run only on the calling thread" {
    if (!threaded) return error.SkipZigTest;
    const Where = struct {
        var elsewhere: std.atomic.Value(usize) = .init(0);
        var home: std.Thread.Id = 0;
        fn hold(ctx: ?*anyopaque, c: *Ctx, obj: Obj, out: []u8) anyerror!void {
            if (std.Thread.getCurrentId() != home) _ = elsewhere.fetchAdd(1, .monotonic);
            return LinkDef.hold(ctx, c, obj, out);
        }
    };
    Where.home = std.Thread.getCurrentId();
    var f: Fixture = .{};
    try f.init(.{});
    defer f.deinit();
    var d: LinkDef = .{};
    try d.define(&f, true);
    const rt = &f.rt;
    const cx = &f.cx;
    rt.threads = 4;
    for (rt.cells.items) |*c| if (c.kind == .step) {
        c.call.?.run = Where.hold;
    };
    var os: [32]Obj = undefined;
    f.cx.txns.begin();
    for (&os) |*o| o.* = try f.cx.txns.create(d.link);
    f.cx.txns.end();
    for (os) |o| _ = try cx.subscribeTo(o, "end");
    f.cx.txns.begin();
    for (os, 0..) |o, i| try d.setLength(cx, o, "reach", @floatFromInt(30 + i), LinkDef.units.mm);
    f.cx.txns.end();
    try testing.expect(cx.counts.last.groups > 1);
    try testing.expectEqual(@as(usize, 32), d.holds);
    try testing.expectEqual(@as(usize, 0), Where.elsewhere.load(.monotonic));
    for (os, 0..) |o, i| try testing.expectEqual(@as(f64, @floatFromInt(48 + i)) / 2, cx.rt.r.number(cx.rt.r.fieldOf(o, "end").?.ptr, d.f64_t).?);

    f.cx.txns.begin();
    for (os) |o| try f.cx.txns.destroy(o);
    f.cx.txns.end();
}

const Knob = struct {
    pub const _class = .{};
    pub const _react = .{ .state = .{ "level", "free" }, .param = .{ .level = .{ .min = 0, .max = 11 } } };
    level: f32 = 5,
    free: f32 = 0,
};

test "react: a Zig class's parameters and their limits" {
    var f: Fixture = .{};
    try f.init(.{Knob});
    defer f.deinit();
    const rt = &f.rt;
    const cx = &f.cx;
    try rt.register(Knob);
    f.cx.txns.begin();
    const o = try f.cx.txns.createAs(Knob);
    try cx.set(o, Knob, "level", 11);
    try testing.expectError(error.OutOfRange, cx.set(o, Knob, "level", 12));
    try cx.set(o, Knob, "free", 12);
    f.cx.txns.end();
    try testing.expectEqual(@as(f32, 11), try cx.get(o, Knob, "level"));
    var ps: std.ArrayList(CellId) = .empty;
    defer ps.deinit(testing.allocator);
    try rt.params(f.r.idOf(Knob).?, testing.allocator, &ps);
    try testing.expectEqual(@as(usize, 1), ps.items.len);

    f.cx.txns.begin();
    try f.cx.txns.destroy(o);
    f.cx.txns.end();
}

/// One host's work with the definitions several share: its own objects in
/// its own context, on whatever thread it is called.
fn oneOfSeveral(rt: *React, seed: i64, ok: *bool) void {
    const Work = struct {
        fn run(r: *React, n: i64) !void {
            var cx: Context = .init(r, std.heap.page_allocator);
            defer cx.deinit();
            cx.txns.begin();
            const a = try cx.txns.createAs(Sheet);
            const b = try cx.txns.createAs(Sheet);
            var src = [_]model.Ref(Sheet){.of(a)};
            r.r.partAs(Sheet, b).?.sources = &src;
            cx.txns.end();
            _ = try cx.subscribe(b, Sheet, "values");
            for (0..200) |i| {
                const x: i64 = n + @as(i64, @intCast(i));
                cx.txns.begin();
                try cx.set(a, Sheet, "input", x);
                try cx.set(b, Sheet, "input", 1);
                cx.txns.end();
                try testing.expectEqual(x + 1, r.r.partAs(Sheet, b).?.values);
                cx.idle();
            }
            cx.txns.begin();
            r.r.partAs(Sheet, b).?.sources = &.{};
            try cx.txns.destroy(a);
            try cx.txns.destroy(b);
            cx.txns.end();
        }
    };
    ok.* = if (Work.run(rt, seed)) |_| true else |_| false;
}

test "react: contexts on several threads share one set of definitions and one settler" {
    if (!threaded) return error.SkipZigTest;
    var r: Registry = .{ .track = false, .structure_guard = true };
    defer r.deinit(testing.allocator);
    try model.Static(.{Sheet}).register(&r);
    var rt: React = .{ .r = &r, .al = testing.allocator };
    defer rt.deinit();
    try rt.register(Sheet);
    _ = try rt.step(.{ .name = "sheet.calc", .on = Sheet, .reads = .{"input"}, .via = .{.{ "sources", Sheet, "values" }}, .writes = .{"values"}, .run = calcSheet });
    try rt.startSettler(testing.io);
    var ok: [4]bool = @splat(false);
    var ts: [4]std.Thread = undefined;
    for (&ts, &ok, 0..) |*t, *o, i| t.* = try std.Thread.spawn(.{}, oneOfSeveral, .{ &rt, @as(i64, @intCast(i * 1000)), o });
    for (ts) |t| t.join();
    for (ok) |o| try testing.expect(o);
}

test "react: what is defined after a context has objects reaches them, in every context" {
    var f: Fixture = .{};
    try f.init(.{Pair});
    defer f.deinit();
    const rt = &f.rt;
    var other: Context = .init(rt, testing.allocator);
    defer other.deinit();
    try rt.register(Pair);
    var ps: [2]Obj = undefined;
    for ([_]*Context{ &f.cx, &other }, &ps) |cx, *p| {
        cx.txns.begin();
        p.* = try cx.txns.createAs(Pair);
        try cx.set(p.*, Pair, "x", 7);
        cx.txns.end();
    }
    _ = try rt.step(.{ .name = "x>y", .on = Pair, .reads = .{"x"}, .writes = .{"y"}, .run = xToY });
    for ([_]*Context{ &f.cx, &other }, ps) |cx, p| {
        try testing.expectEqual(@as(i64, 7), try cx.get(p, Pair, "y"));
        cx.txns.begin();
        try cx.txns.destroy(p);
        cx.txns.end();
    }
}

test "react: settled without a thread, a few nodes at a time" {
    var f: Fixture = .{};
    try f.init(.{ Cellar, Sheet });
    defer f.deinit();
    try f.rt.register(Cellar);
    try f.rt.register(Sheet);
    const cx = &f.cx;
    _ = try f.rt.step(.{ .name = "sheet.calc", .on = Sheet, .reads = .{"input"}, .via = .{.{ "sources", Sheet, "values" }}, .writes = .{"values"}, .run = calcSheet });

    cx.txns.begin();
    const c = try cx.txns.createAs(Cellar);
    const a = try cx.txns.createAs(Sheet);
    try cx.set(c, Cellar, "a", 2);
    try cx.set(a, Sheet, "input", 5);
    cx.txns.end();
    const double = cx.keyOf(c, Cellar, "double").?;
    _ = try cx.nodeOf(double);
    try testing.expect(cx.isDirty(double));

    const No = struct {
        fn allow(_: ?*anyopaque) bool {
            return false;
        }
    };
    f.rt.settler.policy = .{ .allow = No.allow };
    try testing.expectEqual(0, cx.settle(100));
    f.rt.settler.policy = null;

    // One node a frame, until nothing is left.
    var frames: usize = 0;
    while (cx.settle(1) > 0) frames += 1;
    try testing.expect(frames > 1);
    try testing.expect(!cx.isDirty(double));
    try testing.expectEqual(5, f.r.partAs(Sheet, a).?.values);
    // Already worked out: reading runs nothing.
    const runs = cx.counts.runs;
    try testing.expectEqual(4, try cx.get(c, Cellar, "double"));
    try testing.expectEqual(runs, cx.counts.runs);

    cx.txns.begin();
    try cx.txns.destroy(c);
    try cx.txns.destroy(a);
    cx.txns.end();
}

/// A host with so many threads to lend, for the tests: it counts them.
const Lending = struct {
    free: u32,
    taken: [2]u32 = @splat(0),
    refused: u32 = 0,
    out: u32 = 0,

    fn threads(l: *Lending) Threads {
        return .{ .ctx = l, .take = take, .release = release };
    }
    fn take(ctx: ?*anyopaque, w: @import("threads.zig").Work) ?*Taken {
        const l: *Lending = @ptrCast(@alignCast(ctx));
        const t = if (l.out < l.free) Threads.started.take(null, w) else null;
        if (t == null) {
            l.refused += 1;
            return null;
        }
        l.out += 1;
        l.taken[@backingInt(w.kind)] += 1;
        return t;
    }
    fn release(ctx: ?*anyopaque, t: *Taken) void {
        const l: *Lending = @ptrCast(@alignCast(ctx));
        Threads.started.release(null, t);
        l.out -= 1;
    }
};

test "react: threads are the host's to lend; what gets none is done by the calling thread" {
    for ([_]u32{ 0, 1, 3 }) |free| {
        var f: Fixture = .{};
        try f.init(.{ Sheet, Part });
        defer f.deinit();
        try f.rt.register(Sheet);
        try f.rt.register(Part);
        const cx = &f.cx;
        var host: Lending = .{ .free = free };
        f.rt.threads = 4;
        f.rt.lender = host.threads();
        _ = try f.rt.step(.{ .name = "sheet.calc", .on = Sheet, .reads = .{"input"}, .via = .{.{ "sources", Sheet, "values" }}, .writes = .{"values"}, .run = calcSheet });
        _ = try f.rt.step(.{ .name = "part.solve", .on = Part, .reads = .{"size"}, .writes = .{"solid"}, .deferred = .{ .prepare = Solve.prepare, .compute = Solve.compute, .commit = Solve.commit } });
        var sheets: [6]Obj = undefined;
        cx.txns.begin();
        for (&sheets) |*s| s.* = try cx.txns.createAs(Sheet);
        const part = try cx.txns.createAs(Part);
        cx.txns.end();
        for (sheets) |s| _ = try cx.subscribe(s, Sheet, "values");

        cx.txns.begin();
        for (sheets, 1..) |s, i| try cx.set(s, Sheet, "input", @intCast(i));
        cx.txns.end();
        const u = cx.counts.last;
        for (sheets, 1..) |s, i| try testing.expectEqual(@as(i64, @intCast(i)), f.r.partAs(Sheet, s).?.values);
        try testing.expectEqual(@as(u32, 6), u.groups);
        try testing.expectEqual(@as(u32, if (threaded) 1 + free else 1), u.threads);
        try testing.expectEqual(@as(u32, 0), host.out);

        _ = try cx.subscribe(part, Part, "solid");
        cx.txns.begin();
        try cx.set(part, Part, "size", 6);
        cx.txns.end();
        cx.settled();
        try testing.expectEqual(@as(i64, 12), f.r.partAs(Part, part).?.solid);
        try testing.expectEqual(free > 0 and threaded, host.taken[0] > 0);
        try testing.expectEqual(@as(u32, 0), host.out);
        cx.txns.begin();
        for (sheets) |s| try cx.txns.destroy(s);
        try cx.txns.destroy(part);
        cx.txns.end();
    }
}

test "react: what an update did is counted and timed, one thread or several" {
    for ([_]u16{ 1, 4 }) |threads| {
        var f: Fixture = .{};
        try f.init(.{Sheet});
        defer f.deinit();
        try f.rt.register(Sheet);
        f.rt.threads = threads;
        const cx = &f.cx;
        _ = try f.rt.step(.{ .name = "sheet.calc", .on = Sheet, .reads = .{"input"}, .via = .{.{ "sources", Sheet, "values" }}, .writes = .{"values"}, .run = calcSheet });
        // Three that stand alone, and a total of two others.
        var s: [6]Obj = undefined;
        var refs: [2]model.Ref(Sheet) = undefined;
        cx.txns.begin();
        for (&s) |*x| x.* = try cx.txns.createAs(Sheet);
        refs = .{ .of(s[3]), .of(s[4]) };
        f.r.partAs(Sheet, s[5]).?.sources = &refs;
        cx.txns.end();
        for (s) |x| _ = try cx.subscribe(x, Sheet, "values");
        _ = cx.takeCounts();

        cx.txns.begin();
        for (s) |x| try cx.set(x, Sheet, "input", 1);
        cx.txns.end();
        cx.txns.begin();
        try cx.set(s[0], Sheet, "input", 2);
        cx.txns.end();
        const c = cx.takeCounts();
        try testing.expectEqual(@as(u64, 2), c.updates);
        try testing.expectEqual(@as(u64, 7), c.runs);
        try testing.expectEqual(@as(u64, 1), c.last.runs);
        try testing.expectEqual(@as(u32, 1), c.last.groups);
        try testing.expectEqual(@as(u64, 6), c.worst.runs);
        try testing.expectEqual(@as(u32, 4), c.worst.groups);
        try testing.expectEqual(@as(u32, 3), c.worst.largest);
        try testing.expectEqual(@as(u32, 0), c.worst.redone);
        try testing.expect(c.worst.slowest > 0 and c.worst.slowest <= c.worst.updating);
        try testing.expectEqual(c.time, c.worst.time() + c.last.time());
        try testing.expectEqual(@as(u64, 0), cx.takeCounts().updates);
        cx.txns.begin();
        for (s) |x| try cx.txns.destroy(x);
        cx.txns.end();
    }
}

test "react: what is undone before a transaction's end is not heard of, nor left in derived values" {
    const al = testing.allocator;
    const Box = struct {
        pub const _class = .{};
        pub const _react = .{ .state = .{ "width", "height" }, .derived = .{ .area = area } };
        width: i64 = 0,
        height: i64 = 0,
        fn area(c: *Ctx, _: *@This()) anyerror!i64 {
            return try c.get(c.self(), @This(), "width") * try c.get(c.self(), @This(), "height");
        }
    };
    var r: Registry = .{};
    defer r.deinit(al);
    try model.Static(.{Box}).register(&r);
    var rt: React = .{ .r = &r, .al = al };
    defer rt.deinit();
    try rt.register(Box);
    var cx: Context = .init(&rt, al);
    defer cx.deinit();
    const t = &cx.txns;

    t.begin();
    const box = try t.createAs(Box);
    try cx.set(box, Box, "width", 3);
    try cx.set(box, Box, "height", 4);
    t.end();
    const id = r.idOf(Box).?;
    try testing.expectEqual(@as(i64, 12), try cx.get(box, Box, "area"));

    t.begin();
    const m = t.mark();
    r.partAs(Box, box).?.width = 5;
    try cx.wrote(box, id, @offsetOf(Box, "width"), 8);
    try testing.expectEqual(@as(i64, 20), try cx.get(box, Box, "area"));
    const gone = try t.createAs(Box);
    try cx.set(gone, Box, "width", 2);
    try testing.expectEqual(@as(i64, 0), try cx.get(gone, Box, "area"));
    r.partAs(Box, box).?.width = 3;
    t.cutBack(m);
    try testing.expectEqual(@as(usize, 0), t.writes.items.len);
    try testing.expectEqual(@as(i64, 12), try cx.get(box, Box, "area"));
    // A write after the cut is heard as any other.
    try t.set(box, Box, "width", 6);
    t.end();
    try testing.expectEqual(@as(i64, 24), try cx.get(box, Box, "area"));

    t.begin();
    try t.destroy(box);
    t.end();
}

// ----------------------------------------------------- events and sources

const Poke = struct {
    pub const _class = .{};
    by: u32 = 1,
};

const Ear = struct {
    pub const _class = .{};
    pub const _react = .{ .state = .{ "count", "most" }, .derived = .{ .open = open } };
    count: u32 = 0,
    most: u32 = 2,
    /// Not $state.
    fails: bool = false,
    runs: u32 = 0,

    fn open(c: *Ctx, _: *Ear) anyerror!bool {
        return try c.get(c.self(), Ear, "count") < try c.get(c.self(), Ear, "most");
    }
    fn hear(cx: *Context, e: *Ear, p: *const Poke) anyerror!void {
        e.runs += 1;
        if (e.fails) return error.Deaf;
        const me: Obj = .{ .ptr = @ptrCast(e), .type = cx.rt.r.idOf(Ear).? };
        try cx.set(me, Ear, "count", e.count + p.by);
        if (p.by == 9) _ = try cx.send(Poke{});
    }
};

fn twoEars(cx: *Context) !struct { Obj, Obj } {
    cx.txns.begin();
    defer cx.txns.end();
    return .{ try cx.txns.createAs(Ear), try cx.txns.createAs(Ear) };
}

test "react: a handler is called once for each event, by who hears it then" {
    const al = std.testing.allocator;
    const t = std.testing;
    var r: Registry = .{};
    defer r.deinit(al);
    try model.Static(.{ Ear, Poke }).register(&r);
    var rt: React = .{ .r = &r, .al = al };
    defer rt.deinit();
    try rt.register(Ear);
    const hear = try rt.handler(.{ .name = "ear.hear", .on = Ear, .event = Poke, .hears = "open", .run = Ear.hear });
    try t.expectError(error.NoSuchField, rt.addHandler(.{ .name = "x", .on = r.idOf(Ear).?, .event = r.idOf(Poke).?, .hears = "none", .call = rt.cells.items[hear].heard.? }));
    try t.expectError(error.WrongType, rt.addHandler(.{ .name = "x", .on = r.idOf(Ear).?, .event = r.idOf(Poke).?, .hears = "most", .call = rt.cells.items[hear].heard.? }));
    var cx: Context = .init(&rt, al);
    defer cx.deinit();
    const a, const b = try twoEars(&cx);
    defer r.destroy(al, b);
    const x = r.partAs(Ear, a).?;
    const y = r.partAs(Ear, b).?;
    const poke: TypeId = r.idOf(Poke).?;

    // Two in one transaction are two; then it listens no more, of itself.
    cx.txns.begin();
    try t.expectEqual(2, try cx.send(Poke{}));
    try t.expect(try cx.sendTo(a, Poke{}));
    try t.expect(!try cx.sendTo(a, Poke{}));
    cx.txns.end();
    try t.expectEqual(2, x.count);
    try t.expectEqual(1, y.count);
    try t.expect(!try cx.hears(a, poke) and try cx.hears(b, poke));
    try t.expectEqual(1, try cx.send(Poke{}));
    try t.expectEqual(0, try cx.send(Poke{}));
    const c = cx.takeCounts();
    // Five sent: to two, one, nobody, one and nobody.
    try t.expectEqual(5, c.events);
    try t.expectEqual(4, c.heard);
    try t.expectEqual(hear, c.slowest_handler);

    // What state says it is to hear, it hears at once; and so does an object
    // made and read in the same transaction.
    cx.txns.begin();
    const new = try cx.txns.createAs(Ear);
    defer r.destroy(al, new);
    try t.expect(try cx.get(new, Ear, "open"));
    try t.expect(try cx.sendTo(new, Poke{ .by = 2 }));
    try cx.set(a, Ear, "most", 90);
    try cx.set(b, Ear, "most", 90);
    try t.expectEqual(2, try cx.send(Poke{}));
    cx.txns.end();
    // One that fails keeps nobody else from hearing.
    x.fails = true;
    try t.expectError(error.Deaf, cx.send(Poke{}));
    try t.expectEqual(3, x.count);
    try t.expectEqual(4, y.count);
    // Not from a handler.
    try t.expectError(error.Busy, cx.sendTo(b, Poke{ .by = 9 }));

    // Who is gone hears nothing, nor does anybody with the handler removed.
    cx.txns.begin();
    try cx.txns.destroy(a);
    cx.txns.end();
    try t.expectEqual(1, try cx.send(Poke{}));
    rt.remove(hear);
    try t.expectEqual(0, try cx.send(Poke{}));
    // Another in its place reaches objects there are.
    _ = try rt.handler(.{ .name = "ear.hear", .on = Ear, .event = Poke, .run = Ear.hear });
    try t.expectEqual(2, try cx.send(Poke{}));
}

test "react: no event from an effect, but what it dispatches may send one" {
    const al = std.testing.allocator;
    const t = std.testing;
    const S = struct {
        var refused: bool = false;
        fn run(c: *Ctx, _: *Poke) anyerror!?Teardown {
            refused = if (c.cx.send(Poke{})) |_| false else |e| e == error.Busy;
            try c.dispatch(.{ .run = later });
            return null;
        }
        fn later(_: ?*anyopaque, x: *Txns) anyerror!void {
            const cx: *Context = @alignCast(@fieldParentPtr("txns", x));
            _ = try cx.send(Poke{});
        }
    };
    var r: Registry = .{};
    defer r.deinit(al);
    try model.Static(.{ Ear, Poke }).register(&r);
    var rt: React = .{ .r = &r, .al = al };
    defer rt.deinit();
    try rt.register(Ear);
    _ = try rt.handler(.{ .name = "ear.hear", .on = Ear, .event = Poke, .run = Ear.hear });
    _ = try rt.effect(.{ .name = "poke", .on = Poke, .run = S.run });
    var cx: Context = .init(&rt, al);
    defer cx.deinit();
    const a, const b = try twoEars(&cx);
    defer for ([_]Obj{ a, b }) |o| r.destroy(al, o);
    cx.txns.begin();
    const p = try cx.txns.createAs(Poke);
    defer r.destroy(al, p);
    cx.txns.end();
    try t.expect(S.refused);
    try t.expectEqual(1, r.partAs(Ear, a).?.count);
}

test "react: a source is at work while somebody observes what it is of" {
    const al = std.testing.allocator;
    const t = std.testing;
    const S = struct {
        var on: u32 = 0;
        var starts: u32 = 0;
        fn start(_: *Context, e: *Ear) anyerror!Teardown {
            if (e.fails) return error.NoDevice;
            on += 1;
            starts += 1;
            return .{ .run = stop };
        }
        fn stop(_: ?*anyopaque) void {
            on -= 1;
        }
    };
    var r: Registry = .{};
    defer r.deinit(al);
    try model.Static(.{ Ear, Poke }).register(&r);
    var rt: React = .{ .r = &r, .al = al };
    defer rt.deinit();
    try rt.register(Ear);
    const source = try rt.source(.{ .name = "ear.count", .on = Ear, .of = "count", .start = S.start });
    {
        var cx: Context = .init(&rt, al);
        defer cx.deinit();
        const a, const b = try twoEars(&cx);
        defer r.destroy(al, a);
        // A read is not enough; what depends on it, subscribed to, is.
        _ = try cx.get(a, Ear, "open");
        try t.expectEqual(0, S.on);
        const one = try cx.subscribe(a, Ear, "open");
        // (It has to be worked out for that to be known.)
        cx.txns.begin();
        cx.txns.end();
        const two = try cx.subscribe(a, Ear, "count");
        try t.expectEqual(1, S.on);
        cx.unsubscribe(one);
        try t.expectEqual(1, S.on);
        cx.unsubscribe(two);
        try t.expectEqual(0, S.on);
        // With a transaction open, at its end: nothing for coming and going.
        cx.txns.begin();
        cx.unsubscribe(try cx.subscribe(a, Ear, "count"));
        cx.txns.end();
        try t.expectEqual(1, S.starts);
        // One that failed is tried again when somebody comes.
        r.partAs(Ear, b).?.fails = true;
        _ = try cx.subscribe(b, Ear, "count");
        try t.expectEqual(error.NoDevice, cx.problemOf(.{ .obj = b, .cell = source }).?);
        r.partAs(Ear, b).?.fails = false;
        _ = try cx.subscribe(b, Ear, "count");
        _ = try cx.subscribe(a, Ear, "count");
        try t.expectEqual(2, S.on);
        cx.txns.begin();
        try cx.txns.destroy(b);
        cx.txns.end();
        try t.expectEqual(1, S.on);
    }
    try t.expectEqual(0, S.on);
}

test "react: a transaction's end looks only at what is due" {
    const al = std.testing.allocator;
    const t = std.testing;
    var r: Registry = .{};
    defer r.deinit(al);
    try model.Static(.{ Ear, Poke }).register(&r);
    var rt: React = .{ .r = &r, .al = al };
    defer rt.deinit();
    try rt.register(Ear);
    var cx: Context = .init(&rt, al);
    defer cx.deinit();
    const a, const b = try twoEars(&cx);
    defer for ([_]Obj{ a, b }) |o| r.destroy(al, o);
    const sub = try cx.subscribe(a, Ear, "open");
    _ = try cx.subscribe(b, Ear, "open");
    try t.expectEqual(2, cx.due.items.len);
    cx.txns.begin();
    try cx.set(a, Ear, "count", 1);
    try t.expectEqual(2, cx.due.items.len);
    cx.txns.end();
    try t.expectEqual(0, cx.due.items.len);
    cx.txns.begin();
    try cx.set(a, Ear, "count", 2);
    try t.expectEqual(1, cx.due.items.len);
    cx.txns.end();
    try t.expect(!try cx.get(a, Ear, "open"));
    // Left dirty with nobody waiting, and waited for again.
    cx.unsubscribe(sub);
    cx.txns.begin();
    try cx.set(a, Ear, "count", 0);
    cx.txns.end();
    try t.expect(cx.isDirty(cx.keyOf(a, Ear, "open").?));
    try t.expectEqual(0, cx.due.items.len);
    _ = try cx.subscribe(a, Ear, "open");
    // With no memory to note it, the next end looks at all there is.
    cx.due.clearRetainingCapacity();
    cx.nodes.get(cx.keyOf(a, Ear, "open").?).?.queued = false;
    cx.due_lost = true;
    cx.txns.begin();
    cx.txns.end();
    try t.expect(!cx.isDirty(cx.keyOf(a, Ear, "open").?));
}
