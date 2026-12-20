// SPDX-License-Identifier: MIT
// Copyright (c) 2026 the Graven authors. MIT-licensed, as Zig's runtime is (Mnemopyx, 2026-12-19): see LICENSE.

//! Object-tree serialization through the type table (step 2 toward
//! Graven's move, Mnemopyx 2026-12-19). A tree is written and read by its
//! field tables alone: no per-type code.
//!
//! - **What is written.** The objects reachable from the roots through
//!   `Ref`s, each once, in the order they are first reached (the roots
//!   first). Each object is its class's qualified name and its parts, root
//!   class first, each part its fields by name. Fields noted `unsaved` are
//!   left out.
//! - **References by index.** A `Ref` is written as its target's index in
//!   the file (`null` for none), and reading makes the pointers again. No
//!   object needs a stored name to be saved.
//! - **Values.** Integers and floats as numbers, bools, enums by name
//!   (a number when the value has none), structs as objects of fields,
//!   arrays and slices as lists (`u8` slices as strings), optionals as
//!   `null` or the value, tagged unions as `{ "field": value }`. Single
//!   and many-item pointers, untagged unions and opaque values are not
//!   written: they cannot be saved by value.
//! - **Tolerant reading.** Fields and parts are matched by name: one the
//!   file lacks keeps its class's default; one the class lacks is skipped.
//!   A class, part or field renamed is therefore a change to look at, not a
//!   crash.
//!
//! The text is JSON:
//!
//!     { "gom": 1, "roots": [0],
//!       "objects": [ { "class": "WorkArea",
//!                      "parts": { "Space": { "name": "Frame1" }, … } }, … ] }

const std = @import("std");
const Allocator = std.mem.Allocator;
const model = @import("model.zig");
const Registry = model.Registry;
const Header = model.Header;
const TypeId = model.TypeId;
const identity = @import("identity.zig");
const Identity = identity.Identity;

pub const version = 1;

pub const WriteError = std.Io.Writer.Error || Allocator.Error;

pub const WriteOptions = struct {
    /// Records the ID of each object that has one in this table.
    identity: ?*const Identity = null,
};

pub const ReadOptions = struct {
    /// Gives each object read with an ID that ID in this table.
    identity: ?*Identity = null,
};

/// Writes the objects reachable from `roots` (through `Ref`s) to `w`.
pub fn write(r: *const Registry, al: Allocator, roots: []const *Header, w: *std.Io.Writer) WriteError!void {
    return writeWith(r, al, roots, w, .{});
}

/// `write`, with options (the identity layer's IDs).
pub fn writeWith(r: *const Registry, al: Allocator, roots: []const *Header, w: *std.Io.Writer, opts: WriteOptions) WriteError!void {
    var order: std.ArrayList(*Header) = .empty;
    defer order.deinit(al);
    var index: std.AutoHashMapUnmanaged(*Header, u32) = .empty;
    defer index.deinit(al);
    for (roots) |o| try reach(r, al, o, &order, &index);
    // Breadth-first: each object's references join the end of the list.
    var i: usize = 0;
    while (i < order.items.len) : (i += 1) {
        const C = struct {
            al: Allocator,
            r: *const Registry,
            order: *std.ArrayList(*Header),
            index: *std.AutoHashMapUnmanaged(*Header, u32),
            err: ?Allocator.Error = null,
            fn f(c: *@This(), to: *Header) void {
                if (c.err != null) return;
                reach(c.r, c.al, to, c.order, c.index) catch |e| {
                    c.err = e;
                };
            }
        };
        var c: C = .{ .al = al, .r = r, .order = &order, .index = &index };
        r.eachRef(order.items[i], &c, C.f);
        if (c.err) |e| return e;
    }

    var s: std.json.Stringify = .{ .writer = w, .options = .{ .whitespace = .indent_1 } };
    try s.beginObject();
    try s.objectField("gom");
    try s.write(version);
    try s.objectField("roots");
    try s.beginArray();
    for (roots) |o| try s.write(index.get(o).?);
    try s.endArray();
    try s.objectField("objects");
    try s.beginArray();
    var nb: [256]u8 = undefined;
    const seen: Seen = .{ .al = al, .order = &order, .index = &index };
    // By place: writing may add objects at the end.
    var k: usize = 0;
    while (k < order.items.len) : (k += 1) {
        const o = order.items[k];
        try s.beginObject();
        try s.objectField("class");
        try s.write(r.qualifiedName(o.type, &nb));
        if (opts.identity) |ids| if (ids.idOf(o)) |id| {
            try s.objectField("id");
            try s.write(&id.hex());
        };
        try s.objectField("parts");
        try s.beginObject();
        var cb: [32]TypeId = undefined;
        for (r.chain(o.type, &cb)) |lv| {
            const c = r.get(lv).?.type.class;
            const p: [*]u8 = @ptrCast(o);
            try s.objectField(r.qualifiedName(lv, &nb));
            try writeValue(r, &s, seen, c.part, @ptrCast(p + c.part_offset));
        }
        try s.endObject();
        try s.endObject();
    }
    try s.endArray();
    try s.endObject();
}

fn reach(r: *const Registry, al: Allocator, o: *Header, order: *std.ArrayList(*Header), index: *std.AutoHashMapUnmanaged(*Header, u32)) Allocator.Error!void {
    _ = r;
    const g = try index.getOrPut(al, o);
    if (g.found_existing) return;
    g.value_ptr.* = @intCast(order.items.len);
    try order.append(al, o);
}

/// Whether a value of `t` is written at all.
fn writable(r: *const Registry, t: TypeId) bool {
    return switch (r.get(t).?.type) {
        .void, .namespace, .@"opaque", .class => false,
        .pointer => |p| p.size == .slice and p.child != .none and writable(r, p.child),
        .@"union" => |u| u.access != null,
        .optional => |o| o.some != null and writable(r, o.child),
        .array => |a| writable(r, a.child),
        else => true,
    };
}

/// The objects written and to write: reached through the type table
/// first; a reference found only while writing (inside a value saved in a
/// form of its own: a codec) joins the end.
const Seen = struct {
    al: Allocator,
    order: *std.ArrayList(*Header),
    index: *std.AutoHashMapUnmanaged(*Header, u32),

    fn get(x: Seen, o: *Header) Allocator.Error!u32 {
        const g = try x.index.getOrPut(x.al, o);
        if (!g.found_existing) {
            g.value_ptr.* = @intCast(x.order.items.len);
            try x.order.append(x.al, o);
        }
        return g.value_ptr.*;
    }
};

fn writeValue(r: *const Registry, s: *std.json.Stringify, index: Seen, t: TypeId, ptr: *anyopaque) WriteError!void {
    const inf = r.get(t).?;
    const bytes: [*]u8 = @ptrCast(ptr);
    if (inf.codec) |cd| {
        // Its own form: made in a scratch arena, written, dropped.
        var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        defer arena.deinit();
        const fi = r.get(cd.file).?;
        const tmp = (arena.allocator().rawAlloc(@max(1, fi.size), fi.alignment, @returnAddress()) orelse return error.OutOfMemory);
        try cd.to(arena.allocator(), ptr, @ptrCast(tmp));
        return writeValue(r, s, index, cd.file, @ptrCast(tmp));
    }
    switch (inf.type) {
        .bool => try s.write(bytes[0] != 0),
        .int => |i| try writeInt(s, bytes[0..inf.size], i),
        .float => |bits| try s.write(readFloat(bytes, bits)),
        .@"enum" => |e| {
            const tag = r.get(e.tag).?;
            const v = loadInt(bytes[0..tag.size], tag.type.int);
            const name = if (std.math.cast(i64, v)) |x| e.nameOf(x) else null;
            if (name) |n| try s.write(n) else try s.print("{d}", .{v});
        },
        .@"struct" => |st| {
            if (st.list) {
                // A list: its items.
                const items = for (st.fields) |f| {
                    if (std.mem.eql(u8, f.name, "items")) break f;
                } else unreachable;
                return writeValue(r, s, index, items.type, @ptrCast(bytes + items.offset));
            }
            try s.beginObject();
            for (st.fields) |f| {
                if (f.notes.unsaved or !writable(r, f.type)) continue;
                try s.objectField(f.name);
                try writeValue(r, s, index, f.type, @ptrCast(bytes + f.offset));
            }
            try s.endObject();
        },
        .array => |a| {
            const sz = r.get(a.child).?.size;
            try s.beginArray();
            for (0..a.len) |k| try writeValue(r, s, index, a.child, @ptrCast(bytes + k * sz));
            try s.endArray();
        },
        .pointer => |p| {
            const sl: *const []u8 = @ptrCast(@alignCast(ptr));
            const ci = r.get(p.child).?;
            if (ci.type == .int and ci.size == 1) return s.write(sl.ptr[0..sl.len]);
            try s.beginArray();
            for (0..sl.len) |k| try writeValue(r, s, index, p.child, @ptrCast(sl.ptr + k * ci.size));
            try s.endArray();
        },
        .optional => |o| if (o.some.?(ptr)) |pl| try writeValue(r, s, index, o.child, pl) else try s.write(null),
        .@"union" => |u| {
            const acc = u.access.?;
            const fd = u.fields[acc.active(ptr)];
            try s.beginObject();
            try s.objectField(fd.name);
            if (writable(r, fd.type)) try writeValue(r, s, index, fd.type, acc.payload(ptr)) else try s.write(null);
            try s.endObject();
        },
        .ref => {
            const p: *const ?*Header = @ptrCast(@alignCast(ptr));
            if (p.*) |to| try s.write(try index.get(to)) else try s.write(null);
        },
        else => try s.write(null),
    }
}

fn loadInt(b: []const u8, i: model.Int) i129 {
    const raw = std.mem.readVarInt(u128, b, .little);
    const bits: u8 = @intCast(@min(i.bits, 128));
    if (bits == 0) return 0;
    const masked: u128 = if (bits == 128) raw else raw & ((@as(u128, 1) << @intCast(bits)) - 1);
    if (i.signedness == .signed and bits > 0 and (masked >> @intCast(bits - 1)) & 1 == 1) {
        return @as(i129, masked) - (@as(i129, 1) << @intCast(bits));
    }
    return masked;
}

fn storeInt(b: []u8, v: i129) void {
    const raw: u128 = @truncate(@as(u129, @bitCast(v)));
    var buf: [16]u8 = undefined;
    std.mem.writeInt(u128, &buf, raw, .little);
    @memcpy(b, buf[0..b.len]);
}

fn writeInt(s: *std.json.Stringify, b: []const u8, i: model.Int) std.Io.Writer.Error!void {
    if (b.len > 16) return s.write(null);
    try s.print("{d}", .{loadInt(b, i)});
}

fn readFloat(b: [*]const u8, bits: u16) f64 {
    return switch (bits) {
        16 => @floatCast(@as(*align(1) const f16, @ptrCast(b)).*),
        32 => @floatCast(@as(*align(1) const f32, @ptrCast(b)).*),
        64 => @as(*align(1) const f64, @ptrCast(b)).*,
        80 => @floatCast(@as(*align(1) const f80, @ptrCast(b)).*),
        else => @floatCast(@as(*align(1) const f128, @ptrCast(b)).*),
    };
}

fn storeFloat(b: [*]u8, bits: u16, v: f64) void {
    switch (bits) {
        16 => @as(*align(1) f16, @ptrCast(b)).* = @floatCast(v),
        32 => @as(*align(1) f32, @ptrCast(b)).* = @floatCast(v),
        64 => @as(*align(1) f64, @ptrCast(b)).* = v,
        80 => @as(*align(1) f80, @ptrCast(b)).* = v,
        else => @as(*align(1) f128, @ptrCast(b)).* = v,
    }
}

// ------------------------------------------------------------- reading

pub const ReadError = model.Error || identity.Error || std.json.ParseError(std.json.Scanner) || error{ BadFile, UnknownClass };

/// What `read` made: every object in file order, the roots among them.
pub const Tree = struct {
    objects: []*Header,
    roots: []*Header,

    /// Destroys every object and frees the lists (not the slices the
    /// objects' fields hold: those are in the data allocator's memory).
    pub fn deinit(t: Tree, r: *Registry, al: Allocator) void {
        for (t.objects) |o| r.destroy(al, o);
        al.free(t.objects);
        al.free(t.roots);
    }
};

/// Reads a tree written by `write`. Objects are made by `al`; the
/// memory their slices (strings, lists) need comes from `data`, which the
/// caller keeps as long as the objects (an arena, say).
pub fn read(r: *Registry, al: Allocator, data: Allocator, text: []const u8) ReadError!Tree {
    return readWith(r, al, data, text, .{});
}

/// `read`, with options (the identity layer's IDs).
pub fn readWith(r: *Registry, al: Allocator, data: Allocator, text: []const u8, opts: ReadOptions) ReadError!Tree {
    var arena: std.heap.ArenaAllocator = .init(al);
    defer arena.deinit();
    const doc = try std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), text, .{});
    const top = switch (doc) {
        .object => |o| o,
        else => return error.BadFile,
    };
    const objs = (top.get("objects") orelse return error.BadFile).array.items;
    const out = try al.alloc(*Header, objs.len);
    var made: usize = 0;
    errdefer {
        for (out[0..made]) |o| r.destroy(al, o);
        al.free(out);
    }
    // Every object first, so references can point anywhere.
    for (objs) |ov| {
        const o = if (ov == .object) ov.object else return error.BadFile;
        const cls = o.get("class") orelse return error.BadFile;
        if (cls != .string) return error.BadFile;
        const t = byQualifiedName(r, cls.string) orelse return error.UnknownClass;
        out[made] = try r.create(al, t);
        made += 1;
        if (opts.identity) |ids| if (o.get("id")) |iv| {
            const id = if (iv == .string) identity.Id.parse(iv.string) orelse return error.BadFile else return error.BadFile;
            try ids.assign(al, out[made - 1], id);
        };
    }
    const ctx: Ctx = .{ .r = r, .data = data, .objects = out };
    var nb: [256]u8 = undefined;
    for (objs, out) |ov, obj| {
        const parts = (ov.object.get("parts") orelse continue);
        if (parts != .object) return error.BadFile;
        var cb: [32]TypeId = undefined;
        for (r.chain(obj.type, &cb)) |lv| {
            const pv = parts.object.get(r.qualifiedName(lv, &nb)) orelse continue;
            const c = r.get(lv).?.type.class;
            const p: [*]u8 = @ptrCast(obj);
            try ctx.readValue(c.part, @ptrCast(p + c.part_offset), pv);
        }
    }
    const rv = (top.get("roots") orelse return error.BadFile).array.items;
    const roots = try al.alloc(*Header, rv.len);
    errdefer al.free(roots);
    for (rv, roots) |v, *o| o.* = out[try ctx.indexOf(v) orelse return error.BadFile];
    return .{ .objects = out, .roots = roots };
}

/// The class named `name` (`Scope.Name`, scopes from the root).
pub fn byQualifiedName(r: *const Registry, name: []const u8) ?TypeId {
    var scope: TypeId = .none;
    var it = std.mem.splitScalar(u8, name, '.');
    while (it.next()) |part| scope = r.lookup(scope, part) orelse return null;
    return scope;
}

const Ctx = struct {
    r: *Registry,
    data: Allocator,
    objects: []*Header,

    /// A value about to be read: its type's defaults where it has them
    /// (fields the file lacks, or never saved, keep them), else zeros.
    fn initValue(c: Ctx, t: TypeId, ptr: *anyopaque) void {
        const inf = c.r.get(t).?;
        const bytes: [*]u8 = @ptrCast(ptr);
        if (inf.type == .@"struct") {
            const st = inf.type.@"struct";
            if (st.defaults) |d| {
                const src: [*]const u8 = @ptrCast(d);
                @memcpy(bytes[0..inf.size], src[0..inf.size]);
                return;
            }
            // Field by field: a field's own default, else its type's.
            @memset(bytes[0..inf.size], 0);
            for (st.fields) |f| {
                const fs = c.r.get(f.type).?.size;
                if (f.default) |d| {
                    const src: [*]const u8 = @ptrCast(d);
                    @memcpy(bytes[f.offset..][0..fs], src[0..fs]);
                } else c.initValue(f.type, @ptrCast(bytes + f.offset));
            }
            return;
        }
        @memset(bytes[0..inf.size], 0);
    }

    fn indexOf(c: Ctx, v: std.json.Value) ReadError!?usize {
        const n: i64 = switch (v) {
            .null => return null,
            .integer => |n| n,
            else => return error.BadFile,
        };
        if (n < 0 or n >= c.objects.len) return error.BadFile;
        return @intCast(n);
    }

    fn readValue(c: Ctx, t: TypeId, ptr: *anyopaque, v: std.json.Value) ReadError!void {
        const r = c.r;
        const inf = r.get(t).?;
        const bytes: [*]u8 = @ptrCast(ptr);
        if (inf.codec) |cd| {
            const fi = r.get(cd.file).?;
            const tmp = (c.data.rawAlloc(@max(1, fi.size), fi.alignment, @returnAddress()) orelse return error.OutOfMemory);
            c.initValue(cd.file, @ptrCast(tmp));
            try c.readValue(cd.file, @ptrCast(tmp), v);
            cd.from(c.data, @ptrCast(tmp), ptr) catch |e| return if (e == error.OutOfMemory) error.OutOfMemory else error.BadFile;
            return;
        }
        switch (inf.type) {
            .bool => bytes[0] = @intFromBool(switch (v) {
                .bool => |b| b,
                else => return error.BadFile,
            }),
            .int => if (inf.size <= 16) storeInt(bytes[0..inf.size], try intOf(v)),
            .float => |bits| storeFloat(bytes, bits, switch (v) {
                .float => |f| f,
                .integer => |n| @floatFromInt(n),
                .number_string => |s| std.fmt.parseFloat(f64, s) catch return error.BadFile,
                else => return error.BadFile,
            }),
            .@"enum" => |e| {
                const tag = r.get(e.tag).?;
                const n: i129 = switch (v) {
                    .string => |s| for (e.names, e.values) |nm, x| {
                        if (std.mem.eql(u8, nm, s)) break x;
                    } else return error.BadFile,
                    else => try intOf(v),
                };
                storeInt(bytes[0..tag.size], n);
            },
            .@"struct" => |st| {
                if (st.list) {
                    const items = for (st.fields) |f| {
                        if (std.mem.eql(u8, f.name, "items")) break f;
                    } else unreachable;
                    const cap = for (st.fields) |f| {
                        if (std.mem.eql(u8, f.name, "capacity")) break f;
                    } else unreachable;
                    try c.readValue(items.type, @ptrCast(bytes + items.offset), v);
                    const sl: *const []u8 = @ptrCast(@alignCast(bytes + items.offset));
                    const n: usize = sl.len;
                    @memcpy(bytes[cap.offset..][0..@sizeOf(usize)], std.mem.asBytes(&n));
                    return;
                }
                if (v != .object) return error.BadFile;
                for (st.fields) |f| {
                    if (f.notes.unsaved) continue;
                    const fv = v.object.get(f.name) orelse continue;
                    // A value the file has starts from its type's
                    // defaults (not whatever the field held: a part's
                    // field may be `undefined` by default).
                    c.initValue(f.type, @ptrCast(bytes + f.offset));
                    try c.readValue(f.type, @ptrCast(bytes + f.offset), fv);
                }
            },
            .array => |a| {
                if (v != .array) return error.BadFile;
                const sz = r.get(a.child).?.size;
                for (v.array.items[0..@min(a.len, v.array.items.len)], 0..) |x, k|
                    try c.readValue(a.child, @ptrCast(bytes + k * sz), x);
            },
            .pointer => |p| {
                if (p.size != .slice or p.child == .none) return;
                const ci = r.get(p.child).?;
                const sl: *[]u8 = @ptrCast(@alignCast(ptr));
                if (v == .string and ci.type == .int and ci.size == 1) {
                    const m = try c.data.dupe(u8, v.string);
                    sl.* = m;
                    return;
                }
                if (v != .array) return error.BadFile;
                const n = v.array.items.len;
                const mem = (c.data.rawAlloc(@max(1, n * ci.size), ci.alignment, @returnAddress()) orelse return error.OutOfMemory)[0 .. n * ci.size];
                for (v.array.items, 0..) |x, k| {
                    c.initValue(p.child, @ptrCast(mem.ptr + k * ci.size));
                    try c.readValue(p.child, @ptrCast(mem.ptr + k * ci.size), x);
                }
                sl.* = mem.ptr[0..n];
            },
            .optional => |o| {
                const set = o.set orelse return;
                if (v == .null) {
                    _ = set(ptr, false);
                } else {
                    const pl = set(ptr, true).?;
                    c.initValue(o.child, pl);
                    try c.readValue(o.child, pl, v);
                }
            },
            .@"union" => |u| {
                const acc = u.access orelse return;
                if (v != .object or v.object.count() != 1) return error.BadFile;
                const name = v.object.keys()[0];
                for (u.fields, 0..) |f, k| if (std.mem.eql(u8, f.name, name)) {
                    const pl = acc.activate(ptr, @intCast(k));
                    c.initValue(f.type, pl);
                    const x = v.object.values()[0];
                    if (x != .null or r.get(f.type).?.type == .optional) try c.readValue(f.type, pl, x);
                    return;
                };
                return error.BadFile;
            },
            .ref => {
                const p: *?*Header = @ptrCast(@alignCast(ptr));
                p.* = if (try c.indexOf(v)) |k| c.objects[k] else null;
            },
            else => {},
        }
    }

    fn intOf(v: std.json.Value) ReadError!i129 {
        return switch (v) {
            .integer => |n| n,
            .number_string => |s| std.fmt.parseInt(i129, s, 10) catch error.BadFile,
            else => error.BadFile,
        };
    }
};

// ----------------------------------------------------------------- tests

const Shape = union(enum) { circle: f64, rect: struct { w: f64, h: f64 }, none };

const Space = struct {
    pub const _class = .{};
    pub const _fields = .{ .cache = .unsaved };
    name: []const u8 = "",
    cache: u32 = 7,
};

const Canvas = struct {
    pub const _class = .{ .extends = Space };
    units: enum { mm, in } = .mm,
    bound: ?[4]f64 = null,
    shape: Shape = .none,
    big: u128 = 0,
    small: i5 = 0,
};

const Frame = struct {
    pub const _class = .{ .name = "WorkArea", .extends = Canvas };
    margin: f32 = 0,
    shown_in: model.Ref(Space) = .{},
    insets: []const model.Ref(Space) = &.{},
    tags: []const []const u8 = &.{},
};

const Sketch = struct {
    pub const _class = .{ .extends = Space };
    back: model.Ref(Space) = .{},
};

test "a tree written and read again through the field tables" {
    const al = std.testing.allocator;
    const S = model.Static(.{ Frame, Sketch });
    var r: Registry = .{};
    defer r.deinit(al);
    try S.register(&r, al);

    const a = try S.create(&r, al, Frame);
    defer r.destroy(al, a);
    const b = try S.create(&r, al, Sketch);
    defer r.destroy(al, b);
    S.partAs(&r, Space, a).?.* = .{ .name = "Frame \"1\"", .cache = 99 };
    S.partAs(&r, Canvas, a).?.* = .{ .units = .in, .bound = .{ 0, 0, 120, 150.5 }, .shape = .{ .rect = .{ .w = 2, .h = 3 } }, .big = std.math.maxInt(u128), .small = -16 };
    const refs = [_]model.Ref(Space){ .{ .obj = b }, .{}, .{ .obj = a } };
    const tags = [_][]const u8{ "left", "top" };
    S.partAs(&r, Frame, a).?.* = .{ .margin = 2.5, .shown_in = .{ .obj = b }, .insets = &refs, .tags = &tags };
    S.partAs(&r, Space, b).?.name = "Sketch1";
    // A cycle: the sketch refers back to the frame.
    S.partAs(&r, Sketch, b).?.back = .{ .obj = a };

    var buf: std.Io.Writer.Allocating = .init(al);
    defer buf.deinit();
    try write(&r, al, &.{a}, &buf.writer);
    const text = buf.written();
    // The unsaved field is left out.
    try std.testing.expect(std.mem.indexOf(u8, text, "cache") == null);

    // Read into a registry of its own, as another run would.
    var r2: Registry = .{};
    defer r2.deinit(al);
    try S.register(&r2, al);
    var data: std.heap.ArenaAllocator = .init(al);
    defer data.deinit();
    const tree = try read(&r2, al, data.allocator(), text);
    defer tree.deinit(&r2, al);
    try std.testing.expectEqual(@as(usize, 2), tree.objects.len);
    const a2 = tree.roots[0];
    const sp = S.partAs(&r2, Space, a2).?;
    try std.testing.expectEqualStrings("Frame \"1\"", sp.name);
    try std.testing.expectEqual(@as(u32, 7), sp.cache); // its default, never saved
    const cv = S.partAs(&r2, Canvas, a2).?;
    try std.testing.expectEqual(.in, cv.units);
    try std.testing.expectEqual([4]f64{ 0, 0, 120, 150.5 }, cv.bound.?);
    try std.testing.expectEqual(@as(f64, 3), cv.shape.rect.h);
    try std.testing.expectEqual(@as(u128, std.math.maxInt(u128)), cv.big);
    try std.testing.expectEqual(@as(i5, -16), cv.small);
    const fr = S.partAs(&r2, Frame, a2).?;
    try std.testing.expectEqual(@as(f32, 2.5), fr.margin);
    const b2 = fr.shown_in.obj.?;
    try std.testing.expectEqualStrings("Sketch1", S.partAs(&r2, Space, b2).?.name);
    try std.testing.expectEqual(@as(usize, 3), fr.insets.len);
    try std.testing.expect(fr.insets[0].obj == b2 and fr.insets[1].obj == null and fr.insets[2].obj == a2);
    try std.testing.expectEqualStrings("top", fr.tags[1]);
    try std.testing.expect(S.partAs(&r2, Sketch, b2).?.back.obj == a2);

    // Tolerant: an unknown field and a missing one.
    const t2 =
        \\{"gom":1,"roots":[0],"objects":[{"class":"Sketch","parts":{"Space":{"name":"S","gone":3}}}]}
    ;
    const tree2 = try read(&r2, al, data.allocator(), t2);
    defer tree2.deinit(&r2, al);
    try std.testing.expectEqualStrings("S", S.partAs(&r2, Space, tree2.roots[0]).?.name);
    try std.testing.expectError(error.UnknownClass, read(&r2, al, data.allocator(), "{\"gom\":1,\"roots\":[],\"objects\":[{\"class\":\"Nope\"}]}"));
}

const Row = struct {
    name: []const u8 = "",
    width: u32 = 64,
    /// Never saved: back to its default on reading.
    cache: u32 = 7,
    pub const _fields = .{ .cache = .unsaved };
};

/// A hash map saved in a form of its own.
const Index = struct {
    map: std.AutoHashMapUnmanaged(u32, u32) = .empty,
    pub const Pair = struct { k: u32, v: u32 };
    pub const File = []const Pair;
    pub fn toFile(x: Index, a: Allocator) Allocator.Error!File {
        const out = try a.alloc(Pair, x.map.count());
        var it = x.map.iterator();
        var i: usize = 0;
        while (it.next()) |e| : (i += 1) out[i] = .{ .k = e.key_ptr.*, .v = e.value_ptr.* };
        std.mem.sort(Pair, out, {}, struct {
            fn lt(_: void, p: Pair, q: Pair) bool {
                return p.k < q.k;
            }
        }.lt);
        return out;
    }
    pub fn fromFile(f: File, a: Allocator) !Index {
        var x: Index = .{};
        for (f) |p| try x.map.put(a, p.k, p.v);
        return x;
    }
};

const Book = struct {
    pub const _class = .{};
    rows: std.ArrayList(Row) = .empty,
    index: Index = .{},
};

test "lists saved as their items, types in a form of their own, defaults for what is not saved" {
    const al = std.testing.allocator;
    // Objects in an arena: not tracked.
    var r: Registry = .{ .track = false };
    defer r.deinit(al);
    _ = try r.class(al, Book);
    var arena = std.heap.ArenaAllocator.init(al);
    defer arena.deinit();
    const a = arena.allocator();
    const b = try r.create(a, r.idOf(Book).?);
    const bk = r.partAs(Book, b).?;
    bk.* = .{};
    try bk.rows.append(a, .{ .name = "one", .width = 10, .cache = 99 });
    try bk.rows.append(a, .{ .name = "two" });
    try bk.index.map.put(a, 3, 30);
    try bk.index.map.put(a, 1, 10);
    var out: std.Io.Writer.Allocating = .init(al);
    defer out.deinit();
    try write(&r, al, &.{b}, &out.writer);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "capacity") == null);
    var squeezed: std.ArrayList(u8) = .empty;
    defer squeezed.deinit(al);
    for (out.written()) |ch| if (ch != ' ' and ch != '\n') try squeezed.append(al, ch);
    try std.testing.expect(std.mem.indexOf(u8, squeezed.items, "\"index\":[{\"k\":1,\"v\":10},{\"k\":3,\"v\":30}]") != null);
    const back = try read(&r, a, a, out.written());
    const bb = r.partAs(Book, back.roots[0]).?;
    try std.testing.expectEqual(@as(usize, 2), bb.rows.items.len);
    try std.testing.expectEqual(bb.rows.items.len, bb.rows.capacity);
    try std.testing.expectEqualStrings("one", bb.rows.items[0].name);
    try std.testing.expectEqual(@as(u32, 7), bb.rows.items[0].cache);
    try std.testing.expectEqual(@as(u32, 64), bb.rows.items[1].width);
    try bb.rows.append(a, .{ .name = "three" });
    try std.testing.expectEqual(@as(u32, 30), bb.index.map.get(3).?);
}

const Note = struct {
    pub const _class = .{};
    text: []const u8 = "",
};

/// References only inside a form of its own.
const Notes = struct {
    list: std.ArrayList(Ref(Note)) = .empty,
    pub const File = []const Ref(Note);
    pub fn toFile(x: Notes, a: Allocator) Allocator.Error!File {
        return a.dupe(Ref(Note), x.list.items);
    }
    pub fn fromFile(f: File, a: Allocator) !Notes {
        var x: Notes = .{};
        try x.list.appendSlice(a, f);
        return x;
    }
};

const Board = struct {
    pub const _class = .{};
    notes: Notes = .{},
};

const Ref = model.Ref;

test "objects referred to only inside a value saved in a form of its own are written too" {
    const al = std.testing.allocator;
    var r: Registry = .{ .track = false };
    defer r.deinit(al);
    _ = try r.class(al, Board);
    _ = try r.class(al, Note);
    var arena = std.heap.ArenaAllocator.init(al);
    defer arena.deinit();
    const a = arena.allocator();
    const b = try r.create(a, r.idOf(Board).?);
    const n = try r.create(a, r.idOf(Note).?);
    r.partAs(Note, n).?.text = "hello";
    const bd = r.partAs(Board, b).?;
    bd.* = .{};
    try bd.notes.list.append(a, .{ .obj = n });
    var out: std.Io.Writer.Allocating = .init(al);
    defer out.deinit();
    try write(&r, al, &.{b}, &out.writer);
    const back = try read(&r, a, a, out.written());
    const nb = r.partAs(Board, back.roots[0]).?;
    try std.testing.expectEqual(@as(usize, 1), nb.notes.list.items.len);
    try std.testing.expectEqualStrings("hello", r.partAs(Note, nb.notes.list.items[0].obj.?).?.text);
}
