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
//! - **Run-time classes** (`Registry.defineClass`: an extension's, a
//!   script's) give the same as data: `registerClass`, `addStep`, their
//!   functions a `Call`. Fields are then read and written by name with
//!   their types from the type table (`read`, `write`, on `Ctx` too).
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
//!   (text) and `dumpDot` (Graphviz); `trace` lists what the last
//!   safepoint did.
//!
//! Dependencies: a step's are declared (`reads`, and through references
//! `via`) and known before it runs; a derived value's, and any extra read
//! a step makes, are recorded as it runs (`Ctx.get`). Object IDs are not
//! dependency edges (references only).
//!
//! The `React` must not move after `attach` (the transaction layer holds a
//! pointer to it).

const std = @import("std");
const Allocator = std.mem.Allocator;
const model = @import("model.zig");
const txn = @import("txn.zig");
const Registry = model.Registry;
const Obj = model.Obj;
const RefSlot = model.RefSlot;
const TypeId = model.TypeId;
const Txns = txn.Txns;

pub const CellId = u32;

/// A node of the object-level graph: a cell (a `$state` field, a derived
/// value, a step, an effect) of one object.
pub const Key = struct { obj: Obj, cell: CellId };

pub const CellKind = enum { state, derived, step, effect };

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
/// computation on a thread of its own, committed later if still current.
pub const DeferredJob = struct {
    data: *anyopaque,
    thread: ?std.Thread = null,
    done: std.atomic.Value(bool) = .init(false),
    /// The clock when its inputs were taken.
    prepared_at: u64,
    compute: *const fn (data: *anyopaque) void,

    fn main(j: *DeferredJob) void {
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
    rt: *React,
    /// The place in order of the node being run.
    at: u32 = 0,
    runs: u64 = 0,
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
    rt: *React,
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
        try c.rt.txns.dispatch(j);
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
        const cid = c.rt.r.idOf(C) orelse return error.NoSuchType;
        if (comptime @hasField(C, name)) {
            const p = c.rt.r.partAs(C, obj) orelse return error.NoSuchType;
            // A plain field (not reactive) is read as it is.
            if (c.rt.findCell(cid, name)) |cell| try c.pull(.{ .obj = obj, .cell = cell });
            return @field(p, name);
        } else {
            const key: Key = .{ .obj = obj, .cell = c.rt.findCell(cid, name) orelse return error.NoSuchField };
            const p: *const T = @ptrCast(@alignCast((try c.pullDerived(key)).ptr));
            return p.*;
        }
    }

    /// Field or derived value `name` of `obj`'s class or one above it, up
    /// to date: `get` for a class only the type table knows.
    pub fn read(c: *Ctx, obj: Obj, name: []const u8) anyerror!Value {
        const rt = c.rt;
        const f = rt.r.fieldOf(obj, name);
        const cell = rt.cellNamed(obj, name, f) orelse {
            const at = f orelse return error.NoSuchField;
            return rt.valueAt(at);
        };
        const key: Key = .{ .obj = obj, .cell = cell };
        switch (rt.cells.items[cell].kind) {
            .state => {
                try c.pull(key);
                return rt.valueAt(f.?);
            },
            .derived => return .{ .bytes = try c.pullDerived(key), .type = rt.cells.items[cell].type },
            .step, .effect => return error.NoSuchField,
        }
    }

    /// A `$state` field brought up to date, a dependency when tracking.
    fn pull(c: *Ctx, key: Key) anyerror!void {
        const rt = c.rt;
        if (c.tracking()) try c.depend(key);
        const n = rt.nodes.get(key) orelse return;
        if (n.dirty) {
            if (c.worker != null) return error.Conflict;
            rt.ensure(key);
        }
        // Settling: a field whose step has run but not published yet (or
        // could not run) is not up to date.
        if (rt.settling) if (n.dirty or rt.writerStaged(key)) return error.Conflict;
        rt.unpoison(n);
    }

    /// The same for a derived value: its bytes.
    fn pullDerived(c: *Ctx, key: Key) anyerror![]align(16) const u8 {
        const rt = c.rt;
        if (c.tracking()) try c.depend(key);
        const n = if (c.worker != null) (rt.nodes.get(key) orelse return error.Conflict) else try rt.nodeOf(key);
        if (c.worker != null and n.dirty) return error.Conflict;
        if (!c.no_pull) rt.ensure(key);
        if (rt.settling and n.dirty) return error.Conflict;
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
            if (c.rt.nodes.get(key) == null) return error.Conflict;
        } else _ = try c.rt.nodeOf(key);
        try d.append(c.rt.al, key);
    }

    /// A step's write of a `$state` field of its own object, applied when
    /// the step returns (dropped if it fails).
    pub fn set(c: *Ctx, comptime C: type, comptime name: []const u8, value: @FieldType(C, name)) anyerror!void {
        const cell = c.rt.findCell(c.rt.r.idOf(C) orelse return error.NoSuchType, name) orelse return error.NoSuchField;
        try c.stage(cell, name, std.mem.asBytes(&value));
    }

    /// `set` for a class only the type table knows: `value` is of type
    /// `ty`, which must be the field's.
    pub fn write(c: *Ctx, name: []const u8, ty: TypeId, value: []const u8) anyerror!void {
        const f = c.rt.r.fieldOf(c.self(), name) orelse return error.NoSuchField;
        const cell = c.rt.cellNamed(c.self(), name, f) orelse return error.NotState;
        if (f.type != ty or c.rt.cells.items[cell].size != value.len) return error.WrongType;
        try c.stage(cell, name, value);
    }

    fn stage(c: *Ctx, cell: CellId, name: []const u8, value: []const u8) anyerror!void {
        const rt = c.rt;
        const st = c.staged orelse return error.NotWritable;
        for (c.allowed) |a| {
            if (a == cell) break;
        } else {
            if (model.checks) std.debug.panic("gom4z: step writes {s}, which it does not declare", .{name});
            return error.NotWritable;
        }
        const b = try rt.al.dupe(u8, value);
        errdefer rt.al.free(b);
        try st.append(rt.al, .{ .cell = cell, .bytes = b });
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
};

pub const React = struct {
    r: *Registry,
    al: Allocator,
    txns: *Txns,

    cells: std.ArrayList(Cell) = .empty,
    names: std.AutoHashMapUnmanaged(struct { TypeId, u64 }, CellId) = .empty,
    offsets: std.AutoHashMapUnmanaged(struct { TypeId, u32 }, CellId) = .empty,
    /// Step cells in class-level order (a step before those reading what
    /// it writes).
    step_order: std.ArrayList(CellId) = .empty,
    nodes: std.AutoHashMapUnmanaged(Key, *Node) = .empty,
    objects: std.AutoArrayHashMapUnmanaged(Obj, ObjInfo) = .empty,
    clock: u64 = 0,
    next_seq: u64 = 0,
    problems: std.ArrayList(Problem) = .empty,
    trace: std.ArrayList(TraceEntry) = .empty,
    /// Count of computations (derived, steps, effects) run, for tests and
    /// profiling.
    runs: u64 = 0,
    /// The nodes being computed, outermost first (to see what a loop runs
    /// through).
    stack: std.ArrayList(Key) = .empty,
    /// Threads for propagation at a transaction's end (1: on the calling
    /// thread only). Independent parts of what is observed run on separate
    /// threads; the transaction's end waits for all of them (the
    /// rendezvous). The allocator must then be thread-safe.
    threads: u16 = 1,
    /// Parts run on separate threads at the last safepoint (introspection).
    last_parts: usize = 0,

    // Idle settling: dirty branches no subscriber observes, brought up to
    // date on a low-priority thread while the host is idle.
    settler: ?std.Thread = null,
    io: ?std.Io = null,
    lock: std.Io.Mutex = .init,
    /// Set by any call on the host's side: the settler stops at the end
    /// of the node it is on and starts no other until `idle`.
    cancel: std.atomic.Value(bool) = .init(true),
    stop: std.atomic.Value(bool) = .init(false),
    wake: std.atomic.Value(u32) = .init(0),
    /// The last `wake` the settler finished with.
    done: std.atomic.Value(u32) = .init(0),
    /// True while the settler computes (the host is paused): steps' writes
    /// are staged, not applied.
    settling: bool = false,
    staged_results: std.ArrayList(StagedResult) = .empty,
    /// Nodes the settler could not do this idle period.
    settle_skip: std.AutoHashMapUnmanaged(*Node, void) = .empty,
    /// Objects to settle first (`hint`), higher first.
    hints: std.AutoHashMapUnmanaged(Obj, u32) = .empty,
    /// Asked before each node: whether settling may go on (power, heat).
    settle_policy: ?SettlePolicy = null,
    /// Nodes per idle period (0: no limit).
    settle_budget: u32 = 0,
    /// Nodes settled in the background, all told.
    settled_count: std.atomic.Value(u64) = .init(0),
    /// Stands for "no object" in the keys of effects on the whole model.
    root_byte: u8 = 0,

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
    /// Fields found written outside a transaction, all told.
    outside_writes: usize = 0,

    fn rootObj(rt: *React) Obj {
        return .{ .ptr = &rt.root_byte, .type = .none };
    }

    /// Hooks into the transaction layer; `rt` must not move afterwards.
    pub fn attach(rt: *React) Allocator.Error!void {
        try rt.txns.addHook(.{ .ctx = rt, .begin = beginHook, .end = endHook });
    }

    fn beginHook(ctx: *anyopaque, _: *Txns) void {
        const rt: *React = @ptrCast(@alignCast(ctx));
        rt.quiet();
    }

    pub fn deinit(rt: *React) void {
        rt.stopSettler();
        for (rt.staged_results.items) |*x| freeStaged(rt.al, &x.writes);
        rt.staged_results.deinit(rt.al);
        rt.settle_skip.deinit(rt.al);
        rt.hints.deinit(rt.al);
        rt.txns.removeHook(rt);
        var jd = rt.nodes.valueIterator();
        while (jd.next()) |n| rt.dropJob(n.*);
        var td = rt.nodes.valueIterator();
        while (td.next()) |n| if (n.*.teardown) |t| {
            n.*.teardown = null;
            t.run(t.ctx);
        };
        for (rt.cells.items) |c| {
            rt.al.free(c.reads);
            rt.al.free(c.via);
            rt.al.free(c.writes);
        }
        rt.cells.deinit(rt.al);
        rt.names.deinit(rt.al);
        rt.offsets.deinit(rt.al);
        rt.step_order.deinit(rt.al);
        var it = rt.nodes.valueIterator();
        while (it.next()) |n| rt.freeNode(n.*);
        rt.nodes.deinit(rt.al);
        for (rt.objects.values()) |*o| o.keys.deinit(rt.al);
        rt.objects.deinit(rt.al);
        rt.problems.deinit(rt.al);
        rt.trace.deinit(rt.al);
        rt.stack.deinit(rt.al);
    }

    fn freeNode(rt: *React, n: *Node) void {
        n.deps.deinit(rt.al);
        n.dyn.deinit(rt.al);
        n.subs.deinit(rt.al);
        if (n.memo.len > 0) rt.al.free(n.memo);
        if (n.shadow.len > 0) rt.al.free(n.shadow);
        if (n.stash.len > 0) rt.al.free(n.stash);
        rt.al.destroy(n);
    }

    fn tick(rt: *React) u64 {
        return @atomicRmw(u64, &rt.clock, .Add, 1, .monotonic) + 1;
    }

    fn now(rt: *const React) u64 {
        return @atomicLoad(u64, &rt.clock, .monotonic);
    }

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
                    const p = c.rt.r.partAs(C, obj).?;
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
    /// (`Registry.defineClass`): fields of its own part, and values derived
    /// from its objects. The names and limits are kept as given, not
    /// copied, as the type table keeps names. Nothing is taken in if
    /// something is refused.
    pub fn registerClass(rt: *React, class: TypeId, state: []const StateDef, derived: []const DerivedDef) Error!void {
        rt.quiet();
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
        rt.quiet();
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
                const j = try c.rt.al.create(J);
                errdefer c.rt.al.destroy(j);
                j.* = try d.prepare(c, c.rt.r.partAs(C, obj).?);
                return j;
            }
            fn compute(data: *anyopaque) void {
                d.compute(@as(*J, @ptrCast(@alignCast(data))));
            }
            fn commit(c: *Ctx, obj: Obj, data: *anyopaque) anyerror!void {
                return d.commit(c, c.rt.r.partAs(C, obj).?, @as(*J, @ptrCast(@alignCast(data))));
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
                if (comptime has_run) return spec.run(c, c.rt.r.partAs(C, obj).?);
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
        for (rt.objects.keys()) |o| try rt.wireCell(o, id);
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

    // ------------------------------------------------------------ nodes

    fn nodeOf(rt: *React, key: Key) Allocator.Error!*Node {
        if (rt.nodes.get(key)) |n| return n;
        const n = try rt.al.create(Node);
        errdefer rt.al.destroy(n);
        const kind = rt.cells.items[key.cell].kind;
        n.* = .{ .key = key, .seq = rt.next_seq, .dirty = kind != .state or rt.cells.items[key.cell].writer != null };
        rt.next_seq += 1;
        try rt.nodes.put(rt.al, key, n);
        const g = try rt.objects.getOrPut(rt.al, key.obj);
        if (!g.found_existing) {
            g.value_ptr.* = .{ .seq = rt.next_seq };
            rt.next_seq += 1;
        }
        try g.value_ptr.keys.append(rt.al, key.cell);
        return n;
    }

    /// The object-level node for `C`'s `name` of `obj`.
    pub fn keyOf(rt: *const React, obj: Obj, comptime C: type, comptime name: []const u8) ?Key {
        const c = rt.findCell(rt.r.idOf(C) orelse return null, name) orelse return null;
        return .{ .obj = obj, .cell = c };
    }

    /// Upstream of `key`: what it reads.
    pub fn depsOf(rt: *const React, key: Key) []const Key {
        const n = rt.nodes.get(key) orelse return &.{};
        return n.deps.items;
    }

    /// Downstream of `key`: what reads it.
    pub fn subsOf(rt: *const React, key: Key) []const Key {
        const n = rt.nodes.get(key) orelse return &.{};
        return n.subs.items;
    }

    pub fn isDirty(rt: *const React, key: Key) bool {
        const n = rt.nodes.get(key) orelse return false;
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
    fn setDeps(rt: *React, n: *Node, new: *std.ArrayList(Key)) Allocator.Error!void {
        for (n.deps.items) |d| if (!hasKey(new.items, d)) {
            if (rt.nodes.get(d)) |dn| removeKey(&dn.subs, n.key);
        };
        for (new.items) |d| if (!hasKey(n.deps.items, d)) {
            const dn = try rt.nodeOf(d);
            try dn.subs.append(rt.al, n.key);
        };
        n.deps.deinit(rt.al);
        n.deps = new.*;
        new.* = .empty;
    }

    /// A step's declared upstream for `obj`, plus what it read beyond.
    fn staticDeps(rt: *React, n: *Node, out: *std.ArrayList(Key)) Allocator.Error!void {
        try rt.declaredDeps(n, out);
        for (n.dyn.items) |k| if (!hasKey(out.items, k)) try out.append(rt.al, k);
    }

    fn declaredDeps(rt: *React, n: *Node, out: *std.ArrayList(Key)) Allocator.Error!void {
        const cell = rt.cells.items[n.key.cell];
        for (cell.reads) |c| try out.append(rt.al, .{ .obj = n.key.obj, .cell = c });
        var ts: std.ArrayList(Obj) = .empty;
        defer ts.deinit(rt.al);
        for (cell.via) |v| {
            ts.clearRetainingCapacity();
            try v.find(rt.r, n.key.obj, rt.al, &ts);
            for (ts.items) |t| if (rt.r.isA(t.type, rt.cells.items[v.target].class)) {
                const k: Key = .{ .obj = t, .cell = v.target };
                if (!hasKey(out.items, k)) try out.append(rt.al, k);
            };
        }
    }

    fn wireStep(rt: *React, n: *Node) Allocator.Error!void {
        var deps: std.ArrayList(Key) = .empty;
        errdefer deps.deinit(rt.al);
        try rt.staticDeps(n, &deps);
        try rt.setDeps(n, &deps);
    }

    fn wireCell(rt: *React, obj: Obj, c: CellId) Allocator.Error!void {
        const cell = rt.cells.items[c];
        if (obj.eql(rt.rootObj()) or cell.class == .none or !rt.r.isA(obj.type, cell.class)) return;
        switch (cell.kind) {
            .step => {
                const n = try rt.nodeOf(.{ .obj = obj, .cell = c });
                try rt.wireStep(n);
                for (cell.writes) |w| {
                    const wn = try rt.nodeOf(.{ .obj = obj, .cell = w });
                    wn.dirty = true;
                    var d: std.ArrayList(Key) = .empty;
                    errdefer d.deinit(rt.al);
                    try d.append(rt.al, n.key);
                    try rt.setDeps(wn, &d);
                }
            },
            .effect => {
                if (cell.class == .none or cell.removed) return;
                const n = try rt.nodeOf(.{ .obj = obj, .cell = c });
                try rt.wireStep(n);
            },
            else => {},
        }
    }

    /// Takes in an object made before this layer saw it (objects made in a
    /// transaction are taken in at its end).
    pub fn track(rt: *React, obj: Obj) Allocator.Error!void {
        rt.quiet();
        const g = try rt.objects.getOrPut(rt.al, obj);
        if (!g.found_existing) {
            g.value_ptr.* = .{ .seq = rt.next_seq };
            rt.next_seq += 1;
        }
        for (rt.cells.items, 0..) |_, i| try rt.wireCell(obj, @intCast(i));
    }

    fn untrack(rt: *React, obj: Obj) void {
        const kv = rt.objects.fetchOrderedRemove(obj) orelse return;
        var info = kv.value;
        defer info.keys.deinit(rt.al);
        for (info.keys.items) |c| {
            const key: Key = .{ .obj = obj, .cell = c };
            const n = (rt.nodes.fetchRemove(key) orelse continue).value;
            if (n.teardown) |t| t.run(t.ctx);
            rt.dropJob(n);
            rt.dropStaged(n);
            rt.markFrom(n);
            for (n.deps.items) |d| if (rt.nodes.get(d)) |dn| removeKey(&dn.subs, key);
            for (n.subs.items) |s| if (rt.nodes.get(s)) |sn| {
                removeKey(&sn.deps, key);
                removeKey(&sn.dyn, key);
            };
            rt.freeNode(n);
        }
    }

    // ------------------------------------------------------ propagation

    /// Marks everything downstream of `n` dirty (push): nothing is
    /// recomputed.
    fn markFrom(rt: *React, n: *const Node) void {
        var stack: std.ArrayList(Key) = .empty;
        defer stack.deinit(rt.al);
        stack.appendSlice(rt.al, n.subs.items) catch return rt.markAllSlow(n);
        while (stack.pop()) |k| {
            const sn = rt.nodes.get(k) orelse continue;
            if (sn.dirty) continue;
            sn.dirty = true;
            stack.appendSlice(rt.al, sn.subs.items) catch return;
        }
    }

    fn markAllSlow(rt: *React, n: *const Node) void {
        for (n.subs.items) |k| if (rt.nodes.get(k)) |sn| {
            if (!sn.dirty) {
                sn.dirty = true;
                rt.markAllSlow(sn);
            }
        };
    }

    fn changed(rt: *React, key: Key, w: ?*Worker) void {
        const n = rt.nodes.get(key) orelse return;
        n.changed_at = rt.tick();
        // In a worker, downstream is dirty already (the push at the
        // transaction's end marked it), and nodes downstream in its part
        // come later in its order: nothing to mark.
        if (w == null) rt.markFrom(n);
    }

    fn problem(rt: *React, key: Key, err: anyerror) void {
        rt.problemIn(null, key, err);
    }

    fn problemIn(rt: *React, w: ?*Worker, key: Key, err: anyerror) void {
        if (w) |wk| {
            wk.problems.append(rt.al, .{ .order = wk.at, .p = .{ .key = key, .err = err } }) catch {};
        } else rt.problems.append(rt.al, .{ .key = key, .err = err }) catch {};
        rt.noteIn(w, if (err == error.Cycle) .cycle else .failed, key);
    }

    fn note(rt: *React, ev: Event, key: Key) void {
        rt.noteIn(null, ev, key);
    }

    fn noteIn(rt: *React, w: ?*Worker, ev: Event, key: Key) void {
        if (w) |wk| {
            wk.trace.append(rt.al, .{ .order = wk.at, .e = .{ .event = ev, .key = key } }) catch {};
        } else rt.trace.append(rt.al, .{ .event = ev, .key = key }) catch {};
    }

    /// The problem flagged on `key` since the last safepoint began, if any.
    pub fn problemOf(rt: *const React, key: Key) ?anyerror {
        for (rt.problems.items) |p| if (p.key.obj.eql(key.obj) and p.key.cell == key.cell) return p.err;
        return null;
    }

    /// Brings `key` up to date (pull): what is dirty upstream first, then
    /// it, only if something it read changed.
    pub fn ensure(rt: *React, key: Key) void {
        const n = rt.nodes.get(key) orelse return;
        // A field whose writing step is running now: reached round a loop
        // (dirty or not, as on the first run, before anything was marked).
        const kc = rt.cells.items[key.cell];
        if (kc.kind == .state) if (kc.writer) |wc| {
            const wk: Key = .{ .obj = key.obj, .cell = wc };
            if (rt.nodes.get(wk)) |wn| if (wn.computing) {
                rt.closeLoop(wk, wn);
                return;
            };
        };
        if (!n.dirty) return;
        if (n.computing) {
            // A loop. Allowed only when every step on it opted in to
            // iterative calculation: then this read sees the value from the
            // last round, and the outer run goes round again.
            rt.closeLoop(key, n);
            return;
        }
        n.computing = true;
        defer n.computing = false;
        rt.stack.append(rt.al, key) catch {};
        defer _ = rt.stack.pop();
        const cell = rt.cells.items[key.cell];
        switch (cell.kind) {
            .state => {
                if (cell.writer) |w| rt.ensure(.{ .obj = key.obj, .cell = w });
                n.dirty = false;
            },
            .derived, .step => {
                rt.pullOnce(n, cell);
                if (!n.loop_hit) return;
                const rounds = n.loop_rounds;
                // Iterating: round again while the writes change.
                var round: u16 = 1;
                while (n.loop_hit and n.changed_last) : (round += 1) {
                    if (round >= rounds) {
                        rt.problem(key, error.NotConverging);
                        break;
                    }
                    n.loop_hit = false;
                    n.dirty = true;
                    rt.markFrom(n);
                    rt.pullOnce(n, cell);
                }
                n.loop_hit = false;
                n.loop_rounds = 0;
            },
            .effect => {},
        }
    }

    fn pullOnce(rt: *React, n: *Node, cell: Cell) void {
        var any = !n.ran;
        var i: usize = 0;
        while (i < n.deps.items.len) : (i += 1) {
            const d = n.deps.items[i];
            rt.ensure(d);
            if (rt.nodes.get(d)) |dn| if (dn.changed_at > n.verified_at) {
                any = true;
            };
        }
        if (!any) {
            n.dirty = false;
            n.changed_last = false;
            n.verified_at = rt.now();
            return;
        }
        _ = if (cell.kind == .derived) rt.runDerived(n, cell, null) else rt.runStep(n, cell, null);
    }

    /// A read reached `key` while it runs: a loop. Allowed when at least
    /// one step on it can end the calculation (opted in with `.iterate`):
    /// this read sees the last round's value and `key` goes round again
    /// (in `ensure`) until nothing it writes changes. Otherwise a cycle.
    fn closeLoop(rt: *React, key: Key, n: *Node) void {
        const rounds = rt.loopRounds(key);
        if (rounds == 0) return rt.problem(key, error.Cycle);
        n.loop_hit = true;
        n.loop_rounds = @max(n.loop_rounds, rounds);
    }

    /// The largest round limit among the steps on the loop from `key` to
    /// the top of the pull stack; 0 if none of them opted in.
    fn loopRounds(rt: *const React, key: Key) u16 {
        var rounds: u16 = 0;
        var i = rt.stack.items.len;
        while (i > 0) {
            i -= 1;
            const k = rt.stack.items[i];
            const c = rt.cells.items[k.cell];
            if (c.kind == .step) rounds = @max(rounds, c.iterate_rounds);
            if (k.obj.eql(key.obj) and k.cell == key.cell) return rounds;
        }
        return 0;
    }

    /// Runs a derived value; false if a worker must leave it to the serial
    /// pass (it read something not yet up to date in its part).
    fn runDerived(rt: *React, n: *Node, cell: Cell, w: ?*Worker) bool {
        if (cell.call) |f| if (f.serial and (w != null or rt.settling)) return false;
        const buf = rt.al.alignedAlloc(u8, memo_align, cell.size) catch {
            rt.problemIn(w, n.key, error.OutOfMemory);
            return true;
        };
        var deps: std.ArrayList(Key) = .empty;
        defer deps.deinit(rt.al);
        var ctx: Ctx = .{ .rt = rt, .key = n.key, .deps = &deps, .worker = w };
        const had_err = n.err != null;
        const res = if (cell.call) |f| f.run(f.ctx, &ctx, n.key.obj, buf) else cell.compute.?(&ctx, n.key.obj, buf);
        if (w != null or rt.settling) if (res) |_| {} else |e| if (e == error.Conflict) {
            rt.al.free(buf);
            return false;
        };
        if (w) |wk| wk.runs += 1 else rt.runs += 1;
        if (w) |wk| {
            wk.deps.append(rt.al, .{ .n = n, .deps = deps }) catch rt.problemIn(w, n.key, error.OutOfMemory);
            deps = .empty;
        } else rt.setDeps(n, &deps) catch |e| rt.problem(n.key, e);
        n.dirty = false;
        if (res) |_| {
            n.err = null;
            if (n.ran and !had_err and cell.eql(n.memo, buf)) {
                rt.al.free(buf);
                n.changed_last = false;
                rt.noteIn(w, .cutoff, n.key);
            } else {
                if (n.memo.len > 0) rt.al.free(n.memo);
                n.memo = buf;
                n.changed_last = true;
                n.changed_at = rt.tick();
                rt.noteIn(w, .ran, n.key);
            }
        } else |e| {
            rt.al.free(buf);
            if (!had_err or n.err.? != e) n.changed_at = rt.tick();
            n.err = e;
            rt.problemIn(w, n.key, e);
        }
        n.ran = true;
        n.verified_at = rt.now();
        return true;
    }

    /// Runs a step (or, for a deferred step, starts its job); false as
    /// `runDerived`.
    fn runStep(rt: *React, n: *Node, cell: Cell, w: ?*Worker) bool {
        if (cell.deferred != null) {
            // Costly steps are never started by the settler.
            if (rt.settling) return false;
            return rt.startDeferred(n, cell, w);
        }
        if (cell.call) |f| if (f.serial and (w != null or rt.settling)) return false;
        var staged: std.ArrayList(Staged) = .empty;
        defer {
            for (staged.items) |s| rt.al.free(s.bytes);
            staged.deinit(rt.al);
        }
        var dyn: std.ArrayList(Key) = .empty;
        defer dyn.deinit(rt.al);
        var ctx: Ctx = .{ .rt = rt, .key = n.key, .deps = &dyn, .staged = &staged, .allowed = cell.writes, .worker = w };
        const res = if (cell.call) |f| f.run(f.ctx, &ctx, n.key.obj, &.{}) else cell.run.?(&ctx, n.key.obj);
        if (w != null or rt.settling) if (res) |_| {} else |e| if (e == error.Conflict) return false;
        if (w) |wk| wk.runs += 1 else rt.runs += 1;
        rt.recordDyn(n, dyn.items, w);
        n.dirty = false;
        n.ran = true;
        n.verified_at = rt.now();
        if (res) |_| {
            n.err = null;
            rt.noteIn(w, .ran, n.key);
            if (rt.settling) {
                // Not written in place: kept for the next safepoint.
                if (rt.anyDiffers(n.key.obj, staged.items)) {
                    rt.staged_results.append(rt.al, .{ .n = n, .at = n.verified_at, .writes = staged }) catch return true;
                    staged = .empty;
                    n.staged = true;
                }
            } else {
                n.changed_last = rt.anyDiffers(n.key.obj, staged.items);
                rt.applyStaged(n.key.obj, staged.items, w);
            }
        } else |e| {
            n.err = e;
            rt.problemIn(w, n.key, e);
        }
        return true;
    }

    /// Reads beyond a step's declaration become dependencies too.
    fn recordDyn(rt: *React, n: *Node, was_read: []const Key, w: ?*Worker) void {
        var declared: std.ArrayList(Key) = .empty;
        defer declared.deinit(rt.al);
        rt.declaredDeps(n, &declared) catch {};
        var extra: std.ArrayList(Key) = .empty;
        for (was_read) |k| if (!hasKey(declared.items, k)) {
            extra.append(rt.al, k) catch {};
        };
        n.dyn.deinit(rt.al);
        n.dyn = extra;
        if (w) |wk| {
            wk.rewire.append(rt.al, n) catch rt.problemIn(w, n.key, error.OutOfMemory);
        } else rt.wireStep(n) catch |e| rt.problem(n.key, e);
    }

    fn applyStaged(rt: *React, obj: Obj, staged: []const Staged, w: ?*Worker) void {
        for (staged) |s| {
            const wc = rt.cells.items[s.cell];
            const part = rt.r.part(obj, wc.class) orelse continue;
            const field = part[wc.offset..][0..wc.size];
            const key: Key = .{ .obj = obj, .cell = s.cell };
            const wn = rt.nodes.get(key);
            if (wn) |n| rt.unpoison(n);
            if (wc.eql(field, s.bytes)) {
                rt.noteIn(w, .cutoff, key);
                continue;
            }
            @memcpy(field, s.bytes);
            if (wn) |n| if (n.shadow.len == field.len) @memcpy(n.shadow, field);
            rt.noteIn(w, .wrote, key);
            rt.changed(key, w);
        }
    }

    // ------------------------------------------------------- public API

    /// `C`'s field or derived value `name` of `obj`, up to date (a pull).
    pub fn get(rt: *React, obj: Obj, comptime C: type, comptime name: []const u8) anyerror!ValueOf(C, name) {
        rt.quiet();
        var c: Ctx = .{ .rt = rt };
        return c.get(obj, C, name);
    }

    /// `get` by name alone, for a class only the type table knows.
    pub fn read(rt: *React, obj: Obj, name: []const u8) anyerror!Value {
        rt.quiet();
        var c: Ctx = .{ .rt = rt };
        return c.read(obj, name);
    }

    /// The value a derived value had when it could last be worked out, as it
    /// is, not brought up to date: what to show while `read` gives an error.
    /// Null: it never could be.
    pub fn last(rt: *const React, obj: Obj, name: []const u8) ?Value {
        const id = rt.findCell(obj.type, name) orelse return null;
        const cell = rt.cells.items[id];
        const n = rt.nodes.get(.{ .obj = obj, .cell = id }) orelse return null;
        if (cell.kind != .derived or !n.ran or (n.memo.len == 0 and cell.size > 0)) return null;
        return .{ .bytes = n.memo, .type = cell.type };
    }

    /// The cell `name` of `obj`, `f` being the field of that name if there
    /// is one: null when that field is no `$state`, also when it hides one
    /// of a class above.
    fn cellNamed(rt: *const React, obj: Obj, name: []const u8, f: ?model.FieldAt) ?CellId {
        const id = rt.findCell(obj.type, name) orelse return null;
        const at = f orelse return id;
        const c = rt.cells.items[id];
        if (c.kind != .state) return null;
        return if (@intFromPtr(rt.r.part(obj, c.class).?.ptr) + c.offset == @intFromPtr(at.ptr)) id else null;
    }

    fn valueAt(rt: *const React, at: model.FieldAt) Value {
        const p: [*]const u8 = @ptrCast(at.ptr);
        return .{ .bytes = p[0..rt.r.get(at.type).?.size], .type = at.type };
    }

    /// `set` by name: `value` is of type `ty`, which must be the field's.
    pub fn write(rt: *React, obj: Obj, name: []const u8, ty: TypeId, value: []const u8) Error!void {
        if (!rt.txns.isOpen()) return error.NotInTransaction;
        const f = rt.r.fieldOf(obj, name) orelse return error.NoSuchField;
        const c = rt.cells.items[rt.cellNamed(obj, name, f) orelse return error.NotState];
        if (c.writer != null) return error.WrittenByStep;
        if (f.type != ty or value.len != c.size) return error.WrongType;
        if (c.param) |p| if (!p.allows(value)) return error.OutOfRange;
        const to = rt.r.part(obj, c.class).?[c.offset..][0..c.size];
        // The value it has: nothing to follow.
        if (std.mem.eql(u8, to, value)) return;
        @memcpy(to, value);
        try rt.wroteNow(obj, c);
    }

    /// `write` of a `$state` field that is a reference.
    pub fn writeRef(rt: *React, obj: Obj, name: []const u8, to: ?Obj) Error!void {
        if (!rt.txns.isOpen()) return error.NotInTransaction;
        const f = rt.r.fieldOf(obj, name) orelse return error.NoSuchField;
        const target = switch (rt.r.get(f.type).?.type) {
            .ref => |t| t,
            else => return error.WrongType,
        };
        if (to) |o| if (target != .none and !rt.r.isA(o.type, target)) return error.WrongType;
        const c = rt.cells.items[rt.cellNamed(obj, name, f) orelse return error.NotState];
        if (c.writer != null) return error.WrittenByStep;
        try rt.txns.setRef(obj, @ptrCast(@alignCast(f.ptr)), to);
        try rt.wroteNow(obj, c);
    }

    /// Logs a write, and marks what is downstream at once, so that a read
    /// later in the same transaction sees it.
    fn wroteNow(rt: *React, obj: Obj, c: Cell) Error!void {
        try rt.txns.wrote(obj, c.class, c.offset, c.size);
        const key: Key = .{ .obj = obj, .cell = rt.offsets.get(.{ c.class, c.offset }) orelse return };
        const n = rt.nodes.get(key) orelse return;
        n.marked += 1;
        rt.changed(key, null);
    }

    /// `subscribe` by name; a step's name keeps the step itself run.
    pub fn subscribeTo(rt: *React, obj: Obj, name: []const u8) Error!Sub {
        rt.quiet();
        return rt.observe(.{ .obj = obj, .cell = rt.findCell(obj.type, name) orelse return error.NoSuchField });
    }

    fn observe(rt: *React, key: Key) Allocator.Error!Sub {
        (try rt.nodeOf(key)).subscribers += 1;
        return .{ .key = key };
    }

    /// An action's write of a `$state` field (inside a transaction),
    /// within its limits if it is a parameter.
    pub fn set(rt: *React, obj: Obj, comptime C: type, comptime name: []const u8, value: @FieldType(C, name)) Error!void {
        if (!rt.txns.isOpen()) return error.NotInTransaction;
        if (rt.findCell(rt.r.idOf(C) orelse return error.NoSuchType, name)) |c| {
            if (rt.cells.items[c].writer != null) return error.WrittenByStep;
            if (rt.cells.items[c].param) |p| if (!p.allows(std.mem.asBytes(&value))) return error.OutOfRange;
        }
        try rt.txns.set(obj, C, name, value);
        const n = rt.nodes.get(rt.keyOf(obj, C, name) orelse return) orelse return;
        n.marked += 1;
        rt.changed(n.key, null);
    }

    /// Keeps `C`'s `name` of `obj` observed: it is brought up to date at
    /// each transaction's end.
    pub fn subscribe(rt: *React, obj: Obj, comptime C: type, comptime name: []const u8) Error!Sub {
        rt.quiet();
        return rt.observe(rt.keyOf(obj, C, name) orelse return error.NoSuchField);
    }

    pub fn unsubscribe(rt: *React, s: Sub) void {
        rt.quiet();
        const n = rt.nodes.get(s.key) orelse return;
        n.subscribers -|= 1;
    }

    fn endHook(ctx: *anyopaque, _: *Txns, rec: *const txn.Record) anyerror!void {
        const rt: *React = @ptrCast(@alignCast(ctx));
        try rt.safepoint(rec);
    }

    /// The transaction's end: structure, then push, then observed pulls.
    fn safepoint(rt: *React, rec: *const txn.Record) !void {
        rt.trace.clearRetainingCapacity();
        rt.problems.clearRetainingCapacity();
        rt.unpoisonAll();
        if (rt.check_writes) try rt.checkOutsideWrites(rec);
        rt.publishStaged();
        for (rec.changes) |c| switch (c) {
            .created => |o| try rt.track(o),
            .ref => |x| try rt.rewire(x.holder),
            .refs => |o| try rt.rewire(o),
            .destroyed => |o| rt.untrack(o),
        };
        for (rec.writes) |w| {
            const c = rt.offsets.get(.{ w.class, w.offset }) orelse continue;
            const key: Key = .{ .obj = w.obj, .cell = c };
            if (rt.nodes.get(key) == null) continue;
            rt.note(.wrote, key);
            const n = rt.nodes.get(key).?;
            if (n.marked > 0) n.marked -= 1 else rt.changed(key, null);
        }
        try rt.runEffects(.pre);
        try rt.pullObserved();
        try rt.runEffects(.post);
        if (rt.check_writes) try rt.takeShadows();
        if (rt.poison_dirty and rt.settler == null) try rt.poisonDirty();
    }

    // --------------------------------------------------- debugging aids

    /// A `$state` node's field bytes; null if the object no longer has it.
    fn fieldOf(rt: *const React, n: *const Node) ?[]u8 {
        const c = rt.cells.items[n.key.cell];
        if (c.kind != .state or n.key.obj.type == .none) return null;
        const part = rt.r.part(n.key.obj, c.class) orelse return null;
        return part[c.offset..][0..c.size];
    }

    const poison_byte: u8 = 0xaa;

    /// Puts a poisoned field's real bytes back.
    fn unpoison(rt: *React, n: *Node) void {
        if (n.stash.len == 0) return;
        if (rt.fieldOf(n)) |f| {
            std.valgrind.memcheck.makeMemDefined(f);
            if (std.mem.allEqual(u8, f, poison_byte)) @memcpy(f, n.stash);
        }
        rt.al.free(n.stash);
        n.stash = &.{};
    }

    fn unpoisonAll(rt: *React) void {
        var it = rt.nodes.valueIterator();
        while (it.next()) |n| rt.unpoison(n.*);
    }

    /// Fills every dirty step output with the poison pattern (its bytes
    /// kept aside).
    fn poisonDirty(rt: *React) Allocator.Error!void {
        var it = rt.nodes.valueIterator();
        while (it.next()) |np| {
            const n = np.*;
            if (!n.dirty or n.stash.len != 0 or n.job != null or n.staged) continue;
            if (rt.cells.items[n.key.cell].writer == null) continue;
            const f = rt.fieldOf(n) orelse continue;
            n.stash = try rt.al.dupe(u8, f);
            @memset(f, poison_byte);
            std.valgrind.memcheck.makeMemUndefined(f);
        }
    }

    /// Every `$state` field's bytes, as this safepoint leaves them.
    fn takeShadows(rt: *React) Allocator.Error!void {
        var it = rt.nodes.valueIterator();
        while (it.next()) |np| {
            const n = np.*;
            const f = rt.fieldOf(n) orelse continue;
            if (n.shadow.len != f.len) {
                if (n.shadow.len > 0) rt.al.free(n.shadow);
                n.shadow = &.{};
                n.shadow = try rt.al.dupe(u8, f);
            } else @memcpy(n.shadow, f);
        }
    }

    /// A `$state` field written on purpose without propagating (what reads
    /// it is not marked): the write outside a transaction `check_writes`
    /// would otherwise report. For a host recording a value its steps
    /// already took into account.
    pub fn setQuiet(rt: *React, obj: Obj, comptime C: type, comptime name: []const u8, value: @FieldType(C, name)) void {
        const p = rt.r.partAs(C, obj) orelse @panic("gom4z: setQuiet on an object that is not a " ++ @typeName(C));
        @field(p, name) = value;
        const cid = rt.r.idOf(C) orelse return;
        const cell = rt.findCell(cid, name) orelse return;
        const n = rt.nodes.get(.{ .obj = obj, .cell = cell }) orelse return;
        if (n.shadow.len == @sizeOf(@FieldType(C, name))) @memcpy(n.shadow, std.mem.asBytes(&@field(p, name)));
    }

    /// `$state` fields changed since the last safepoint with no write
    /// logged: problems, and logged.
    fn checkOutsideWrites(rt: *React, rec: *const txn.Record) Allocator.Error!void {
        var logged: std.AutoHashMapUnmanaged(Key, void) = .empty;
        defer logged.deinit(rt.al);
        for (rec.writes) |w| {
            const c = rt.offsets.get(.{ w.class, w.offset }) orelse continue;
            try logged.put(rt.al, .{ .obj = w.obj, .cell = c }, {});
        }
        var destroyed: std.AutoHashMapUnmanaged(Obj, void) = .empty;
        defer destroyed.deinit(rt.al);
        for (rec.changes) |c| switch (c) {
            .destroyed => |o| try destroyed.put(rt.al, o, {}),
            else => {},
        };
        var it = rt.nodes.valueIterator();
        while (it.next()) |np| {
            const n = np.*;
            if (n.shadow.len == 0 or logged.contains(n.key) or destroyed.contains(n.key.obj)) continue;
            const f = rt.fieldOf(n) orelse continue;
            if (std.mem.eql(u8, f, n.shadow)) continue;
            rt.outside_writes += 1;
            rt.problem(n.key, error.WrittenOutsideTransaction);
            var b: [160]u8 = undefined;
            std.log.scoped(.gom).warn("$state {s} changed outside a transaction (not propagated): write it with Txns.set", .{rt.cellName(n.key, &b)});
            // Reported only: a debug check never changes what runs (a
            // release build would not see it either).
            @memcpy(n.shadow, f);
        }
    }

    /// The dirty effects of one kind, in creation order: each runs (its
    /// last teardown first) if something it read changed.
    fn runEffects(rt: *React, when: When) Allocator.Error!void {
        var due: std.ArrayList(*Node) = .empty;
        defer due.deinit(rt.al);
        var it = rt.nodes.valueIterator();
        while (it.next()) |np| {
            const n = np.*;
            const cell = rt.cells.items[n.key.cell];
            if (cell.kind == .effect and cell.when == when and !cell.removed and n.dirty) try due.append(rt.al, n);
        }
        std.mem.sort(*Node, due.items, {}, lessSeq);
        for (due.items) |n| {
            const cell = rt.cells.items[n.key.cell];
            var any = !n.ran;
            for (n.deps.items) |d| {
                if (when == .post) rt.ensure(d);
                if (rt.nodes.get(d)) |dn| if (dn.changed_at > n.verified_at) {
                    any = true;
                };
            }
            if (any) rt.runEffect(n, cell, when == .pre) else {
                n.dirty = false;
                n.verified_at = rt.now();
            }
        }
    }

    fn runEffect(rt: *React, n: *Node, cell: Cell, pre: bool) void {
        if (n.teardown) |t| {
            n.teardown = null;
            t.run(t.ctx);
        }
        rt.runs += 1;
        var dyn: std.ArrayList(Key) = .empty;
        defer dyn.deinit(rt.al);
        var ctx: Ctx = .{ .rt = rt, .key = n.key, .deps = &dyn, .no_pull = pre, .is_effect = true };
        const res = cell.effect.?(&ctx, n.key.obj);
        var declared: std.ArrayList(Key) = .empty;
        defer declared.deinit(rt.al);
        rt.declaredDeps(n, &declared) catch {};
        var extra: std.ArrayList(Key) = .empty;
        for (dyn.items) |k| if (!hasKey(declared.items, k)) {
            extra.append(rt.al, k) catch {};
        };
        n.dyn.deinit(rt.al);
        n.dyn = extra;
        rt.wireStep(n) catch |e| rt.problem(n.key, e);
        n.dirty = false;
        n.ran = true;
        n.verified_at = rt.now();
        if (res) |td| {
            n.err = null;
            n.teardown = td;
            rt.note(.effect, n.key);
        } else |e| {
            n.err = e;
            rt.problem(n.key, e);
        }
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
                if (comptime has_on) return spec.run(c, c.rt.r.partAs(spec.on, obj).?);
                return spec.run(c);
            }
        };
        const when: When = if (comptime @hasField(S, "when")) spec.when else .post;
        const id = try rt.addCell(.{ .kind = .effect, .class = cid, .name = spec.name, .reads = reads, .via = via, .writes = try rt.al.alloc(CellId, 0), .when = when, .effect = W.run });
        if (has_on) {
            for (rt.objects.keys()) |o| try rt.wireCell(o, id);
        } else {
            _ = try rt.nodeOf(.{ .obj = rt.rootObj(), .cell = id });
        }
        return id;
    }

    fn resolveAny(rt: *React, cid: TypeId, names: []const []const u8) Error![]CellId {
        var out = try rt.al.alloc(CellId, names.len);
        errdefer rt.al.free(out);
        for (names, 0..) |n, i| out[i] = rt.findCell(cid, n) orelse return error.NoSuchField;
        return out;
    }

    /// Removes an effect: each object's teardown runs, it never runs again.
    pub fn removeEffect(rt: *React, id: CellId) void {
        rt.quiet();
        rt.cells.items[id].removed = true;
        var keys: std.ArrayList(Key) = .empty;
        defer keys.deinit(rt.al);
        var it = rt.nodes.keyIterator();
        while (it.next()) |k| if (k.cell == id) keys.append(rt.al, k.*) catch {};
        for (keys.items) |k| {
            const n = (rt.nodes.fetchRemove(k) orelse continue).value;
            if (n.teardown) |t| t.run(t.ctx);
            for (n.deps.items) |d| if (rt.nodes.get(d)) |dn| removeKey(&dn.subs, k);
            if (rt.objects.getPtr(k.obj)) |info| {
                for (info.keys.items, 0..) |c, i| if (c == id) {
                    _ = info.keys.swapRemove(i);
                    break;
                };
            }
            rt.freeNode(n);
        }
    }

    fn rewire(rt: *React, holder: Obj) Allocator.Error!void {
        const info = rt.objects.getPtr(holder) orelse return;
        for (info.keys.items) |c| if (rt.cells.items[c].kind == .step) {
            const n = rt.nodes.get(.{ .obj = holder, .cell = c }) orelse continue;
            const before = try rt.al.dupe(Key, n.deps.items);
            defer rt.al.free(before);
            try rt.wireStep(n);
            // Reading other objects (or in another order): run again even
            // if nothing it now reads was written since it last ran.
            const same = before.len == n.deps.items.len and for (before, n.deps.items) |a, b| {
                if (!a.obj.eql(b.obj) or a.cell != b.cell) break false;
            } else true;
            if (!same) n.ran = false;
            n.dirty = true;
            rt.markFrom(n);
        };
    }

    fn lessSeq(_: void, a: *Node, b: *Node) bool {
        return a.seq < b.seq;
    }

    /// Every dirty node an active subscriber observes (and what dirty
    /// post-update effects read), brought up to date: independent parts on
    /// separate threads when `threads` > 1, then the rest in creation
    /// order.
    fn pullObserved(rt: *React) Allocator.Error!void {
        var want: std.ArrayList(*Node) = .empty;
        defer want.deinit(rt.al);
        var it = rt.nodes.valueIterator();
        while (it.next()) |np| {
            const n = np.*;
            if (!n.dirty) continue;
            const cell = rt.cells.items[n.key.cell];
            if (cell.kind == .effect) {
                if (cell.when == .post and !cell.removed) for (n.deps.items) |d| if (rt.nodes.get(d)) |dn| if (dn.dirty) try want.append(rt.al, dn);
            } else if (n.subscribers > 0) try want.append(rt.al, n);
        }
        std.mem.sort(*Node, want.items, {}, lessSeq);
        rt.last_parts = 0;
        if (rt.threads > 1 and want.items.len > 1) try rt.concurrent(want.items);
        for (want.items) |n| rt.ensure(n.key);
    }

    fn visit(rt: *React, n: *Node, seen: *std.AutoHashMapUnmanaged(*Node, u8), order: *std.ArrayList(*Node)) Allocator.Error!void {
        if (!n.dirty or rt.cells.items[n.key.cell].kind == .effect) return;
        const g = try seen.getOrPut(rt.al, n);
        if (g.found_existing) return; // done, or on the path (a loop: left to the serial pass)
        g.value_ptr.* = 1;
        for (n.deps.items) |d| if (rt.nodes.get(d)) |dn| try rt.visit(dn, seen, order);
        seen.putAssumeCapacity(n, 2);
        n.order = @intCast(order.items.len);
        try order.append(rt.al, n);
    }

    fn find(parent: []u32, i: u32) u32 {
        var x = i;
        while (parent[x] != x) {
            parent[x] = parent[parent[x]];
            x = parent[x];
        }
        return x;
    }

    /// Plans what `roots` need (everything dirty upstream, upstream first),
    /// splits it into parts sharing no node, runs the parts on worker
    /// threads, and waits for all of them (the rendezvous). What a worker
    /// could not run (it read something of another part, or not yet up to
    /// date) is left dirty for the serial pass.
    fn concurrent(rt: *React, roots: []const *Node) Allocator.Error!void {
        var seen: std.AutoHashMapUnmanaged(*Node, u8) = .empty;
        defer seen.deinit(rt.al);
        var order: std.ArrayList(*Node) = .empty;
        defer order.deinit(rt.al);
        for (roots) |n| try rt.visit(n, &seen, &order);
        const len: u32 = @intCast(order.items.len);
        if (len < 2) return;
        const parent = try rt.al.alloc(u32, len);
        defer rt.al.free(parent);
        for (parent, 0..) |*p, i| p.* = @intCast(i);
        for (order.items, 0..) |n, i| for (n.deps.items) |d| if (rt.nodes.get(d)) |dn| if ((seen.get(dn) orelse 0) == 2) {
            const a = find(parent, @intCast(i));
            const b = find(parent, dn.order);
            if (a != b) parent[@max(a, b)] = @min(a, b);
        };
        // Parts, numbered by their first node in order.
        var parts: std.ArrayList(std.ArrayList(*Node)) = .empty;
        defer {
            for (parts.items) |*p| p.deinit(rt.al);
            parts.deinit(rt.al);
        }
        var index = try rt.al.alloc(u32, len);
        defer rt.al.free(index);
        @memset(index, no_comp);
        for (order.items, 0..) |n, i| {
            const root = find(parent, @intCast(i));
            if (index[root] == no_comp) {
                index[root] = @intCast(parts.items.len);
                try parts.append(rt.al, .empty);
            }
            n.comp = index[root];
            try parts.items[index[root]].append(rt.al, n);
        }
        defer for (order.items) |n| {
            n.comp = no_comp;
        };
        if (parts.items.len < 2) return;
        rt.last_parts = parts.items.len;

        const nw = @min(rt.threads, parts.items.len);
        const workers = try rt.al.alloc(Worker, nw);
        defer {
            for (workers) |*w| w.deinit(rt.al);
            rt.al.free(workers);
        }
        for (workers) |*w| w.* = .{ .rt = rt };
        var next: std.atomic.Value(usize) = .init(0);
        const threads = try rt.al.alloc(?std.Thread, nw);
        defer rt.al.free(threads);
        @memset(threads, null);
        for (threads[1..], workers[1..]) |*t, *w| t.* = std.Thread.spawn(.{}, work, .{ w, parts.items, &next }) catch null;
        work(&workers[0], parts.items, &next);
        for (threads) |t| if (t) |th| th.join(); // the rendezvous

        // Applied in order, on this thread: recorded dependencies, the
        // trace and problems, then what must run serially.
        var retry: std.ArrayList(*Node) = .empty;
        defer retry.deinit(rt.al);
        var trace: std.ArrayList(struct { order: u32, e: TraceEntry }) = .empty;
        defer trace.deinit(rt.al);
        var probs: std.ArrayList(struct { order: u32, p: Problem }) = .empty;
        defer probs.deinit(rt.al);
        for (workers) |*w| {
            rt.runs += w.runs;
            for (w.deps.items) |*d| rt.setDeps(d.n, &d.deps) catch {};
            for (w.rewire.items) |n| rt.wireStep(n) catch {};
            try retry.appendSlice(rt.al, w.retry.items);
            for (w.trace.items) |t| try trace.append(rt.al, .{ .order = t.order, .e = t.e });
            for (w.problems.items) |p| try probs.append(rt.al, .{ .order = p.order, .p = p.p });
        }
        const T = @TypeOf(trace.items[0]);
        std.mem.sort(T, trace.items, {}, struct {
            fn f(_: void, a: T, b: T) bool {
                return a.order < b.order;
            }
        }.f);
        for (trace.items) |t| try rt.trace.append(rt.al, t.e);
        const P = @TypeOf(probs.items[0]);
        std.mem.sort(P, probs.items, {}, struct {
            fn f(_: void, a: P, b: P) bool {
                return a.order < b.order;
            }
        }.f);
        for (probs.items) |p| try rt.problems.append(rt.al, p.p);
        std.mem.sort(*Node, retry.items, {}, struct {
            fn f(_: void, a: *Node, b: *Node) bool {
                return a.order < b.order;
            }
        }.f);
        for (retry.items) |n| rt.ensure(n.key);
    }

    fn work(w: *Worker, parts: []const std.ArrayList(*Node), next: *std.atomic.Value(usize)) void {
        const rt = w.rt;
        while (true) {
            const i = next.fetchAdd(1, .acq_rel);
            if (i >= parts.len) return;
            nodes: for (parts[i].items) |n| {
                w.at = n.order;
                if (!n.dirty) continue;
                var any = !n.ran;
                for (n.deps.items) |d| if (rt.nodes.get(d)) |dn| {
                    if (dn.dirty) {
                        w.retry.append(rt.al, n) catch {};
                        continue :nodes;
                    }
                    if (dn.changed_at > n.verified_at) any = true;
                };
                const cell = rt.cells.items[n.key.cell];
                switch (cell.kind) {
                    .state => n.dirty = false,
                    .derived, .step => {
                        if (!any) {
                            n.dirty = false;
                            n.verified_at = rt.now();
                            continue;
                        }
                        const ok = if (cell.kind == .derived) rt.runDerived(n, cell, w) else rt.runStep(n, cell, w);
                        if (!ok) w.retry.append(rt.al, n) catch {};
                    },
                    .effect => {},
                }
            }
        }
    }

    // ---------------------------------------------------- deferred steps

    fn startDeferred(rt: *React, n: *Node, cell: Cell, w: ?*Worker) bool {
        if (n.job != null) {
            // Still running: its result is checked against its inputs when
            // it arrives.
            n.dirty = false;
            return true;
        }
        var dyn: std.ArrayList(Key) = .empty;
        defer dyn.deinit(rt.al);
        var ctx: Ctx = .{ .rt = rt, .key = n.key, .deps = &dyn, .worker = w };
        const at = rt.now();
        const data = cell.deferred.?.prepare(&ctx, n.key.obj) catch |e| {
            if (e == error.Conflict and w != null) return false;
            rt.recordDyn(n, dyn.items, w);
            n.dirty = false;
            n.ran = true;
            n.err = e;
            rt.problemIn(w, n.key, e);
            return true;
        };
        if (w) |wk| wk.runs += 1 else rt.runs += 1;
        rt.recordDyn(n, dyn.items, w);
        n.dirty = false;
        n.ran = true;
        n.verified_at = at;
        const job = rt.al.create(DeferredJob) catch {
            cell.deferred.?.free(rt.al, data);
            rt.problemIn(w, n.key, error.OutOfMemory);
            return true;
        };
        job.* = .{ .data = data, .prepared_at = at, .compute = cell.deferred.?.compute };
        job.thread = std.Thread.spawn(.{}, DeferredJob.main, .{job}) catch blk: {
            DeferredJob.main(job); // no thread: computed here
            break :blk null;
        };
        n.job = job;
        rt.noteIn(w, .ran, n.key);
        return true;
    }

    fn dropJob(rt: *React, n: *Node) void {
        const job = n.job orelse return;
        if (job.thread) |t| t.join();
        rt.cells.items[n.key.cell].deferred.?.free(rt.al, job.data);
        rt.al.destroy(job);
        n.job = null;
    }

    /// Whether `key` (a deferred step, or a field one writes) is waiting
    /// for a result.
    pub fn isPending(rt: *const React, key: Key) bool {
        const n = rt.nodes.get(key) orelse return false;
        if (n.job != null) return true;
        const w = rt.cells.items[key.cell].writer orelse return false;
        const sn = rt.nodes.get(.{ .obj = key.obj, .cell = w }) orelse return false;
        return sn.job != null;
    }

    /// Commits the deferred results that have arrived (call it from the
    /// host's loop, outside a transaction): in a transaction of the layer's
    /// own, each result whose inputs have not changed since it was
    /// prepared is written and propagates; a stale one is dropped and its
    /// step runs again if observed. Returns how many arrived.
    pub fn poll(rt: *React) usize {
        rt.quiet();
        var ready: std.ArrayList(*Node) = .empty;
        defer ready.deinit(rt.al);
        var it = rt.nodes.valueIterator();
        while (it.next()) |np| if (np.*.job) |j| if (j.done.load(.acquire)) ready.append(rt.al, np.*) catch {};
        if (ready.items.len == 0) return 0;
        std.mem.sort(*Node, ready.items, {}, lessSeq);
        rt.txns.begin();
        for (ready.items) |n| {
            const job = n.job.?;
            if (job.thread) |t| t.join();
            job.thread = null;
            var stale = false;
            for (n.deps.items) |d| if (rt.nodes.get(d)) |dn| if (dn.changed_at > job.prepared_at) {
                stale = true;
            };
            const cell = rt.cells.items[n.key.cell];
            if (stale) {
                rt.dropJob(n);
                n.dirty = true;
                rt.markFrom(n);
                continue;
            }
            var staged: std.ArrayList(Staged) = .empty;
            defer {
                for (staged.items) |x| rt.al.free(x.bytes);
                staged.deinit(rt.al);
            }
            var ctx: Ctx = .{ .rt = rt, .key = n.key, .staged = &staged, .allowed = cell.writes };
            if (cell.deferred.?.commit(&ctx, n.key.obj, job.data)) |_| {
                rt.applyStaged(n.key.obj, staged.items, null);
            } else |e| {
                n.err = e;
                rt.problem(n.key, e);
            }
            rt.dropJob(n);
        }
        rt.txns.end();
        return ready.items.len;
    }

    /// Waits for every deferred step in flight and commits them, until none
    /// is left (tests, saving, export).
    pub fn settled(rt: *React) void {
        while (true) {
            var any = false;
            var it = rt.nodes.valueIterator();
            while (it.next()) |np| if (np.*.job) |j| {
                any = true;
                while (!j.done.load(.acquire)) std.Thread.yield() catch {};
            };
            if (!any) return;
            _ = rt.poll();
        }
    }

    // ------------------------------------------------------ idle settling

    fn freeStaged(al: Allocator, l: *std.ArrayList(Staged)) void {
        for (l.items) |x| al.free(x.bytes);
        l.deinit(al);
    }

    fn anyDiffers(rt: *React, obj: Obj, staged: []const Staged) bool {
        for (staged) |x| if (rt.nodes.get(.{ .obj = obj, .cell = x.cell })) |n| rt.unpoison(n);
        for (staged) |x| {
            const wc = rt.cells.items[x.cell];
            const part = rt.r.part(obj, wc.class) orelse continue;
            if (!wc.eql(part[wc.offset..][0..wc.size], x.bytes)) return true;
        }
        return false;
    }

    fn writerStaged(rt: *const React, key: Key) bool {
        const w = rt.cells.items[key.cell].writer orelse return false;
        const sn = rt.nodes.get(.{ .obj = key.obj, .cell = w }) orelse return false;
        return sn.staged;
    }

    fn dropStaged(rt: *React, n: *Node) void {
        var i: usize = 0;
        while (i < rt.staged_results.items.len) {
            if (rt.staged_results.items[i].n == n) {
                var x = rt.staged_results.orderedRemove(i);
                freeStaged(rt.al, &x.writes);
            } else i += 1;
        }
        n.staged = false;
    }

    /// The settler's staged writes, at a safepoint: each written if what
    /// its step read has not changed since, else dropped (the step is
    /// dirty again already: the push that changed its input marked it).
    fn publishStaged(rt: *React) void {
        const list = rt.staged_results.items;
        defer rt.staged_results.clearRetainingCapacity();
        for (list) |*x| {
            defer freeStaged(rt.al, &x.writes);
            x.n.staged = false;
            var stale = x.n.dirty;
            for (x.n.deps.items) |d| if (rt.nodes.get(d)) |dn| if (dn.changed_at > x.at) {
                stale = true;
            };
            if (stale) {
                x.n.dirty = true;
                continue;
            }
            rt.applyStaged(x.n.key.obj, x.writes.items, null);
        }
    }

    /// Stops the settler at the end of the node it is on (it starts no
    /// other until `idle`). Every call on the host's side does this first.
    pub fn quiet(rt: *React) void {
        if (rt.settler == null) return;
        if (rt.cancel.load(.acquire)) return;
        rt.cancel.store(true, .release);
        rt.lock.lockUncancelable(rt.io.?);
        rt.lock.unlock(rt.io.?);
    }

    /// Starts the settler thread (lowest priority is the host's to set, as
    /// the platform allows).
    pub fn startSettler(rt: *React, io: std.Io) std.Thread.SpawnError!void {
        if (rt.settler != null) return;
        rt.io = io;
        rt.stop.store(false, .release);
        rt.cancel.store(true, .release);
        // The generation the thread starts from is taken here, so an `idle`
        // right after this is not missed.
        rt.settler = try std.Thread.spawn(.{}, settleMain, .{ rt, rt.wake.load(.acquire) });
    }

    pub fn stopSettler(rt: *React) void {
        const t = rt.settler orelse return;
        rt.stop.store(true, .release);
        rt.cancel.store(true, .release);
        _ = rt.wake.fetchAdd(1, .acq_rel);
        rt.io.?.futexWake(u32, &rt.wake.raw, 1);
        t.join();
        rt.settler = null;
    }

    /// The host is idle (no transaction pending, no input for a while):
    /// settling may run until the next call on the host's side.
    pub fn idle(rt: *React) void {
        if (rt.settler == null) return;
        if (rt.staged_results.items.len > 0) {
            // Publish what was settled last time, as a transaction of the
            // layer's own (it may make more to settle).
            rt.txns.begin();
            rt.txns.end();
        }
        rt.settle_skip.clearRetainingCapacity();
        rt.cancel.store(false, .release);
        _ = rt.wake.fetchAdd(1, .acq_rel);
        rt.io.?.futexWake(u32, &rt.wake.raw, 1);
    }

    /// Waits until the settler has finished with the last `idle` (tests).
    pub fn waitIdle(rt: *React) void {
        if (rt.settler == null) return;
        while (rt.done.load(.acquire) != rt.wake.load(.acquire)) std.Thread.yield() catch {};
    }

    /// Settles `obj`'s dirty values before others' (higher first): views in
    /// hidden tabs, recent contexts, what an autosave will need.
    pub fn hint(rt: *React, obj: Obj, priority: u32) Allocator.Error!void {
        rt.quiet();
        if (priority == 0) {
            _ = rt.hints.remove(obj);
        } else try rt.hints.put(rt.al, obj, priority);
    }

    fn settleMain(rt: *React, start: u32) void {
        const io = rt.io.?;
        var seen: u32 = start;
        while (true) {
            io.futexWaitUncancelable(u32, &rt.wake.raw, seen);
            seen = rt.wake.load(.acquire);
            if (rt.stop.load(.acquire)) {
                rt.done.store(seen, .release);
                return;
            }
            var budget = rt.settle_budget;
            while (!rt.cancel.load(.acquire)) {
                if (rt.settle_policy) |p| if (!p.allow(p.ctx)) break;
                if (rt.settle_budget != 0) {
                    if (budget == 0) break;
                    budget -= 1;
                }
                rt.lock.lockUncancelable(io);
                defer rt.lock.unlock(io);
                if (rt.cancel.load(.acquire)) break;
                const n = rt.nextToSettle() orelse break;
                rt.settling = true;
                rt.ensure(n.key);
                rt.settling = false;
                if (n.dirty) {
                    rt.settle_skip.put(rt.al, n, {}) catch break;
                } else _ = rt.settled_count.fetchAdd(1, .monotonic);
            }
            rt.done.store(seen, .release);
        }
    }

    /// The dirty node nobody observes most likely to be read next: by hint,
    /// then creation order.
    fn nextToSettle(rt: *React) ?*Node {
        var best: ?*Node = null;
        var best_p: u32 = 0;
        var it = rt.nodes.valueIterator();
        while (it.next()) |np| {
            const n = np.*;
            if (!n.dirty or n.subscribers > 0 or n.staged or n.job != null) continue;
            const cell = rt.cells.items[n.key.cell];
            if (cell.kind != .derived and cell.kind != .step) continue;
            if (cell.deferred != null or rt.settle_skip.contains(n)) continue;
            const p = rt.hints.get(n.key.obj) orelse 0;
            if (best == null or p > best_p or (p == best_p and n.seq < best.?.seq)) {
                best = n;
                best_p = p;
            }
        }
        return best;
    }

    // ---------------------------------------------------- introspection

    pub fn cellName(rt: *const React, key: Key, buf: []u8) []const u8 {
        const c = rt.cells.items[key.cell];
        var tb: [128]u8 = undefined;
        const tn = rt.r.qualifiedName(c.class, &tb);
        return std.fmt.bufPrint(buf, "{s}#{d}.{s}", .{ tn, rt.objSeq(key.obj), c.name }) catch buf[0..0];
    }

    fn objSeq(rt: *const React, obj: Obj) u64 {
        return if (rt.objects.get(obj)) |o| o.seq else 0;
    }

    fn sortedNodes(rt: *React) Allocator.Error!std.ArrayList(*Node) {
        var all: std.ArrayList(*Node) = .empty;
        var it = rt.nodes.valueIterator();
        while (it.next()) |n| try all.append(rt.al, n.*);
        std.mem.sort(*Node, all.items, {}, lessSeq);
        return all;
    }

    /// The object-level graph as text: each node, its state, and what it
    /// reads (upstream).
    pub fn dump(rt: *React, w: *std.Io.Writer) !void {
        rt.quiet();
        var all = try rt.sortedNodes();
        defer all.deinit(rt.al);
        var a: [192]u8 = undefined;
        var b: [192]u8 = undefined;
        for (all.items) |n| {
            try w.print("{s} [{s}{s}{s}]", .{
                rt.cellName(n.key, &a),
                @tagName(rt.cells.items[n.key.cell].kind),
                if (n.dirty) ", dirty" else "",
                if (n.subscribers > 0) ", observed" else "",
            });
            if (n.deps.items.len > 0) {
                try w.writeAll(" <-");
                for (n.deps.items) |d| try w.print(" {s}", .{rt.cellName(d, &b)});
            }
            try w.writeAll("\n");
        }
    }

    /// The object-level graph for Graphviz: edges point downstream.
    pub fn dumpDot(rt: *React, w: *std.Io.Writer) !void {
        var all = try rt.sortedNodes();
        defer all.deinit(rt.al);
        var a: [192]u8 = undefined;
        var b: [192]u8 = undefined;
        try w.writeAll("digraph gom {\n");
        for (all.items) |n| {
            try w.print("  \"{s}\"{s};\n", .{ rt.cellName(n.key, &a), if (n.dirty) " [style=dashed]" else "" });
            for (n.deps.items) |d| try w.print("  \"{s}\" -> \"{s}\";\n", .{ rt.cellName(d, &b), rt.cellName(n.key, &a) });
        }
        try w.writeAll("}\n");
    }

    /// The class-level step order, by name.
    pub fn stepNames(rt: *const React, out: [][]const u8) [][]const u8 {
        const n = @min(out.len, rt.step_order.items.len);
        for (rt.step_order.items[0..n], 0..) |c, i| out[i] = rt.cells.items[c].name;
        return out[0..n];
    }

    /// Debug: the number of steps whose recorded upstream differs from a
    /// fresh walk of their declarations and references.
    pub fn check(rt: *React) Allocator.Error!usize {
        var bad: usize = 0;
        var it = rt.nodes.valueIterator();
        while (it.next()) |np| {
            const n = np.*;
            if (rt.cells.items[n.key.cell].kind != .step) continue;
            var fresh: std.ArrayList(Key) = .empty;
            defer fresh.deinit(rt.al);
            try rt.staticDeps(n, &fresh);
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
    t: Txns = undefined,
    rt: React = undefined,

    fn init(f: *Fixture, comptime classes: anytype) !void {
        const al = testing.allocator;
        try model.Static(classes).register(&f.r, al);
        f.t = .{ .r = &f.r, .al = al };
        f.t.attach();
        f.rt = .{ .r = &f.r, .al = al, .txns = &f.t };
        try f.rt.attach();
    }

    fn deinit(f: *Fixture) void {
        f.rt.deinit();
        f.t.deinit();
        f.r.deinit(testing.allocator);
    }
};

test "react: derived values are memoized, pulled when read, cut off when unchanged" {
    var f: Fixture = .{};
    try f.init(.{Cellar});
    defer f.deinit();
    try f.rt.register(Cellar);
    const rt = &f.rt;

    f.t.begin();
    const o = try f.t.createAs(Cellar);
    try rt.set(o, Cellar, "a", 2);
    try rt.set(o, Cellar, "b", 3);
    f.t.end();

    Cellar.sums = 0;
    try testing.expectEqual(@as(i64, 10), try rt.get(o, Cellar, "double"));
    try testing.expectEqual(@as(i64, 5), try rt.get(o, Cellar, "sum"));
    try testing.expectEqual(@as(usize, 1), Cellar.sums); // memoized

    // Nothing observes it: a write only marks it dirty.
    f.t.begin();
    try rt.set(o, Cellar, "a", 4);
    f.t.end();
    try testing.expectEqual(@as(usize, 1), Cellar.sums);
    try testing.expect(rt.isDirty(rt.keyOf(o, Cellar, "double").?));
    try testing.expectEqual(@as(i64, 14), try rt.get(o, Cellar, "double"));
    try testing.expectEqual(@as(usize, 2), Cellar.sums);

    // A change that leaves the sum the same stops at it: double is not run.
    const runs = rt.runs;
    f.t.begin();
    try rt.set(o, Cellar, "a", 3);
    try rt.set(o, Cellar, "b", 4);
    f.t.end();
    try testing.expectEqual(@as(i64, 14), try rt.get(o, Cellar, "double"));
    try testing.expectEqual(runs + 1, rt.runs);

    // Subscribed: recomputed at the transaction's end.
    const sub = try rt.subscribe(o, Cellar, "double");
    f.t.begin();
    try rt.set(o, Cellar, "b", 10);
    f.t.end();
    try testing.expect(!rt.isDirty(sub.key));
    try testing.expectEqual(@as(usize, 4), Cellar.sums);
    rt.unsubscribe(sub);

    f.t.begin();
    try f.t.destroy(o);
    f.t.end();
}

test "react: steps chain state through references, in order, cut off when unchanged" {
    var f: Fixture = .{};
    try f.init(.{Sheet});
    defer f.deinit();
    try f.rt.register(Sheet);
    const rt = &f.rt;
    _ = try rt.step(.{ .name = "sheet.calc", .on = Sheet, .reads = .{"input"}, .via = .{.{ "sources", Sheet, "values" }}, .writes = .{"values"}, .run = calcSheet });

    // a <- b <- c (c reads b's values, b reads a's).
    f.t.begin();
    const a = try f.t.createAs(Sheet);
    const b = try f.t.createAs(Sheet);
    const c = try f.t.createAs(Sheet);
    var bsrc = [_]model.Ref(Sheet){.of(a)};
    var csrc = [_]model.Ref(Sheet){.of(b)};
    f.r.partAs(Sheet, b).?.sources = &bsrc;
    f.r.partAs(Sheet, c).?.sources = &csrc;
    try rt.set(a, Sheet, "input", 1);
    try rt.set(b, Sheet, "input", 10);
    try rt.set(c, Sheet, "input", 100);
    f.t.end();
    // References set by hand before the objects were taken in: wired at
    // the end of the transaction that made them.
    try testing.expectEqual(@as(usize, 0), try rt.check());

    const sub = try rt.subscribe(c, Sheet, "values");
    f.t.begin();
    try rt.set(a, Sheet, "input", 2);
    f.t.end();
    try testing.expectEqual(@as(i64, 112), f.r.partAs(Sheet, c).?.values);
    try testing.expectEqual(@as(i64, 12), f.r.partAs(Sheet, b).?.values);

    // Writing a step's field directly is refused.
    f.t.begin();
    try testing.expectError(error.WrittenByStep, rt.set(a, Sheet, "values", 1));
    f.t.end();

    // A loop between objects: a reads c. Flagged, values written so far stand.
    var asrc = [_]model.Ref(Sheet){.of(c)};
    f.t.begin();
    f.r.partAs(Sheet, a).?.sources = &asrc;
    try f.t.setRef(a, asrc[0].slot(), c); // logged: a's step is wired again
    try rt.set(a, Sheet, "input", 3);
    f.t.end();
    var cycles: usize = 0;
    for (rt.problems.items) |p| if (p.err == error.Cycle) {
        cycles += 1;
    };
    try testing.expect(cycles > 0);
    rt.unsubscribe(sub);

    var buf: [4096]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try rt.dump(&w);
    try testing.expect(std.mem.indexOf(u8, w.buffered(), "sheet.calc") != null);

    f.t.begin();
    f.r.partAs(Sheet, a).?.sources = &.{};
    f.r.partAs(Sheet, b).?.sources = &.{};
    f.r.partAs(Sheet, c).?.sources = &.{};
    try f.t.destroy(a);
    try f.t.destroy(b);
    try f.t.destroy(c);
    f.t.end();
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

    f.t.begin();
    const p = try f.t.createAs(Pair);
    try rt.set(p, Pair, "x", 7);
    f.t.end();
    try testing.expectEqual(@as(i64, 7), try rt.get(p, Pair, "z"));
    f.t.begin();
    try f.t.destroy(p);
    f.t.end();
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
    const post = try rt.effect(.{ .name = "gauge.redraw", .on = Gauge, .run = Gauge.post });
    _ = try rt.effect(.{ .name = "gauge.before", .on = Gauge, .when = .pre, .run = Gauge.pre });
    _ = try rt.effect(.{ .name = "model.changed", .run = Gauge.whole });

    f.t.begin();
    const g = try f.t.createAs(Gauge);
    try rt.set(g, Gauge, "level", 3);
    f.t.end();
    // First run of each at the end of the transaction that made it.
    try testing.expectEqual(@as(usize, 1), Gauge.n_post);
    try testing.expectEqual(@as(i64, 30), Gauge.seen_post[0]);
    try testing.expectEqual(@as(usize, 1), Gauge.root_runs);

    f.t.begin();
    try rt.set(g, Gauge, "level", 4);
    f.t.end();
    // Post: the settled value, after its last teardown.
    try testing.expectEqual(@as(i64, 40), Gauge.seen_post[1]);
    try testing.expectEqual(@as(usize, 1), Gauge.teardowns);
    // Pre: ran before propagation, so it saw the derived value as it was.
    try testing.expectEqual(@as(i64, 30), Gauge.seen_pre[Gauge.n_pre - 1]);

    // An effect asking for an action: it runs after, in its own
    // transaction, and the effect sees its result.
    f.t.begin();
    try rt.set(g, Gauge, "level", 99);
    f.t.end();
    try testing.expectEqual(@as(i64, 990), Gauge.seen_post[2]);
    try testing.expectEqual(@as(i64, 500), Gauge.seen_post[3]);
    try testing.expectEqual(@as(i64, 50), f.r.partAs(Gauge, g).?.level);

    // Removing the effect tears it down; destroying the object too.
    const before = Gauge.teardowns;
    rt.removeEffect(post);
    try testing.expectEqual(before + 1, Gauge.teardowns);
    f.t.begin();
    try rt.set(g, Gauge, "level", 5);
    try f.t.destroy(g);
    f.t.end();
    try testing.expectEqual(@as(usize, 4), Gauge.n_post);
}

test "react: independent parts propagate on separate threads, the end waits for all, results as if serial" {
    var f: Fixture = .{};
    try f.init(.{Sheet});
    defer f.deinit();
    try f.rt.register(Sheet);
    const rt = &f.rt;
    rt.threads = 4;
    _ = try rt.step(.{ .name = "sheet.calc", .on = Sheet, .reads = .{"input"}, .via = .{.{ "sources", Sheet, "values" }}, .writes = .{"values"}, .run = calcSheet });

    // Eight chains a <- b <- c, independent of each other.
    const chains = 8;
    var objs: [chains][3]Obj = undefined;
    var refs: [chains][2][1]model.Ref(Sheet) = undefined;
    f.t.begin();
    for (0..chains) |i| {
        for (0..3) |j| objs[i][j] = try f.t.createAs(Sheet);
        for (0..2) |j| {
            refs[i][j] = .{.of(objs[i][j])};
            f.r.partAs(Sheet, objs[i][j + 1]).?.sources = &refs[i][j];
        }
    }
    f.t.end();
    var subs: [chains]Sub = undefined;
    for (0..chains) |i| subs[i] = try rt.subscribe(objs[i][2], Sheet, "values");

    f.t.begin();
    for (0..chains) |i| for (0..3) |j| try rt.set(objs[i][j], Sheet, "input", @intCast(i * 100 + j));
    f.t.end();
    try testing.expectEqual(@as(usize, chains), rt.last_parts);
    for (0..chains) |i| {
        const base: i64 = @intCast(i * 100);
        try testing.expectEqual(3 * base + 3, f.r.partAs(Sheet, objs[i][2]).?.values);
        try testing.expect(!rt.isDirty(subs[i].key));
    }
    try testing.expectEqual(@as(usize, 0), try rt.check());

    // The same done serially gives the same values and the same trace.
    var traced: std.ArrayList(TraceEntry) = .empty;
    defer traced.deinit(testing.allocator);
    f.t.begin();
    for (0..chains) |i| try rt.set(objs[i][0], Sheet, "input", 7);
    f.t.end();
    try traced.appendSlice(testing.allocator, rt.trace.items);
    var par: [chains]i64 = undefined;
    for (0..chains) |i| par[i] = f.r.partAs(Sheet, objs[i][2]).?.values;
    rt.threads = 1;
    f.t.begin();
    for (0..chains) |i| try rt.set(objs[i][0], Sheet, "input", 6);
    f.t.end();
    f.t.begin();
    for (0..chains) |i| try rt.set(objs[i][0], Sheet, "input", 7);
    f.t.end();
    for (0..chains) |i| try testing.expectEqual(par[i], f.r.partAs(Sheet, objs[i][2]).?.values);
    try testing.expectEqual(traced.items.len, rt.trace.items.len);

    f.t.begin();
    for (0..chains) |i| for (0..3) |j| {
        f.r.partAs(Sheet, objs[i][j]).?.sources = &.{};
        try f.t.destroy(objs[i][j]);
    };
    f.t.end();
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
    _ = try rt.step(.{ .name = "part.solve", .on = Part, .reads = .{"size"}, .writes = .{"solid"}, .deferred = .{ .prepare = Solve.prepare, .compute = Solve.compute, .commit = Solve.commit } });

    f.t.begin();
    const p = try f.t.createAs(Part);
    try rt.set(p, Part, "size", 5);
    f.t.end();
    const sub = try rt.subscribe(p, Part, "solid");
    f.t.begin();
    try rt.set(p, Part, "size", 6);
    f.t.end();
    // The transaction ended without waiting: the old value, marked pending.
    try testing.expect(rt.isPending(sub.key));
    rt.settled();
    try testing.expect(!rt.isPending(sub.key));
    try testing.expectEqual(@as(i64, 12), f.r.partAs(Part, p).?.solid);

    // Two quick changes: the first result is stale on arrival, dropped,
    // and the step runs again for the second.
    f.t.begin();
    try rt.set(p, Part, "size", 7);
    f.t.end();
    f.t.begin();
    try rt.set(p, Part, "size", 8);
    f.t.end();
    rt.settled();
    try testing.expectEqual(@as(i64, 16), f.r.partAs(Part, p).?.solid);
    rt.unsubscribe(sub);
    f.t.begin();
    try f.t.destroy(p);
    f.t.end();
}

test "react: idle settling brings unobserved branches up to date in the background, staged steps published at the next safepoint" {
    var f: Fixture = .{};
    try f.init(.{ Cellar, Sheet });
    defer f.deinit();
    try f.rt.register(Cellar);
    try f.rt.register(Sheet);
    const rt = &f.rt;
    _ = try rt.step(.{ .name = "sheet.calc", .on = Sheet, .reads = .{"input"}, .via = .{.{ "sources", Sheet, "values" }}, .writes = .{"values"}, .run = calcSheet });

    f.t.begin();
    const c1 = try f.t.createAs(Cellar);
    const c2 = try f.t.createAs(Cellar);
    const a = try f.t.createAs(Sheet);
    const b = try f.t.createAs(Sheet);
    var bsrc = [_]model.Ref(Sheet){.of(a)};
    f.r.partAs(Sheet, b).?.sources = &bsrc;
    try rt.set(c1, Cellar, "a", 1);
    try rt.set(c2, Cellar, "a", 2);
    try rt.set(a, Sheet, "input", 5);
    try rt.set(b, Sheet, "input", 1);
    f.t.end();
    // Nobody observes anything: all of it is dirty.
    const d1 = rt.keyOf(c1, Cellar, "double").?;
    _ = try rt.nodeOf(d1);
    _ = try rt.nodeOf(rt.keyOf(c2, Cellar, "double").?);
    try testing.expect(rt.isDirty(d1));

    // A policy saying no (on battery, say): nothing is settled.
    const No = struct {
        fn allow(_: ?*anyopaque) bool {
            return false;
        }
    };
    try rt.startSettler(testing.io);
    rt.settle_policy = .{ .allow = No.allow };
    rt.idle();
    rt.waitIdle();
    try testing.expect(rt.isDirty(d1));
    rt.settle_policy = null;

    try rt.hint(c2, 5);
    rt.idle();
    rt.waitIdle();
    try testing.expect(!rt.isDirty(d1));
    try testing.expect(!rt.isDirty(rt.keyOf(c2, Cellar, "double").?));
    // Already computed: reading it runs nothing.
    const runs = rt.runs;
    try testing.expectEqual(@as(i64, 4), try rt.get(c2, Cellar, "double"));
    try testing.expectEqual(runs, rt.runs);

    // The first sheet's step ran in the background, its write staged (the
    // field as it was); the second could not run yet.
    try testing.expectEqual(@as(i64, 0), f.r.partAs(Sheet, a).?.values);
    try testing.expect(rt.isDirty(rt.keyOf(b, Sheet, "values").?));
    // The next idle publishes it (a safepoint), then settles what follows.
    rt.idle();
    rt.waitIdle();
    try testing.expectEqual(@as(i64, 5), f.r.partAs(Sheet, a).?.values);
    rt.idle();
    rt.waitIdle();
    try testing.expectEqual(@as(i64, 6), f.r.partAs(Sheet, b).?.values);
    try testing.expect(rt.settled_count.load(.acquire) >= 4);

    // A transaction stops it; a stale staged result is dropped.
    f.t.begin();
    try rt.set(a, Sheet, "input", 9);
    f.t.end();
    rt.stopSettler();
    try testing.expectEqual(@as(i64, 10), try rt.get(b, Sheet, "values"));

    f.t.begin();
    f.r.partAs(Sheet, b).?.sources = &.{};
    try f.t.destroy(a);
    try f.t.destroy(b);
    try f.t.destroy(c1);
    try f.t.destroy(c2);
    f.t.end();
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
    _ = try rt.step(.{ .name = "loopy", .on = Loopy, .reads = .{"input"}, .via = .{.{ "other", Loopy, "value" }}, .writes = .{"value"}, .run = loopyStep, .iterate = .{ .rounds = 200 } });

    // a = 1 + b/2, b = 1 + a/2: both 2 at the fixed point.
    f.t.begin();
    const a = try f.t.createAs(Loopy);
    const b = try f.t.createAs(Loopy);
    f.r.partAs(Loopy, a).?.other = .of(b);
    f.r.partAs(Loopy, b).?.other = .of(a);
    try rt.set(a, Loopy, "input", 1);
    try rt.set(b, Loopy, "input", 1);
    f.t.end();
    try testing.expectApproxEqAbs(@as(f64, 2), try rt.get(a, Loopy, "value"), 1e-6);
    try testing.expectApproxEqAbs(@as(f64, 2), f.r.partAs(Loopy, b).?.value, 1e-6);
    try testing.expect(rt.problemOf(rt.keyOf(a, Loopy, "loopy").?) == null);

    // A gain over 1 never settles: flagged, the last round's values stand.
    const sub = try rt.subscribe(a, Loopy, "value");
    f.t.begin();
    f.r.partAs(Loopy, a).?.gain = 2;
    f.r.partAs(Loopy, b).?.gain = 2;
    try rt.set(a, Loopy, "input", 3);
    f.t.end();
    var flagged = false;
    for (rt.problems.items) |p| if (p.err == error.NotConverging) {
        flagged = true;
    };
    try testing.expect(flagged);
    rt.unsubscribe(sub);

    f.t.begin();
    try f.t.destroy(a);
    try f.t.destroy(b);
    f.t.end();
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
    _ = try rt.step(.{ .name = "half", .on = Half, .via = .{.{ "copy", Copy, "value" }}, .writes = .{"value"}, .run = halfStep, .iterate = opt_in });
    const copy = rt.step(.{ .name = "copy", .on = Copy, .via = .{.{ "half", Half, "value" }}, .writes = .{"value"}, .run = copyStep });
    // Without a step that can end it, the loop is refused when it is made.
    if (!opt_in) return testing.expectError(error.Cycle, copy);
    _ = try copy;

    f.t.begin();
    const h = try f.t.createAs(Half);
    const k = try f.t.createAs(Copy);
    f.r.partAs(Half, h).?.copy = .of(k);
    f.r.partAs(Copy, k).?.half = .of(h);
    f.t.end();
    const v = try rt.get(h, Half, "value");
    var cycle = false;
    for (rt.problems.items) |p| if (p.err == error.Cycle) {
        cycle = true;
    };
    try testing.expectApproxEqAbs(@as(f64, 2), v, 1e-6);
    try testing.expect(!cycle);

    f.t.begin();
    try f.t.destroy(h);
    try f.t.destroy(k);
    f.t.end();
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
    _ = try rt.step(.{ .name = "sheet.calc", .on = Sheet, .reads = .{"input"}, .via = .{.{ "sources", Sheet, "values" }}, .writes = .{"values"}, .run = calcSheet });
    f.t.begin();
    const a = try f.t.createAs(Sheet);
    const b = try f.t.createAs(Sheet);
    try rt.set(a, Sheet, "input", 5);
    try rt.set(b, Sheet, "input", 1);
    f.t.end();
    try testing.expectEqual(@as(i64, 1), try rt.get(b, Sheet, "values"));
    var src = [_]model.Ref(Sheet){.of(a)};
    f.t.begin();
    f.r.partAs(Sheet, b).?.sources = &src;
    try f.t.rewired(b);
    f.t.end();
    try testing.expectEqual(@as(i64, 6), try rt.get(b, Sheet, "values"));
    f.t.begin();
    try rt.set(a, Sheet, "input", 7);
    f.t.end();
    try testing.expectEqual(@as(i64, 8), try rt.get(b, Sheet, "values"));
    f.t.begin();
    f.r.partAs(Sheet, b).?.sources = &.{};
    try f.t.destroy(a);
    try f.t.destroy(b);
    f.t.end();
}

test "react: a $state field changed outside a transaction is caught at the next safepoint" {
    var f: Fixture = .{};
    try f.init(.{Sheet});
    defer f.deinit();
    try f.rt.register(Sheet);
    const rt = &f.rt;
    rt.check_writes = true;
    _ = try rt.step(.{ .name = "sheet.calc", .on = Sheet, .reads = .{"input"}, .via = .{.{ "sources", Sheet, "values" }}, .writes = .{"values"}, .run = calcSheet });

    f.t.begin();
    const a = try f.t.createAs(Sheet);
    try rt.set(a, Sheet, "input", 1);
    f.t.end();
    const sub = try rt.subscribe(a, Sheet, "values");
    defer rt.unsubscribe(sub);
    f.t.begin();
    try rt.set(a, Sheet, "input", 2);
    f.t.end();
    try testing.expectEqual(@as(usize, 0), rt.outside_writes);
    try testing.expectEqual(@as(i64, 2), f.r.partAs(Sheet, a).?.values);

    // The mistake: a plain write, nothing logged.
    f.r.partAs(Sheet, a).?.input = 7;
    f.t.begin();
    f.t.end();
    try testing.expectEqual(@as(usize, 1), rt.outside_writes);
    try testing.expectEqual(@as(usize, 1), rt.problems.items.len);
    try testing.expectEqual(error.WrittenOutsideTransaction, rt.problems.items[0].err);
    // Reported only: nothing ran because of it.
    try testing.expectEqual(@as(i64, 2), f.r.partAs(Sheet, a).?.values);
    // A write meant to be quiet is not reported.
    rt.setQuiet(a, Sheet, "input", 9);
    f.t.begin();
    f.t.end();
    try testing.expectEqual(@as(usize, 1), rt.outside_writes);
    f.t.begin();
    try f.t.destroy(a);
    f.t.end();
}

test "react: a dirty step output nobody observes is poisoned until pulled" {
    var f: Fixture = .{};
    try f.init(.{Sheet});
    defer f.deinit();
    try f.rt.register(Sheet);
    const rt = &f.rt;
    rt.poison_dirty = true;
    _ = try rt.step(.{ .name = "sheet.calc", .on = Sheet, .reads = .{"input"}, .via = .{.{ "sources", Sheet, "values" }}, .writes = .{"values"}, .run = calcSheet });

    f.t.begin();
    const a = try f.t.createAs(Sheet);
    try rt.set(a, Sheet, "input", 5);
    f.t.end();
    // Nothing observes `values`: left dirty, and its bytes poisoned.
    const poisoned: i64 = @bitCast(@as(u64, 0xaaaaaaaaaaaaaaaa));
    try testing.expectEqual(poisoned, f.r.partAs(Sheet, a).?.values);
    // `get` brings it up to date, the real value in place.
    try testing.expectEqual(@as(i64, 5), try rt.get(a, Sheet, "values"));
    try testing.expectEqual(@as(i64, 5), f.r.partAs(Sheet, a).?.values);

    // Dirty again; the next safepoint puts the old bytes back before
    // anything compares them.
    f.t.begin();
    try rt.set(a, Sheet, "input", 6);
    f.t.end();
    try testing.expectEqual(poisoned, f.r.partAs(Sheet, a).?.values);
    f.t.begin();
    f.t.end();
    try testing.expectEqual(@as(i64, 6), try rt.get(a, Sheet, "values"));
    f.t.begin();
    try f.t.destroy(a);
    f.t.end();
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
        return v.as(c.rt.r, Length).?.in(units.mm);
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
        d.link = try f.r.defineClass(al, "Link", .none, .none, &.{
            .{ .name = "reach", .type = d.length_t, .offset = 0, .default = &reach },
            .{ .name = "rim", .type = d.length_t, .offset = @sizeOf(Length), .default = &rim },
            .{ .name = "end", .type = d.f64_t, .offset = 2 * @sizeOf(Length) },
            .{ .name = "note", .type = d.f64_t, .offset = 2 * @sizeOf(Length) + 8 },
        }, 2 * @sizeOf(Length) + 16, .of(Length));
        try f.rt.registerClass(d.link, &.{
            .{ .name = "reach", .param = .{ .min = std.mem.asBytes(&min), .max = std.mem.asBytes(&max), .at_most = atMost(Length) } },
            .{ .name = "rim" },
            .{ .name = "end" },
        }, &.{.{ .name = "long", .type = d.length_t, .call = .{ .ctx = d, .run = long, .serial = serial } }});
        _ = try f.rt.addStep(.{ .name = "hold", .on = d.link, .writes = &.{"end"}, .call = .{ .ctx = d, .run = hold, .serial = serial } });
    }

    fn setLength(d: *LinkDef, rt: *React, o: Obj, name: []const u8, v: f64, u: units.Unit) !void {
        const x: Length = .{ .v = v, .unit = u };
        try rt.write(o, name, d.length_t, std.mem.asBytes(&x));
    }
    fn endOf(rt: *React, o: Obj) !f64 {
        return (try rt.read(o, "end")).as(rt.r, f64).?;
    }
};

test "react: a class made at run time: state, limits, derived values, a step" {
    var f: Fixture = .{};
    try f.init(.{});
    defer f.deinit();
    var d: LinkDef = .{};
    try d.define(&f, true);
    const rt = &f.rt;

    f.t.begin();
    const o = try f.t.create(d.link);
    f.t.end();
    // Its fields' defaults; nothing runs until it is read.
    try testing.expectEqual(@as(usize, 0), d.holds);
    try testing.expectEqual(@as(f64, 39), try LinkDef.endOf(rt, o));
    try testing.expectEqual(@as(usize, 1), d.holds);

    // Read in the transaction that wrote what it depends on.
    f.t.begin();
    try d.setLength(rt, o, "reach", 62, LinkDef.units.mm);
    try testing.expectEqual(@as(f64, 40), try LinkDef.endOf(rt, o));
    f.t.end();
    try testing.expectEqual(@as(f64, 40), try LinkDef.endOf(rt, o));
    try testing.expectEqual(@as(usize, 2), d.holds);
    d.holds = 1;

    // Observed: run at the transaction's end, once, whatever it read.
    const sub = try rt.subscribeTo(o, "hold");
    f.t.begin();
    try d.setLength(rt, o, "reach", 90, LinkDef.units.mm);
    try d.setLength(rt, o, "rim", 1, LinkDef.units.inch);
    f.t.end();
    try testing.expectEqual(@as(usize, 2), d.holds);
    try testing.expectApproxEqAbs(@as(f64, 70.4), try LinkDef.endOf(rt, o), 1e-9);

    // The same length in other parts: `long` comes out the same, so the
    // step is not run again.
    f.t.begin();
    try d.setLength(rt, o, "rim", 25.4, LinkDef.units.mm);
    f.t.end();
    try testing.expectEqual(@as(usize, 2), d.holds);

    // What is refused.
    try testing.expectError(error.NotInTransaction, d.setLength(rt, o, "reach", 50, LinkDef.units.mm));
    f.t.begin();
    try testing.expectError(error.OutOfRange, d.setLength(rt, o, "reach", 5, LinkDef.units.mm));
    try testing.expectError(error.OutOfRange, d.setLength(rt, o, "reach", 5, LinkDef.units.inch));
    try testing.expectError(error.OutOfRange, d.setLength(rt, o, "reach", std.math.nan(f64), LinkDef.units.mm));
    const bare: f64 = 50;
    try testing.expectError(error.WrongType, rt.write(o, "reach", d.f64_t, std.mem.asBytes(&bare)));
    try testing.expectError(error.WrittenByStep, rt.write(o, "end", d.f64_t, std.mem.asBytes(&bare)));
    try testing.expectError(error.NotState, rt.write(o, "note", d.f64_t, std.mem.asBytes(&bare)));
    try testing.expectError(error.NoSuchField, rt.write(o, "long", d.length_t, std.mem.asBytes(&LinkDef.min)));
    try testing.expectError(error.NoSuchField, rt.write(o, "nothing", d.f64_t, std.mem.asBytes(&bare)));
    f.t.end();
    try testing.expectEqual(@as(usize, 2), d.holds);

    // A step that fails keeps the last result, and says so.
    d.fail = true;
    f.t.begin();
    try d.setLength(rt, o, "reach", 30, LinkDef.units.mm);
    f.t.end();
    try testing.expectEqual(@as(?anyerror, error.Contradiction), rt.problemOf(sub.key));
    try testing.expectApproxEqAbs(@as(f64, 70.4), rt.r.number(rt.r.fieldOf(o, "end").?.ptr, d.f64_t).?, 1e-9);
    // So does a derived value, which is an error to read.
    try testing.expectError(error.Contradiction, rt.read(o, "long"));
    try testing.expectApproxEqAbs(@as(f64, 140.8), rt.last(o, "long").?.as(rt.r, LinkDef.Length).?.v, 1e-9);
    d.fail = false;
    f.t.begin();
    try d.setLength(rt, o, "reach", 40, LinkDef.units.mm);
    f.t.end();
    try testing.expectApproxEqAbs(@as(f64, 45.4), try LinkDef.endOf(rt, o), 1e-9);

    // Its parameters, for a command line or a property sheet.
    var ps: std.ArrayList(CellId) = .empty;
    defer ps.deinit(testing.allocator);
    try rt.params(d.link, testing.allocator, &ps);
    try testing.expectEqual(@as(usize, 1), ps.items.len);
    try testing.expectEqualStrings("reach", rt.cells.items[ps.items[0]].name);

    // Registered whole or not at all.
    const cells = rt.cells.items.len;
    const other = try f.r.defineClass(testing.allocator, "Other", .none, .none, &.{.{ .name = "a", .type = d.f64_t, .offset = 0 }}, 8, .of(f64));
    try testing.expectError(error.NoSuchField, rt.registerClass(other, &.{ .{ .name = "a" }, .{ .name = "b" } }, &.{}));
    try testing.expectEqual(cells, rt.cells.items.len);
    try rt.registerClass(other, &.{.{ .name = "a" }}, &.{});
    try testing.expectError(error.SecondWriter, rt.addStep(.{ .name = "hold 2", .on = d.link, .writes = &.{"end"}, .call = .{ .run = LinkDef.hold } }));

    f.t.begin();
    try f.t.destroy(o);
    f.t.end();
}

test "react: a run-time class over a Zig one, and read through references" {
    var f: Fixture = .{};
    try f.init(.{ Cellar, Sheet });
    defer f.deinit();
    const al = testing.allocator;
    const rt = &f.rt;
    try rt.register(Cellar);
    try rt.register(Sheet);
    const i64_t = try f.r.valueType(al, i64);
    const slot_t = try f.r.valueType(al, model.Ref(Cellar));
    const Fns = struct {
        fn triple(ctx: ?*anyopaque, c: *Ctx, obj: Obj, out: []u8) anyerror!void {
            const n: *usize = @ptrCast(@alignCast(ctx));
            n.* += 1;
            // The Zig class's derived value and field, by name.
            const v = (try c.read(obj, "sum")).as(c.rt.r, i64).? + (try c.read(obj, "a")).as(c.rt.r, i64).?;
            @memcpy(out, std.mem.asBytes(&v));
        }
        fn copy(_: ?*anyopaque, c: *Ctx, obj: Obj, _: []u8) anyerror!void {
            const at: *const model.Ref(Cellar) = @ptrCast(@alignCast(c.rt.r.fieldOf(obj, "from").?.ptr));
            const v: i64 = if (at.obj()) |o| (try c.read(o, "a")).as(c.rt.r, i64).? else -1;
            try c.write("got", c.rt.r.idOf(i64).?, std.mem.asBytes(&v));
        }
    };
    var n: usize = 0;
    const sub = try f.r.defineClass(al, "SubCellar", .none, f.r.idOf(Cellar).?, &.{}, 0, .@"1");
    try rt.registerClass(sub, &.{}, &.{.{ .name = "triple", .type = i64_t, .call = .{ .ctx = &n, .run = Fns.triple } }});
    const taker = try f.r.defineClass(al, "Taker", .none, .none, &.{
        .{ .name = "from", .type = slot_t, .offset = 0 },
        .{ .name = "got", .type = i64_t, .offset = @sizeOf(RefSlot) },
    }, @sizeOf(RefSlot) + 8, .of(RefSlot));
    try rt.registerClass(taker, &.{.{ .name = "got" }}, &.{});
    _ = try rt.addStep(.{ .name = "copy", .on = taker, .via = &.{.{ .field = "from", .target = f.r.idOf(Cellar).?, .name = "a" }}, .writes = &.{"got"}, .call = .{ .run = Fns.copy } });

    f.t.begin();
    const o = try f.t.create(sub);
    const t = try f.t.create(taker);
    try rt.set(o, Cellar, "a", 2);
    try rt.set(o, Cellar, "b", 3);
    f.t.end();
    _ = try rt.subscribeTo(t, "got");
    try testing.expectEqual(@as(i64, 7), (try rt.read(o, "triple")).as(&f.r, i64).?);
    try testing.expectEqual(@as(i64, 7), (try rt.read(o, "triple")).as(&f.r, i64).?);
    try testing.expectEqual(@as(usize, 1), n);
    try testing.expectEqual(@as(i64, -1), (try rt.read(t, "got")).as(&f.r, i64).?);

    // Pointed at it: its declared dependency follows the reference.
    f.t.begin();
    try f.t.setRef(t, @ptrCast(@alignCast(f.r.fieldOf(t, "from").?.ptr)), o);
    f.t.end();
    try testing.expectEqual(@as(i64, 2), (try rt.read(t, "got")).as(&f.r, i64).?);
    f.t.begin();
    try rt.set(o, Cellar, "a", 9);
    f.t.end();
    try testing.expectEqual(@as(i64, 9), (try rt.read(t, "got")).as(&f.r, i64).?);
    try testing.expectEqual(@as(i64, 21), (try rt.read(o, "triple")).as(&f.r, i64).?);

    f.t.begin();
    try f.t.destroy(t);
    try f.t.destroy(o);
    f.t.end();
}

test "react: a script's functions run only on the calling thread" {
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
    rt.threads = 4;
    for (rt.cells.items) |*c| if (c.kind == .step) {
        c.call.?.run = Where.hold;
    };
    var os: [32]Obj = undefined;
    f.t.begin();
    for (&os) |*o| o.* = try f.t.create(d.link);
    f.t.end();
    for (os) |o| _ = try rt.subscribeTo(o, "end");
    f.t.begin();
    for (os, 0..) |o, i| try d.setLength(rt, o, "reach", @floatFromInt(30 + i), LinkDef.units.mm);
    f.t.end();
    try testing.expect(rt.last_parts > 1);
    try testing.expectEqual(@as(usize, 32), d.holds);
    try testing.expectEqual(@as(usize, 0), Where.elsewhere.load(.monotonic));
    for (os, 0..) |o, i| try testing.expectEqual(@as(f64, @floatFromInt(48 + i)) / 2, rt.r.number(rt.r.fieldOf(o, "end").?.ptr, d.f64_t).?);

    f.t.begin();
    for (os) |o| try f.t.destroy(o);
    f.t.end();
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
    try rt.register(Knob);
    f.t.begin();
    const o = try f.t.createAs(Knob);
    try rt.set(o, Knob, "level", 11);
    try testing.expectError(error.OutOfRange, rt.set(o, Knob, "level", 12));
    try rt.set(o, Knob, "free", 12);
    f.t.end();
    try testing.expectEqual(@as(f32, 11), try rt.get(o, Knob, "level"));
    var ps: std.ArrayList(CellId) = .empty;
    defer ps.deinit(testing.allocator);
    try rt.params(f.r.idOf(Knob).?, testing.allocator, &ps);
    try testing.expectEqual(@as(usize, 1), ps.items.len);

    f.t.begin();
    try f.t.destroy(o);
    f.t.end();
}
