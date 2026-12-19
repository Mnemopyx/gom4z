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
//! - **Push-pull.** At a transaction's end, writes mark what is downstream
//!   dirty; only what an active subscriber observes is recomputed then
//!   (`subscribe`). Everything else stays dirty until read (`get`), and a
//!   recomputed value equal to the old one (the cutoff) stops the spread.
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
const Header = model.Header;
const TypeId = model.TypeId;
const Txns = txn.Txns;

pub const CellId = u32;

/// A node of the object-level graph: a cell (a `$state` field, a derived
/// value, a step, an effect) of one object.
pub const Key = struct { obj: *Header, cell: CellId };

pub const CellKind = enum { state, derived, step, effect };

pub const Error = Allocator.Error || error{ NoSuchType, NoSuchField, NotState, SecondWriter, ReadsOwnWrites, Cycle, WrittenByStep, NotWritable, NotInTransaction };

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
    targets: *const fn (r: *const Registry, obj: *Header, al: Allocator, out: *std.ArrayList(*Header)) Allocator.Error!void,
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
    // derived
    compute: ?*const fn (c: *Ctx, obj: *Header, out: []u8) anyerror!void = null,
    // step
    reads: []const CellId = &.{},
    via: []const Via = &.{},
    writes: []const CellId = &.{},
    run: ?*const fn (c: *Ctx, obj: *Header) anyerror!void = null,
    // effect
    when: When = .post,
    effect: ?*const fn (c: *Ctx, obj: *Header) anyerror!?Teardown = null,
    removed: bool = false,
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
};

pub const Problem = struct { key: Key, err: anyerror };

pub const Event = enum { wrote, ran, cutoff, failed, cycle, effect };
pub const TraceEntry = struct { event: Event, key: Key };

/// A subscription: keeps a cell of an object observed.
pub const Sub = struct { key: Key };

const Staged = struct { cell: CellId, bytes: []u8 };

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

    /// An effect's follow-up work: an action in a transaction of its own,
    /// after this one (effects never write state).
    pub fn dispatch(c: *Ctx, job: txn.Job) anyerror!void {
        if (!c.is_effect) return error.NotWritable;
        try c.rt.txns.dispatch(job);
    }

    /// The object being computed for.
    pub fn self(c: *const Ctx) *Header {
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
    pub fn get(c: *Ctx, obj: *Header, comptime C: type, comptime name: []const u8) anyerror!ValueOf(C, name) {
        const rt = c.rt;
        const T = ValueOf(C, name);
        const cid = rt.r.idOf(C) orelse return error.NoSuchType;
        if (comptime @hasField(C, name)) {
            const p = rt.r.partAs(C, obj) orelse return error.NoSuchType;
            // A plain field (not reactive) is read as it is.
            const cell = rt.findCell(cid, name) orelse return @field(p, name);
            const key: Key = .{ .obj = obj, .cell = cell };
            if (c.tracking()) try c.depend(key);
            if (rt.nodes.get(key)) |n| if (n.dirty) rt.ensure(key);
            return @field(p, name);
        } else {
            const cell = rt.findCell(cid, name) orelse return error.NoSuchField;
            const key: Key = .{ .obj = obj, .cell = cell };
            if (c.tracking()) try c.depend(key);
            const n = try rt.nodeOf(key);
            if (!c.no_pull) rt.ensure(key);
            if (n.err) |e| return e;
            if (!n.ran) return if (c.no_pull) error.NotComputed else error.Cycle;
            const p: *const T = @ptrCast(@alignCast(n.memo.ptr));
            return p.*;
        }
    }

    /// `get` without making a dependency.
    pub fn peek(c: *Ctx, obj: *Header, comptime C: type, comptime name: []const u8) anyerror!ValueOf(C, name) {
        var u = c.untracked();
        return u.get(obj, C, name);
    }

    fn depend(c: *Ctx, key: Key) Allocator.Error!void {
        const d = c.deps.?;
        for (d.items) |k| if (k.obj == key.obj and k.cell == key.cell) return;
        _ = try c.rt.nodeOf(key);
        try d.append(c.rt.al, key);
    }

    /// A step's write of a `$state` field of its own object, applied when
    /// the step returns (dropped if it fails).
    pub fn set(c: *Ctx, comptime C: type, comptime name: []const u8, value: @FieldType(C, name)) anyerror!void {
        const rt = c.rt;
        const st = c.staged orelse return error.NotWritable;
        const cell = rt.findCell(rt.r.idOf(C) orelse return error.NoSuchType, name) orelse return error.NoSuchField;
        for (c.allowed) |a| {
            if (a == cell) break;
        } else {
            if (model.checks) std.debug.panic("gom4z: step writes {s}, which it does not declare", .{name});
            return error.NotWritable;
        }
        const b = try rt.al.dupe(u8, std.mem.asBytes(&value));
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

fn viaOf(comptime C: type, comptime field: []const u8) *const fn (*const Registry, *Header, Allocator, *std.ArrayList(*Header)) Allocator.Error!void {
    return struct {
        fn f(r: *const Registry, obj: *Header, al: Allocator, out: *std.ArrayList(*Header)) Allocator.Error!void {
            const p = r.partAs(C, obj) orelse return;
            const v = @field(p, field);
            const F = @TypeOf(v);
            if (comptime @typeInfo(F) == .@"struct" and @hasDecl(F, "gom_ref_target")) {
                if (v.obj) |o| try out.append(al, o);
            } else if (comptime @typeInfo(F) == .pointer) {
                for (v) |x| if (x.obj) |o| try out.append(al, o);
            } else if (comptime @typeInfo(F) == .optional) {
                if (v) |x| if (x.obj) |o| try out.append(al, o);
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
    objects: std.AutoArrayHashMapUnmanaged(*Header, ObjInfo) = .empty,
    clock: u64 = 0,
    next_seq: u64 = 0,
    problems: std.ArrayList(Problem) = .empty,
    trace: std.ArrayList(TraceEntry) = .empty,
    /// Count of computations (derived, steps, effects) run, for tests and
    /// profiling.
    runs: u64 = 0,
    /// Stands for "no object" in the keys of effects on the whole model.
    root: Header = .{ .type = .none },

    /// Hooks into the transaction layer; `rt` must not move afterwards.
    pub fn attach(rt: *React) Allocator.Error!void {
        try rt.txns.addHook(.{ .ctx = rt, .end = endHook });
    }

    pub fn deinit(rt: *React) void {
        rt.txns.removeHook(rt);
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
    }

    fn freeNode(rt: *React, n: *Node) void {
        n.deps.deinit(rt.al);
        n.dyn.deinit(rt.al);
        n.subs.deinit(rt.al);
        if (n.memo.len > 0) rt.al.free(n.memo);
        rt.al.destroy(n);
    }

    fn tick(rt: *React) u64 {
        rt.clock += 1;
        return rt.clock;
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
            });
        };
        if (comptime @hasField(RT, "derived")) inline for (comptime std.meta.fieldNames(@TypeOf(R.derived))) |name| {
            const f = @field(R.derived, name);
            const T = ValueOf(C, name);
            comptime std.debug.assert(@alignOf(T) <= 16);
            const W = struct {
                fn compute(c: *Ctx, obj: *Header, out: []u8) anyerror!void {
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
                .compute = W.compute,
                .eql = if (comptime @hasField(RT, "cutoff") and @hasField(@TypeOf(R.cutoff), name)) cutoffOf(T, @field(R.cutoff, name)) else eqlOf(T),
            });
        };
    }

    fn resolveNames(rt: *React, cid: TypeId, names: anytype) Error![]CellId {
        var out = try rt.al.alloc(CellId, names.len);
        errdefer rt.al.free(out);
        inline for (names, 0..) |n, i| {
            const c = rt.findCell(cid, n) orelse return error.NoSuchField;
            if (rt.cells.items[c].kind != .state) return error.NotState;
            out[i] = c;
        }
        return out;
    }

    /// Registers a step: `spec` is `.{ .name, .on = C, .reads = .{"f"},
    /// .via = .{ .{ "ref_field", Target, "field" } }, .writes = .{"g"},
    /// .run = fn (*Ctx, *C) anyerror!void }` (`reads`, `via` optional).
    pub fn step(rt: *React, comptime spec: anytype) Error!CellId {
        const S = @TypeOf(spec);
        const C = spec.on;
        const cid = rt.r.idOf(C) orelse return error.NoSuchType;
        const reads = if (comptime @hasField(S, "reads")) try rt.resolveNames(cid, spec.reads) else try rt.al.alloc(CellId, 0);
        errdefer rt.al.free(reads);
        const writes = try rt.resolveNames(cid, spec.writes);
        errdefer rt.al.free(writes);
        const via_n = if (comptime @hasField(S, "via")) spec.via.len else 0;
        var via = try rt.al.alloc(Via, via_n);
        errdefer rt.al.free(via);
        if (comptime @hasField(S, "via")) inline for (spec.via, 0..) |v, i| {
            const tid = rt.r.idOf(v[1]) orelse return error.NoSuchType;
            via[i] = .{ .target = rt.findCell(tid, v[2]) orelse return error.NoSuchField, .targets = viaOf(C, v[0]) };
        };
        for (writes) |w| {
            if (rt.cells.items[w].writer != null) return error.SecondWriter;
            for (reads) |x| if (x == w) return error.ReadsOwnWrites;
        }
        const W = struct {
            fn run(c: *Ctx, obj: *Header) anyerror!void {
                return spec.run(c, c.rt.r.partAs(C, obj).?);
            }
        };
        const id = try rt.addCell(.{ .kind = .step, .class = cid, .name = spec.name, .reads = reads, .via = via, .writes = writes, .run = W.run });
        for (writes) |w| rt.cells.items[w].writer = id;
        rt.orderSteps(id) catch |e| {
            for (writes) |w| rt.cells.items[w].writer = null;
            _ = rt.names.remove(nameKey(cid, spec.name));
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

    /// Puts the steps in class-level order with `new` among them; refuses
    /// a cycle (a step reaching itself through others; a step reading its
    /// own field on other objects through a reference is allowed).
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
            if (i != j and rt.feeds(b, a)) indeg[i] += 1;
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
            for (all.items, 0..) |b, j| if (!done[j] and j != i and rt.feeds(all.items[i], b)) {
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
    pub fn keyOf(rt: *const React, obj: *Header, comptime C: type, comptime name: []const u8) ?Key {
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
        for (list.items, 0..) |k, i| if (k.obj == key.obj and k.cell == key.cell) {
            _ = list.orderedRemove(i);
            return;
        };
    }

    fn hasKey(list: []const Key, key: Key) bool {
        for (list) |k| if (k.obj == key.obj and k.cell == key.cell) return true;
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
        var ts: std.ArrayList(*Header) = .empty;
        defer ts.deinit(rt.al);
        for (cell.via) |v| {
            ts.clearRetainingCapacity();
            try v.targets(rt.r, n.key.obj, rt.al, &ts);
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

    fn wireCell(rt: *React, obj: *Header, c: CellId) Allocator.Error!void {
        const cell = rt.cells.items[c];
        if (obj == &rt.root or cell.class == .none or !rt.r.isA(obj.type, cell.class)) return;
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
    pub fn track(rt: *React, obj: *Header) Allocator.Error!void {
        const g = try rt.objects.getOrPut(rt.al, obj);
        if (!g.found_existing) {
            g.value_ptr.* = .{ .seq = rt.next_seq };
            rt.next_seq += 1;
        }
        for (rt.cells.items, 0..) |_, i| try rt.wireCell(obj, @intCast(i));
    }

    fn untrack(rt: *React, obj: *Header) void {
        const kv = rt.objects.fetchOrderedRemove(obj) orelse return;
        var info = kv.value;
        defer info.keys.deinit(rt.al);
        for (info.keys.items) |c| {
            const key: Key = .{ .obj = obj, .cell = c };
            const n = (rt.nodes.fetchRemove(key) orelse continue).value;
            if (n.teardown) |t| t.run(t.ctx);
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

    fn changed(rt: *React, key: Key) void {
        const n = rt.nodes.get(key) orelse return;
        n.changed_at = rt.tick();
        rt.markFrom(n);
    }

    fn problem(rt: *React, key: Key, err: anyerror) void {
        rt.problems.append(rt.al, .{ .key = key, .err = err }) catch {};
        rt.note(if (err == error.Cycle) .cycle else .failed, key);
    }

    fn note(rt: *React, ev: Event, key: Key) void {
        rt.trace.append(rt.al, .{ .event = ev, .key = key }) catch {};
    }

    /// The problem flagged on `key` since the last safepoint began, if any.
    pub fn problemOf(rt: *const React, key: Key) ?anyerror {
        for (rt.problems.items) |p| if (p.key.obj == key.obj and p.key.cell == key.cell) return p.err;
        return null;
    }

    /// Brings `key` up to date (pull): what is dirty upstream first, then
    /// it, only if something it read changed.
    pub fn ensure(rt: *React, key: Key) void {
        const n = rt.nodes.get(key) orelse return;
        if (!n.dirty) return;
        if (n.computing) {
            rt.problem(key, error.Cycle);
            return;
        }
        n.computing = true;
        defer n.computing = false;
        const cell = rt.cells.items[key.cell];
        switch (cell.kind) {
            .state => {
                if (cell.writer) |w| rt.ensure(.{ .obj = key.obj, .cell = w });
                n.dirty = false;
            },
            .derived, .step => {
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
                    n.verified_at = rt.clock;
                    return;
                }
                if (cell.kind == .derived) rt.runDerived(n, cell) else rt.runStep(n, cell);
            },
            .effect => {},
        }
    }

    fn runDerived(rt: *React, n: *Node, cell: Cell) void {
        rt.runs += 1;
        const buf = rt.al.alignedAlloc(u8, memo_align, cell.size) catch return rt.problem(n.key, error.OutOfMemory);
        var deps: std.ArrayList(Key) = .empty;
        defer deps.deinit(rt.al);
        var ctx: Ctx = .{ .rt = rt, .key = n.key, .deps = &deps };
        const had_err = n.err != null;
        const res = cell.compute.?(&ctx, n.key.obj, buf);
        rt.setDeps(n, &deps) catch |e| rt.problem(n.key, e);
        n.dirty = false;
        if (res) |_| {
            n.err = null;
            if (n.ran and !had_err and cell.eql(n.memo, buf)) {
                rt.al.free(buf);
                rt.note(.cutoff, n.key);
            } else {
                if (n.memo.len > 0) rt.al.free(n.memo);
                n.memo = buf;
                n.changed_at = rt.tick();
                rt.note(.ran, n.key);
            }
        } else |e| {
            rt.al.free(buf);
            if (!had_err or n.err.? != e) n.changed_at = rt.tick();
            n.err = e;
            rt.problem(n.key, e);
        }
        n.ran = true;
        n.verified_at = rt.clock;
    }

    fn runStep(rt: *React, n: *Node, cell: Cell) void {
        rt.runs += 1;
        var staged: std.ArrayList(Staged) = .empty;
        defer {
            for (staged.items) |s| rt.al.free(s.bytes);
            staged.deinit(rt.al);
        }
        var dyn: std.ArrayList(Key) = .empty;
        defer dyn.deinit(rt.al);
        var ctx: Ctx = .{ .rt = rt, .key = n.key, .deps = &dyn, .staged = &staged, .allowed = cell.writes };
        const res = cell.run.?(&ctx, n.key.obj);
        // Reads beyond the declaration become dependencies too.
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
        n.verified_at = rt.clock;
        if (res) |_| {
            n.err = null;
            rt.note(.ran, n.key);
            rt.applyStaged(n.key.obj, staged.items);
        } else |e| {
            n.err = e;
            rt.problem(n.key, e);
        }
    }

    fn applyStaged(rt: *React, obj: *Header, staged: []const Staged) void {
        for (staged) |s| {
            const wc = rt.cells.items[s.cell];
            const part = rt.r.part(obj, wc.class) orelse continue;
            const field = part[wc.offset..][0..wc.size];
            const key: Key = .{ .obj = obj, .cell = s.cell };
            if (wc.eql(field, s.bytes)) {
                rt.note(.cutoff, key);
                continue;
            }
            @memcpy(field, s.bytes);
            rt.note(.wrote, key);
            rt.changed(key);
        }
    }

    // ------------------------------------------------------- public API

    /// `C`'s field or derived value `name` of `obj`, up to date (a pull).
    pub fn get(rt: *React, obj: *Header, comptime C: type, comptime name: []const u8) anyerror!ValueOf(C, name) {
        var c: Ctx = .{ .rt = rt };
        return c.get(obj, C, name);
    }

    /// An action's write of a `$state` field (inside a transaction).
    pub fn set(rt: *React, obj: *Header, comptime C: type, comptime name: []const u8, value: @FieldType(C, name)) Error!void {
        if (!rt.txns.isOpen()) return error.NotInTransaction;
        if (rt.findCell(rt.r.idOf(C) orelse return error.NoSuchType, name)) |c| {
            if (rt.cells.items[c].writer != null) return error.WrittenByStep;
        }
        try rt.txns.set(obj, C, name, value);
    }

    /// Keeps `C`'s `name` of `obj` observed: it is brought up to date at
    /// each transaction's end.
    pub fn subscribe(rt: *React, obj: *Header, comptime C: type, comptime name: []const u8) Error!Sub {
        const key = rt.keyOf(obj, C, name) orelse return error.NoSuchField;
        const n = try rt.nodeOf(key);
        n.subscribers += 1;
        return .{ .key = key };
    }

    pub fn unsubscribe(rt: *React, s: Sub) void {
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
        for (rec.changes) |c| switch (c) {
            .created => |o| try rt.track(o),
            .ref => |x| try rt.rewire(x.holder),
            .destroyed => |o| rt.untrack(o),
        };
        for (rec.writes) |w| {
            const c = rt.offsets.get(.{ w.class, w.offset }) orelse continue;
            const key: Key = .{ .obj = w.obj, .cell = c };
            if (rt.nodes.get(key) == null) continue;
            rt.note(.wrote, key);
            rt.changed(key);
        }
        try rt.runEffects(.pre);
        try rt.pullObserved();
        try rt.runEffects(.post);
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
                n.verified_at = rt.clock;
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
        n.verified_at = rt.clock;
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
        const reads = if (comptime @hasField(S, "reads")) try rt.resolveAny(cid, spec.reads) else try rt.al.alloc(CellId, 0);
        errdefer rt.al.free(reads);
        const via_n = if (comptime @hasField(S, "via")) spec.via.len else 0;
        var via = try rt.al.alloc(Via, via_n);
        errdefer rt.al.free(via);
        if (comptime @hasField(S, "via")) inline for (spec.via, 0..) |v, i| {
            const tid = rt.r.idOf(v[1]) orelse return error.NoSuchType;
            via[i] = .{ .target = rt.findCell(tid, v[2]) orelse return error.NoSuchField, .targets = viaOf(spec.on, v[0]) };
        };
        const W = struct {
            fn run(c: *Ctx, obj: *Header) anyerror!?Teardown {
                if (comptime has_on) return spec.run(c, c.rt.r.partAs(spec.on, obj).?);
                return spec.run(c);
            }
        };
        const when: When = if (comptime @hasField(S, "when")) spec.when else .post;
        const id = try rt.addCell(.{ .kind = .effect, .class = cid, .name = spec.name, .reads = reads, .via = via, .writes = try rt.al.alloc(CellId, 0), .when = when, .effect = W.run });
        if (has_on) {
            for (rt.objects.keys()) |o| try rt.wireCell(o, id);
        } else {
            _ = try rt.nodeOf(.{ .obj = &rt.root, .cell = id });
        }
        return id;
    }

    fn resolveAny(rt: *React, cid: TypeId, names: anytype) Error![]CellId {
        var out = try rt.al.alloc(CellId, names.len);
        errdefer rt.al.free(out);
        inline for (names, 0..) |n, i| out[i] = rt.findCell(cid, n) orelse return error.NoSuchField;
        return out;
    }

    /// Removes an effect: each object's teardown runs, it never runs again.
    pub fn removeEffect(rt: *React, id: CellId) void {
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

    fn rewire(rt: *React, holder: *Header) Allocator.Error!void {
        const info = rt.objects.getPtr(holder) orelse return;
        for (info.keys.items) |c| if (rt.cells.items[c].kind == .step) {
            const n = rt.nodes.get(.{ .obj = holder, .cell = c }) orelse continue;
            try rt.wireStep(n);
            n.dirty = true;
            rt.markFrom(n);
        };
    }

    fn lessSeq(_: void, a: *Node, b: *Node) bool {
        return a.seq < b.seq;
    }

    /// Every dirty node an active subscriber observes, brought up to date
    /// in creation order.
    fn pullObserved(rt: *React) Allocator.Error!void {
        var want: std.ArrayList(*Node) = .empty;
        defer want.deinit(rt.al);
        var it = rt.nodes.valueIterator();
        while (it.next()) |n| if (n.*.subscribers > 0 and n.*.dirty) try want.append(rt.al, n.*);
        std.mem.sort(*Node, want.items, {}, lessSeq);
        for (want.items) |n| rt.ensure(n.key);
    }

    // ---------------------------------------------------- introspection

    pub fn cellName(rt: *const React, key: Key, buf: []u8) []const u8 {
        const c = rt.cells.items[key.cell];
        var tb: [128]u8 = undefined;
        const tn = rt.r.qualifiedName(c.class, &tb);
        return std.fmt.bufPrint(buf, "{s}#{d}.{s}", .{ tn, rt.objSeq(key.obj), c.name }) catch buf[0..0];
    }

    fn objSeq(rt: *const React, obj: *Header) u64 {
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
    for (s.sources) |src| if (src.obj) |o| {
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
    var bsrc = [_]model.Ref(Sheet){.{ .obj = a }};
    var csrc = [_]model.Ref(Sheet){.{ .obj = b }};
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
    var asrc = [_]model.Ref(Sheet){.{ .obj = c }};
    f.t.begin();
    f.r.partAs(Sheet, a).?.sources = &asrc;
    try f.t.setRef(a, &asrc[0].obj, c); // logged: a's step is wired again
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
        if (v > 500) try c.dispatch(.{ .ctx = c.self(), .run = clamp });
        return .{ .run = drop };
    }
    fn pre(c: *Ctx, _: *Gauge) anyerror!?Teardown {
        _ = try c.get(c.self(), Gauge, "level"); // the dependency
        seen_pre[n_pre] = c.peek(c.self(), Gauge, "shown") catch -1;
        n_pre += 1;
        return null;
    }
    fn clamp(p: ?*anyopaque, t: *Txns) anyerror!void {
        const obj: *Header = @ptrCast(@alignCast(p.?));
        try t.set(obj, Gauge, "level", 50);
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
