// SPDX-License-Identifier: MIT
// Copyright (c) 2026 the Graven authors. MIT-licensed, as Zig's runtime is (Mnemopyx, 2026-12-19): see LICENSE.

//! Object trees as binary (Mnemopyx, 2026-12-20: "Binary, little-endian
//! with conversion for big-endian hosts"; JSON, `serial.writeJson`, is
//! kept as the readable form, and `dump` turns a binary file into it).
//!
//! The file says what shape it was written in once, in its type table,
//! and its values carry no names:
//!
//!     magic "GOM\x00bin\x01", version u16, flags u16 (bit 0: IDs)
//!     types    u32 count, each a descriptor (below)
//!     objects  u32 count, each its class (a type's index), then, with
//!              IDs, a presence byte and 16 bytes
//!     roots    u32 count, each an object's index
//!     values   each object's parts in order, root class first, each its
//!              part's value
//!
//! With more flags (which make it version 2): each object's number in the
//! set of files (bit 5; a u32 plus one after its class and ID, 0: none:
//! `serial.Outside`), so a reader finds them without knowing how they were
//! counted; and, before the values, what an older program kept of a newer
//! one's file (bit 4; `kept.zig`): a type table of its own, then a u32
//! count of entries, each its object's index, where in that object's
//! values the value it was in starts, that value's type (an index into
//! `types`), what it is (`kept.Kind`, u8), its name, its type (an index
//! into the section's own table), its bytes (a u32 length first) and a
//! u32 count of entries kept inside it, the same but for the object and
//! with `types` the section's own. An entry's value belongs where it says:
//! a field of the struct there, or in place of the value there.
//!
//! Every number is little-endian, whatever the host. A value is written
//! by its type: a bool a byte; an integer its width in bytes (`u24`: 3);
//! a float its IEEE bits (`f80`: 10 bytes), so it reads back exactly; an
//! enum its tag's integer; a struct its saved fields in its descriptor's
//! order (a `_saved` copy, when it has one); an array its items; a slice
//! a u32 count and its items (bytes as they are); a list as its items'
//! slice; an optional a presence byte and the value; a tagged union its
//! field's index (u32) and that field's value; a `Ref` its target's
//! index plus one (0: none); a type with a form of its own, that form.
//!
//! A descriptor: its kind (u8), its name, whether it is written at all,
//! its shape hash (`serial.shapeHash`, u64), its form of its own (u32
//! index plus one, 0: none), and what its kind needs: an int's
//! signedness and bits, a float's bits, an enum's tag and names with
//! values, a struct's list flag and fields (name, type, old name), a
//! union's tag (index plus one) and fields, an optional's or array's
//! child (and an array's length), a pointer's size and child (plus one),
//! a ref's target, a class's base (plus one) and part. Strings are a u32
//! length and their bytes.
//!
//! **Reading** walks each value by the file's descriptor and puts it
//! where the reader's own type has it: struct fields matched by name
//! (or the old name a field notes, `.was`), union fields by name, enum
//! values by name, integers and floats converted between widths, a
//! value turned optional or no longer optional, a list read from a slice
//! and back. What the reader's type lacks is skipped, or, with
//! `serial.ReadOptions.kept`, kept to be written back; what the file
//! lacks keeps its default. A struct whose shape hash differs from the
//! reader's own is brought up to date by its `_upgrade`, given the value
//! as the file held it (`serial.Old`: its fields as JSON values).

const std = @import("std");
const Allocator = std.mem.Allocator;
const model = @import("model.zig");
const serial = @import("serial.zig");
const identity = @import("identity.zig");
const kept_ = @import("kept.zig");
const Kept = kept_.Kept;
const Registry = model.Registry;
const Obj = model.Obj;
const RefSlot = model.RefSlot;
const TypeId = model.TypeId;
const TypeDef = model.TypeDef;

pub const magic = "GOM\x00bin\x01";
pub const version: u16 = 2;

/// The head's flags.
const Flags = packed struct(u16) {
    ids: bool = false,
    shared_types: bool = false,
    outside: bool = false,
    value: bool = false,
    kept: bool = false,
    numbers: bool = false,
    _: u10 = 0,
};

const native = @import("builtin").cpu.arch.endian();

/// Whether `bytes` are a binary tree file.
pub fn isBinary(bytes: []const u8) bool {
    return bytes.len >= magic.len and std.mem.eql(u8, bytes[0..magic.len], magic);
}

/// A type's kind in files: fixed numbers, whatever `model.Type`'s order.
const Kind = enum(u8) {
    void = 0,
    bool = 1,
    int = 2,
    float = 3,
    @"enum" = 4,
    @"struct" = 5,
    @"union" = 6,
    optional = 7,
    array = 8,
    pointer = 9,
    ref = 10,
    class = 11,
    namespace = 12,
    @"opaque" = 13,
    @"fn" = 14,
    function = 15,
    /// (Never in files: nothing saved is made of one.)
    interface = 16,
    _,
};

fn kindOf(t: model.Type) Kind {
    return switch (t) {
        inline else => |_, tag| @field(Kind, @tagName(tag)),
    };
}

fn floatBytes(bits: u16) usize {
    return switch (bits) {
        16 => 2,
        32 => 4,
        64 => 8,
        80 => 10,
        else => 16,
    };
}

fn intBytes(bits: u16) usize {
    return (@as(usize, bits) + 7) / 8;
}

// ------------------------------------------------------------- writing

pub const Out = struct {
    al: Allocator,
    buf: std.ArrayList(u8) = .empty,

    fn raw(o: *Out, b: []const u8) Allocator.Error!void {
        try o.buf.appendSlice(o.al, b);
    }
    fn int(o: *Out, comptime T: type, v: T) Allocator.Error!void {
        var b: [@divExact(@typeInfo(T).int.bits, 8)]u8 = undefined;
        std.mem.writeInt(T, &b, v, .little);
        try o.raw(&b);
    }
    fn str(o: *Out, s: []const u8) Allocator.Error!void {
        try o.int(u32, @intCast(s.len));
        try o.raw(s);
    }
    /// The low `n` bytes of a value in memory (`size` bytes, the host's
    /// byte order), little-endian.
    fn low(o: *Out, mem: [*]const u8, size: usize, n: usize) Allocator.Error!void {
        if (n == 0) return;
        if (native == .little) return o.raw(mem[0..n]);
        var k: usize = 0;
        while (k < n) : (k += 1) try o.buf.append(o.al, mem[size - 1 - k]);
    }
};

pub const WriteError = serial.WriteError;

/// Writes the objects reachable from `roots` (through `Ref`s) to `w`.
pub fn write(r: *const Registry, al: Allocator, roots: []const Obj, w: *std.Io.Writer) WriteError!void {
    return writeWith(r, al, roots, w, .{});
}

/// `write`, with options (the identity layer's IDs).
pub fn writeWith(r: *const Registry, al: Allocator, roots: []const Obj, w: *std.Io.Writer, opts: serial.WriteOptions) WriteError!void {
    return writeTree(r, al, roots, null, w, opts);
}

/// One value of type `t` at `ptr` (an action's arguments, a layout), with
/// the objects it reaches: a tree file whose roots are none and whose
/// value follows the objects. With `opts.refs`, references to objects it
/// gives an ID for are written by that ID (`readValueFile` finds them
/// again), not followed.
pub fn writeValueFile(r: *const Registry, al: Allocator, t: TypeId, ptr: *const anyopaque, w: *std.Io.Writer, opts: serial.WriteOptions) WriteError!void {
    return writeTree(r, al, &.{}, .{ .t = t, .ptr = @constCast(ptr) }, w, opts);
}

/// `writeValueFile` into memory from `al`.
pub fn encodeValue(r: *const Registry, al: Allocator, t: TypeId, ptr: *const anyopaque, opts: serial.WriteOptions) WriteError![]u8 {
    var aw: std.Io.Writer.Allocating = .init(al);
    defer aw.deinit();
    writeValueFile(r, al, t, ptr, &aw.writer, opts) catch |e| return switch (e) {
        error.WriteFailed => error.OutOfMemory,
        else => |x| x,
    };
    return aw.toOwnedSlice();
}

const Value = struct { t: TypeId, ptr: *anyopaque };

fn writeTree(r: *const Registry, al: Allocator, roots: []const Obj, value: ?Value, w: *std.Io.Writer, opts: serial.WriteOptions) WriteError!void {
    var order: std.ArrayList(Obj) = .empty;
    defer order.deinit(al);
    var index: std.AutoHashMapUnmanaged(Obj, u32) = .empty;
    defer index.deinit(al);
    try serial.gatherKept(r, al, roots, &order, &index, opts.outside, opts.kept);

    // The values first: writing may reach objects only a form of its own
    // refers to, which join the end.
    var put: Put = .{ .al = al, .kept = opts.kept orelse &no_kept, .out = .{ .al = al } };
    defer put.deinit();
    const seen: serial.Seen = .{ .al = al, .order = &order, .index = &index, .outside = opts.outside, .refs = opts.refs, .put = if (put.kept.isEmpty()) null else &put };
    var tail: Out = .{ .al = al };
    defer tail.buf.deinit(al);
    if (value) |v| try writeValue(r, &tail, seen, v.t, v.ptr, null);
    var body: Out = .{ .al = al };
    defer body.buf.deinit(al);
    var k: usize = 0;
    while (k < order.items.len) : (k += 1) {
        const o = order.items[k];
        const node: ?*const kept_.Node = if (seen.put != null) put.kept.nodeOf(o) else null;
        put.obj = @intCast(k);
        put.base = body.buf.items.len;
        if (node) |n| for (n.extra.items) |*x| try put.entry(seen, 0, o.type, x.kind, x.name, &x.blob);
        var cb: [32]TypeId = undefined;
        for (r.chain(o.type, &cb)) |lv| {
            const c = r.get(lv).?.type.class;
            const p = o.bytes();
            try writeValue(r, &body, seen, c.part, @ptrCast(p + c.part_offset), if (node) |n| n.kid(.{ .index = @backingInt(lv) }) else null);
        }
    }

    try serial.allStored(r, order.items);

    var own: TypeTable = .{};
    defer own.deinit(al);
    const table = opts.types orelse &own;
    for (order.items) |o| try serial.collect(r, al, o.type, &table.list, &table.at);
    if (value) |v| try serial.collectWith(r, al, v.t, &table.list, &table.at, opts.refs);
    const at = &table.at;

    var head: Out = .{ .al = al };
    defer head.buf.deinit(al);
    try head.raw(magic);
    const flags: Flags = .{ .ids = opts.identity != null, .shared_types = opts.types != null, .outside = opts.outside != null, .value = value != null, .kept = put.n > 0, .numbers = opts.outside != null };
    try head.int(u16, if (flags.kept or flags.numbers) version else 1);
    try head.int(u16, @bitCast(flags));
    if (opts.types == null) try own.writeInto(r, &head);
    try head.int(u32, @intCast(order.items.len));
    for (order.items) |o| {
        try head.int(u32, at.get(o.type).?);
        if (opts.identity) |ids| {
            if (ids.idOf(o)) |id| {
                try head.int(u8, 1);
                try head.int(u128, @backingInt(id));
            } else try head.int(u8, 0);
        }
        if (opts.outside) |os| try head.int(u32, if (os.at.get(o)) |n| n + 1 else 0);
    }
    try head.int(u32, @intCast(roots.len));
    for (roots) |o| try head.int(u32, index.get(o).?);
    if (value) |v| try head.int(u32, at.get(v.t).?);
    if (flags.kept) try put.finish(&head, at);
    try w.writeAll(head.buf.items);
    try w.writeAll(body.buf.items);
    try w.writeAll(tail.buf.items);
}

const no_kept: Kept = .{};

/// The section of what is kept, made as the values are written.
pub const Put = struct {
    al: Allocator,
    kept: *const Kept,
    /// Its entries, their enclosing values' types to be filled in once
    /// the type table is whole (`where`).
    out: Out,
    n: u32 = 0,
    where: std.ArrayList(struct { at: usize, type: TypeId }) = .empty,
    types: std.ArrayList(FType) = .empty,
    arena: ?std.heap.ArenaAllocator = null,
    done: ?kept_.Take = null,
    /// The object being written, and where its values start.
    obj: u32 = 0,
    base: usize = 0,

    fn deinit(p: *Put) void {
        p.out.buf.deinit(p.al);
        p.where.deinit(p.al);
        if (p.arena) |*a| a.deinit();
    }

    /// `b` belongs in the value of type `in` starting at `at` of what is
    /// written.
    fn entry(p: *Put, seen: serial.Seen, at: usize, in: TypeId, kind: kept_.Kind, name: []const u8, b: *const kept_.Blob) Allocator.Error!void {
        try p.out.int(u32, p.obj);
        try p.out.int(u32, @intCast(at));
        try p.where.append(p.al, .{ .at = p.out.buf.items.len, .type = in });
        try p.out.int(u32, 0);
        try p.rest(seen, kind, name, b);
        p.n += 1;
    }

    fn rest(p: *Put, seen: serial.Seen, kind: kept_.Kind, name: []const u8, b: *const kept_.Blob) Allocator.Error!void {
        try p.out.int(u8, @backingInt(kind));
        try p.out.str(name);
        try p.out.int(u32, try p.typeOf(b.type));
        const from = p.out.buf.items.len + 4;
        try p.out.str(b.bytes);
        for (b.refs) |x| {
            const n = try refNumber(seen, x.slot.get(), x.listed);
            std.mem.writeInt(u32, p.out.buf.items[from + x.at ..][0..4], n, .little);
        }
        try p.out.int(u32, @intCast(b.inner.len));
        for (b.inner) |*i| {
            try p.out.int(u32, i.at);
            try p.out.int(u32, try p.typeOf(i.in));
            try p.rest(seen, i.kind, i.name, &i.blob);
        }
    }

    fn typeOf(p: *Put, t: u32) Allocator.Error!u32 {
        if (p.arena == null) p.arena = .init(p.al);
        const a = p.arena.?.allocator();
        if (p.done == null) p.done = .{ .to = &p.types, .al = a, .scratch = a };
        p.done.?.al = a;
        p.done.?.scratch = a;
        return p.done.?.take(p.kept.types.items, t);
    }

    fn finish(p: *Put, head: *Out, at: *const std.AutoHashMapUnmanaged(TypeId, u32)) Allocator.Error!void {
        for (p.where.items) |x| std.mem.writeInt(u32, p.out.buf.items[x.at..][0..4], at.get(x.type).?, .little);
        try head.int(u32, @intCast(p.types.items.len));
        for (p.types.items) |*t| try writeFileType(head, t);
        try head.int(u32, p.n);
        try head.raw(p.out.buf.items);
    }
};

/// A reference as files have it: 0 none, then this file's objects (plus
/// one); with the top bit, an object saved in another file of the set, by
/// number. `listed`: none if its object has no number in the set.
fn refNumber(seen: serial.Seen, to_: ?Obj, listed: bool) Allocator.Error!u32 {
    const to = to_ orelse return 0;
    if (listed) if (seen.outside) |os| if (!os.at.contains(to)) return 0;
    return if (seen.elsewhere(to)) |n| outside_bit | n else try seen.get(to) + 1;
}

/// What `n`'s value of type `t` at `ptr` holds, but for its references.
fn hashValue(r: *const Registry, al: Allocator, t: TypeId, ptr: *anyopaque) Allocator.Error!u64 {
    var o: Out = .{ .al = al };
    defer o.buf.deinit(al);
    var order: std.ArrayList(Obj) = .empty;
    var index: std.AutoHashMapUnmanaged(Obj, u32) = .empty;
    writeValue(r, &o, .{ .al = al, .order = &order, .index = &index, .blank = true }, t, ptr, null) catch return error.OutOfMemory;
    return std.hash.Wyhash.hash(0, o.buf.items);
}

/// What list item `ptr` of type `t` is known by: its `id` field, if it
/// has one and it is set, else all it holds.
fn keyOf(r: *const Registry, al: Allocator, t: TypeId, ptr: *anyopaque) Allocator.Error!kept_.Key {
    const inf = r.get(t).?;
    if (inf.type == .@"struct" and !inf.type.@"struct".list and inf.type.@"struct".layout != .@"packed") for (inf.type.@"struct".fields) |f| {
        if (!std.mem.eql(u8, f.name, "id")) continue;
        const fi = r.get(f.type).?;
        if (fi.type != .int and fi.type != .@"enum") break;
        const b = @as([*]const u8, @ptrCast(ptr))[f.offset..][0..fi.size];
        if (std.mem.allEqual(u8, b, 0)) break;
        return .{ .hash = std.hash.Wyhash.hash(0, b), .id = true };
    };
    return .{ .hash = try hashValue(r, al, t, ptr) };
}

fn keysOf(r: *const Registry, al: Allocator, t: TypeId, sl: []u8, size: usize) Allocator.Error![]kept_.Key {
    const out = try al.alloc(kept_.Key, sl.len);
    errdefer al.free(out);
    for (out, 0..) |*k, i| k.* = try keyOf(r, al, t, @ptrCast(sl.ptr + i * size));
    return out;
}

/// A descriptor as read, written again (`writeDescriptor`'s form).
fn writeFileType(o: *Out, t: *const FType) Allocator.Error!void {
    const plus = struct {
        fn f(x: ?u32) u32 {
            return if (x) |v| v + 1 else 0;
        }
    }.f;
    try o.int(u8, @backingInt(t.kind));
    try o.str(t.name);
    try o.int(u8, @intFromBool(t.writable));
    try o.int(u64, t.hash);
    try o.int(u32, plus(t.codec));
    switch (t.kind) {
        .int => {
            try o.int(u8, @intFromBool(t.signed));
            try o.int(u16, t.bits);
        },
        .float => try o.int(u16, t.bits),
        .@"enum" => {
            try o.int(u32, t.tag.?);
            try o.int(u32, @intCast(t.names.len));
            for (t.names, t.values) |n, v| {
                try o.str(n);
                try o.int(i64, v);
            }
        },
        .@"struct" => {
            try o.int(u8, @intFromBool(t.list));
            try o.int(u32, @intCast(t.fields.len));
            for (t.fields) |f| {
                try o.str(f.name);
                try o.int(u32, f.type);
                try o.str(f.was);
            }
        },
        .@"union" => {
            try o.int(u32, plus(t.tag));
            try o.int(u32, @intCast(t.fields.len));
            for (t.fields) |f| {
                try o.str(f.name);
                try o.int(u32, f.type);
            }
        },
        .optional, .ref => try o.int(u32, t.child.?),
        .array => {
            try o.int(u32, t.child.?);
            try o.int(u32, t.len);
        },
        .pointer => {
            try o.int(u8, @backingInt(t.size));
            try o.int(u32, plus(t.child));
        },
        .class => {
            try o.int(u32, 0);
            try o.int(u32, no_part);
        },
        // The rest are never written, so void here (`kept.Take`).
        else => {},
    }
}

/// Type descriptors several files share (an archive's entries: each
/// entry then holds only its values, `serial.WriteOptions.types`). Grows
/// as files are written; written once, after them (`write`).
pub const TypeTable = struct {
    list: std.ArrayList(TypeId) = .empty,
    at: std.AutoHashMapUnmanaged(TypeId, u32) = .empty,

    pub fn deinit(t: *TypeTable, al: Allocator) void {
        t.list.deinit(al);
        t.at.deinit(al);
    }

    fn writeInto(t: *const TypeTable, r: *const Registry, o: *Out) Allocator.Error!void {
        try o.int(u32, @intCast(t.list.items.len));
        var nb: [256]u8 = undefined;
        for (t.list.items) |x| try writeDescriptor(r, o, &t.at, x, &nb);
    }

    /// The table as a file of its own: `types_magic`, the version, the
    /// descriptors.
    pub fn write(t: *const TypeTable, r: *const Registry, al: Allocator, w: *std.Io.Writer) WriteError!void {
        var o: Out = .{ .al = al };
        defer o.buf.deinit(al);
        try o.raw(types_magic);
        try o.int(u16, version);
        try t.writeInto(r, &o);
        try w.writeAll(o.buf.items);
    }
};

pub const types_magic = "GOM\x00typ\x01";

/// A shared type table read (`readTypes`), for reading the files written
/// with it.
pub const Types = struct {
    arena: std.heap.ArenaAllocator,
    types: []FType,

    pub fn deinit(t: *Types) void {
        t.arena.deinit();
    }
};

/// A shared type table (`TypeTable.write`'s), read. Its strings point
/// into `bytes`, which must outlive it.
pub fn readTypes(al: Allocator, bytes: []const u8) ReadError!Types {
    if (bytes.len < types_magic.len or !std.mem.eql(u8, bytes[0..types_magic.len], types_magic)) return error.BadFile;
    var t: Types = .{ .arena = .init(al), .types = &.{} };
    errdefer t.arena.deinit();
    var in: In = .{ .b = bytes, .i = types_magic.len };
    if ((try in.int(u16)) > version) return error.BadFile;
    t.types = try readDescriptors(t.arena.allocator(), &in);
    return t;
}

/// Whether `types` has a class the registry lacks: reading a file written
/// with it adds to the registry.
pub fn hasNewClass(r: *const Registry, types: *const Types) bool {
    for (types.types) |t| if (t.kind == .class and serial.classOfName(r, t.name) == null) return true;
    return false;
}

fn plusOne(at: *const std.AutoHashMapUnmanaged(TypeId, u32), t: TypeId) u32 {
    return if (t == .none) 0 else at.get(t).? + 1;
}

fn writeDescriptor(r: *const Registry, o: *Out, at: *const std.AutoHashMapUnmanaged(TypeId, u32), t: TypeId, nb: *[256]u8) Allocator.Error!void {
    const inf = r.get(t).?;
    try o.int(u8, @backingInt(kindOf(inf.type)));
    try o.str(if (inf.type == .class) r.qualifiedName(t, nb) else inf.name);
    try o.int(u8, @intFromBool(serial.writable(r, t)));
    try o.int(u64, serial.shapeHash(r, t));
    try o.int(u32, if (inf.codec) |cd| at.get(cd.file).? + 1 else 0);
    switch (inf.type) {
        .int => |i| {
            try o.int(u8, @intFromBool(i.signedness == .signed));
            try o.int(u16, i.bits);
        },
        .float => |fl| try o.int(u16, fl.bits),
        .@"enum" => |e| {
            try o.int(u32, at.get(e.tag_type).?);
            try o.int(u32, @intCast(e.field_names.len));
            for (e.field_names, e.field_values) |n, v| {
                try o.str(n);
                try o.int(i64, v);
            }
        },
        .@"struct" => |st| {
            try o.int(u8, @intFromBool(st.list));
            var n: u32 = 0;
            for (st.fields) |f| {
                if (!f.notes.unsaved and serial.writable(r, f.type)) n += 1;
            }
            try o.int(u32, n);
            for (st.fields) |f| {
                if (f.notes.unsaved or !serial.writable(r, f.type)) continue;
                try o.str(f.name);
                try o.int(u32, at.get(f.type).?);
                try o.str(f.notes.was);
            }
        },
        .@"union" => |u| {
            try o.int(u32, plusOne(at, u.tag_type));
            try o.int(u32, @intCast(u.fields.len));
            for (u.fields) |f| {
                try o.str(f.name);
                try o.int(u32, at.get(f.type).?);
            }
        },
        .optional => |op| try o.int(u32, at.get(op.child).?),
        .array => |a| {
            try o.int(u32, at.get(a.child).?);
            try o.int(u32, a.len);
        },
        .pointer => |p| {
            try o.int(u8, @backingInt(p.size));
            try o.int(u32, plusOne(at, p.child));
        },
        .ref => |target| try o.int(u32, at.get(r.storedOf(target)).?),
        .@"fn" => |g| {
            try o.int(u32, @intCast(g.param_types.len));
            for (g.param_types) |p| try o.int(u32, at.get(p).?);
            try o.int(u32, at.get(g.return_type).?);
            try o.int(u8, @intFromBool(g.fallible));
        },
        .function => |g| try o.int(u32, at.get(g).?),
        // A class described by name alone (`serial.RefIds.shallow`):
        // no parent, its part `no_part`.
        .class => |c| if (at.get(c.part)) |pi| {
            try o.int(u32, plusOne(at, c.parent));
            try o.int(u32, pi);
        } else {
            try o.int(u32, 0);
            try o.int(u32, no_part);
        },
        else => {},
    }
}

/// `node`: what is kept of it, if anything is.
fn writeValue(r: *const Registry, o: *Out, seen: serial.Seen, t: TypeId, ptr: *anyopaque, node: ?*const kept_.Node) WriteError!void {
    const inf = r.get(t).?;
    const bytes: [*]u8 = @ptrCast(ptr);
    if (node) |n| if (n.whole) |*w| if (w.type == t and try hashValue(r, seen.al, t, ptr) == w.hash) {
        // As it was put here for what could not be read: that, with it.
        try seen.put.?.entry(seen, o.buf.items.len - seen.put.?.base, t, .whole, "", &w.blob);
        return writeValue(r, o, seen, t, ptr, null);
    };
    if (inf.codec) |cd| {
        var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        defer arena.deinit();
        const fi = r.get(cd.file).?;
        const tmp = (arena.allocator().rawAlloc(@max(1, fi.size), fi.alignment, @returnAddress()) orelse return error.OutOfMemory);
        try cd.to(arena.allocator(), ptr, @ptrCast(tmp));
        return writeValue(r, o, seen, cd.file, @ptrCast(tmp), node);
    }
    switch (inf.type) {
        .bool => try o.int(u8, @intFromBool(bytes[0] != 0)),
        .int => |i| if (inf.size <= 16) try o.low(bytes, inf.size, intBytes(i.bits)),
        .float => |fl| try o.low(bytes, if (fl.bits == 80) 10 else inf.size, floatBytes(fl.bits)),
        .@"enum" => |e| {
            const tag = r.get(e.tag_type).?;
            try o.low(bytes, tag.size, intBytes(tag.type.int.bits));
        },
        .@"struct" => |st| {
            if (st.list) {
                const items = for (st.fields) |f| {
                    if (std.mem.eql(u8, f.name, "items")) break f;
                } else unreachable;
                // Items that are no values (pointers into objects): none
                // written, as the type table describes the list.
                if (!serial.writable(r, items.type)) return;
                return writeValue(r, o, seen, items.type, @ptrCast(bytes + items.offset), node);
            }
            var arena: ?std.heap.ArenaAllocator = null;
            defer if (arena) |*x| x.deinit();
            const from: [*]u8 = if (st.saved) |sv| blk: {
                arena = .init(std.heap.page_allocator);
                const tmp = arena.?.allocator().rawAlloc(@max(1, inf.size), inf.alignment, @returnAddress()) orelse return error.OutOfMemory;
                sv(ptr, @ptrCast(tmp));
                break :blk tmp;
            } else bytes;
            if (node) |n| for (n.extra.items) |*x| try seen.put.?.entry(seen, o.buf.items.len - seen.put.?.base, t, x.kind, x.name, &x.blob);
            for (st.fields) |f| {
                if (f.notes.unsaved or !serial.writable(r, f.type)) continue;
                const kid = if (node) |n| n.kid(.{ .name = f.name }) else null;
                if (st.layout == .@"packed") try writePacked(r, o, seen, st, f, from, kid) else try writeValue(r, o, seen, f.type, @ptrCast(from + f.offset), kid);
            }
        },
        .array => |a| {
            const sz = r.get(a.child).?.size;
            for (0..a.len) |k| try writeValue(r, o, seen, a.child, @ptrCast(bytes + k * sz), if (node) |n| n.kid(.{ .index = @intCast(k) }) else null);
        },
        .pointer => |p| {
            // One value (a transform held out of line): written as itself.
            if (p.size == .one) {
                const one: *const *anyopaque = @ptrCast(@alignCast(ptr));
                return writeValue(r, o, seen, p.child, one.*, node);
            }
            const sl: *const []u8 = @ptrCast(@alignCast(ptr));
            const ci = r.get(p.child).?;
            try o.int(u32, @intCast(sl.len));
            if (ci.type == .int and ci.size == 1) return o.raw(sl.ptr[0..sl.len]);
            var nodes: []?*const kept_.Node = &.{};
            defer seen.al.free(nodes);
            if (node) |n| if (n.kids.items.len > 0) {
                nodes = try seen.al.alloc(?*const kept_.Node, sl.len);
                const now = try keysOf(r, seen.al, p.child, sl.*, ci.size);
                defer seen.al.free(now);
                kept_.matchItems(n.keys, now, n.kids.items, nodes);
            };
            for (0..sl.len) |k| try writeValue(r, o, seen, p.child, @ptrCast(sl.ptr + k * ci.size), if (nodes.len > 0) nodes[k] else null);
        },
        .optional => |op| if (op.get(ptr)) |pl| {
            try o.int(u8, 1);
            try writeValue(r, o, seen, op.child, pl, node);
        } else try o.int(u8, 0),
        .@"union" => |u| {
            const i = u.active(ptr);
            try o.int(u32, i);
            const fd = u.fields[i];
            if (serial.writable(r, fd.type)) try writeValue(r, o, seen, fd.type, u.payload(ptr), if (node) |n| n.kid(.{ .name = fd.name }) else null);
        },
        .ref => {
            const p: *const RefSlot = @ptrCast(@alignCast(ptr));
            if (seen.blank) return o.int(u32, 0);
            // By ID (`by_id`, then the ID): an object that outlives the file.
            if (seen.refs) |h| if (p.get()) |to| if (h.idOf(h.ctx, to)) |id| {
                try o.int(u32, by_id);
                return o.int(u128, id);
            };
            try o.int(u32, try refNumber(seen, p.get(), false));
        },
        else => {},
    }
}

/// (Apart from `writeValue`: a `Loose` is large, and that calls itself.)
noinline fn writePacked(r: *const Registry, o: *Out, seen: serial.Seen, st: model.Struct, f: model.Field, from: [*]const u8, node: ?*const kept_.Node) WriteError!void {
    var l: Registry.Loose = undefined;
    return writeValue(r, o, seen, f.type, l.take(r, st, f, from), node);
}

// ------------------------------------------------------------- reading

/// A reference's top bit: its target is saved in another file of the set
/// (`serial.Outside`), the rest its number there.
const outside_bit: u32 = 1 << 31;
/// A class's part in a file that describes it by name alone.
pub const no_part: u32 = std.math.maxInt(u32);
/// A reference written by ID (`serial.RefIds`): the ID follows, as u128.
const by_id: u32 = 0xFFFF_FFFF;

pub const ReadError = serial.ReadError || error{Truncated};

/// A field of a file's struct or union.
pub const FField = struct { name: []const u8, type: u32, was: []const u8 = "" };

/// A type as the file describes it.
pub const FType = struct {
    kind: Kind,
    name: []const u8,
    writable: bool,
    hash: u64,
    codec: ?u32 = null,
    signed: bool = false,
    bits: u16 = 0,
    tag: ?u32 = null,
    names: []const []const u8 = &.{},
    values: []const i64 = &.{},
    list: bool = false,
    fields: []const FField = &.{},
    child: ?u32 = null,
    len: u32 = 0,
    size: std.builtin.Type.Pointer.Size = .slice,
    parent: ?u32 = null,
    part: u32 = 0,
};

const In = struct {
    b: []const u8,
    i: usize = 0,

    fn take(x: *In, n: usize) ReadError![]const u8 {
        if (n > x.b.len - x.i) return error.Truncated;
        const s = x.b[x.i..][0..n];
        x.i += n;
        return s;
    }
    fn int(x: *In, comptime T: type) ReadError!T {
        const s = try x.take(@divExact(@typeInfo(T).int.bits, 8));
        return std.mem.readInt(T, s[0..comptime @divExact(@typeInfo(T).int.bits, 8)], .little);
    }
    fn str(x: *In) ReadError![]const u8 {
        return x.take(try x.int(u32));
    }
    /// `n` little-endian bytes as a number (sign-extended when signed).
    fn num(x: *In, n: usize, signed: bool) ReadError!i129 {
        const s = try x.take(n);
        if (n == 0) return 0;
        var raw: u128 = 0;
        var k: usize = n;
        while (k > 0) {
            k -= 1;
            raw = (raw << 8) | s[k];
        }
        const bits: u8 = @intCast(@min(n * 8, 128));
        if (signed and bits < 129 and (raw >> @intCast(bits - 1)) & 1 == 1) {
            return @as(i129, raw) - (@as(i129, 1) << @intCast(bits));
        }
        return raw;
    }
};

fn optIndex(v: u32) ?u32 {
    return if (v == 0) null else v - 1;
}

const Head = struct {
    types: []FType,
    classes: []u32,
    ids: []?u128,
    roots: []u32,
    /// Its objects' numbers in the set, if it says them.
    numbers: []const ?u32 = &.{},
    kept: Section = .{},
    /// A value file's value's type (`writeValueFile`).
    value: ?u32 = null,
    in: In,
};

fn readHead(a: Allocator, bytes: []const u8, shared: ?*const Types) ReadError!Head {
    if (!isBinary(bytes)) return error.BadFile;
    var in: In = .{ .b = bytes, .i = magic.len };
    const ver = try in.int(u16);
    if (ver > version) return error.BadFile;
    const flags: Flags = @bitCast(try in.int(u16));
    const types = if (flags.shared_types) (shared orelse return error.BadFile).types else try readDescriptors(a, &in);
    const nt = types.len;
    const no = try in.int(u32);
    if (no > bytes.len) return error.BadFile;
    const classes = try a.alloc(u32, no);
    const ids = try a.alloc(?u128, no);
    const numbers = try a.alloc(?u32, if (flags.numbers) no else 0);
    for (classes, ids, 0..) |*c, *id, k| {
        c.* = try in.int(u32);
        if (c.* >= nt or types[c.*].kind != .class or types[c.*].part == no_part) return error.BadFile;
        id.* = null;
        if (flags.ids) {
            if ((try in.int(u8)) != 0) id.* = try in.int(u128);
        }
        if (flags.numbers) numbers[k] = optIndex(try in.int(u32));
    }
    const nr = try in.int(u32);
    if (nr > bytes.len) return error.BadFile;
    const roots = try a.alloc(u32, nr);
    for (roots) |*x| {
        x.* = try in.int(u32);
        if (x.* >= no) return error.BadFile;
    }
    var value: ?u32 = null;
    if (flags.value) {
        value = try in.int(u32);
        if (value.? >= nt) return error.BadFile;
    }
    const kept: Section = if (flags.kept) try readSection(a, &in, nt) else .{};
    return .{ .types = types, .classes = classes, .ids = ids, .roots = roots, .numbers = numbers, .kept = kept, .value = value, .in = in };
}

/// What was kept, in a file.
const Section = struct {
    types: []const FType = &.{},
    entries: []const FEntry = &.{},

    /// Object `obj`'s entries (they are in the objects' order).
    fn of(s: Section, obj: u32) []const FEntry {
        const E = struct {
            fn before(o: u32, e: FEntry) std.math.Order {
                return std.math.order(o, e.obj);
            }
        };
        const lo, const hi = std.sort.equalRange(FEntry, s.entries, obj, E.before);
        return s.entries[lo..hi];
    }
};

const FEntry = struct {
    obj: u32 = 0,
    at: u32,
    in: u32,
    kind: kept_.Kind,
    name: []const u8,
    /// In the section's own types, as those of `inner` are.
    type: u32,
    bytes: []const u8,
    inner: []const FEntry,
};

fn readSection(a: Allocator, in: *In, types: usize) ReadError!Section {
    const own = try readDescriptors(a, in);
    const n = try in.int(u32);
    if (n > in.b.len) return error.BadFile;
    const out = try a.alloc(FEntry, n);
    var last: u32 = 0;
    for (out) |*e| {
        const obj = try in.int(u32);
        if (obj < last) return error.BadFile;
        last = obj;
        e.* = try readEntry(a, in, types, own.len, 0);
        e.obj = obj;
    }
    return .{ .types = own, .entries = out };
}

fn readEntry(a: Allocator, in: *In, types: usize, own: usize, depth: u32) ReadError!FEntry {
    if (depth > 64) return error.BadFile;
    var e: FEntry = .{ .at = try in.int(u32), .in = try in.int(u32), .kind = @fromBackingInt(@intCast(try in.int(u8))), .name = try in.str(), .type = try in.int(u32), .bytes = try in.str(), .inner = &.{} };
    if (e.in >= types or e.type >= own) return error.BadFile;
    const n = try in.int(u32);
    if (n > in.b.len) return error.BadFile;
    const inner = try a.alloc(FEntry, n);
    for (inner) |*x| x.* = try readEntry(a, in, own, own, depth + 1);
    e.inner = inner;
    return e;
}

/// A type table's descriptors.
fn readDescriptors(a: Allocator, in_: *In) ReadError![]FType {
    var in = in_;
    const bytes = in.b;
    const nt = try in.int(u32);
    if (nt > bytes.len) return error.BadFile;
    const types = try a.alloc(FType, nt);
    for (types) |*t| {
        const kind: Kind = @fromBackingInt(@intCast(try in.int(u8)));
        t.* = .{ .kind = kind, .name = try in.str(), .writable = (try in.int(u8)) != 0, .hash = try in.int(u64) };
        t.codec = optIndex(try in.int(u32));
        switch (kind) {
            .int => {
                t.signed = (try in.int(u8)) != 0;
                t.bits = try in.int(u16);
            },
            .float => t.bits = try in.int(u16),
            .@"enum" => {
                t.tag = try in.int(u32);
                const n = try in.int(u32);
                if (n > bytes.len) return error.BadFile;
                const names = try a.alloc([]const u8, n);
                const values = try a.alloc(i64, n);
                for (names, values) |*nm, *v| {
                    nm.* = try in.str();
                    v.* = try in.int(i64);
                }
                t.names = names;
                t.values = values;
            },
            .@"struct" => {
                t.list = (try in.int(u8)) != 0;
                const n = try in.int(u32);
                if (n > bytes.len) return error.BadFile;
                const fs = try a.alloc(FField, n);
                for (fs) |*f| f.* = .{ .name = try in.str(), .type = try in.int(u32), .was = try in.str() };
                t.fields = fs;
            },
            .@"union" => {
                t.tag = optIndex(try in.int(u32));
                const n = try in.int(u32);
                if (n > bytes.len) return error.BadFile;
                const fs = try a.alloc(FField, n);
                for (fs) |*f| f.* = .{ .name = try in.str(), .type = try in.int(u32) };
                t.fields = fs;
            },
            .optional => t.child = try in.int(u32),
            .array => {
                t.child = try in.int(u32);
                t.len = try in.int(u32);
            },
            .pointer => {
                const sz = try in.int(u8);
                if (sz > 3) return error.BadFile;
                t.size = @fromBackingInt(@intCast(sz));
                t.child = optIndex(try in.int(u32));
            },
            .ref => t.child = try in.int(u32),
            .class => {
                t.parent = optIndex(try in.int(u32));
                t.part = try in.int(u32);
            },
            // A function's type (never a value in files): its parameters
            // as nameless fields, its result as the child.
            .@"fn" => {
                const n = try in.int(u32);
                if (n > bytes.len) return error.BadFile;
                const fs = try a.alloc(FField, n);
                for (fs) |*f| f.* = .{ .name = "", .type = try in.int(u32) };
                t.fields = fs;
                t.child = try in.int(u32);
                t.list = (try in.int(u8)) != 0;
            },
            .function => t.child = try in.int(u32),
            .void, .bool, .namespace, .interface, .@"opaque" => {},
            _ => return error.BadFile,
        }
    }
    // Every index in range.
    for (types) |t| {
        inline for (.{ "codec", "tag", "child", "parent" }) |f| if (@field(t, f)) |x| if (x >= nt) return error.BadFile;
        if (t.kind == .class and t.part >= nt and t.part != no_part) return error.BadFile;
        for (t.fields) |f| if (f.type >= nt) return error.BadFile;
    }
    return types;
}

/// A class's chain in the file: root class first.
fn fileChain(types: []const FType, t: u32, buf: *[32]u32) ReadError![]u32 {
    var n: usize = 0;
    var x: ?u32 = t;
    while (x) |c| : (x = types[c].parent) {
        if (n == buf.len) return error.BadFile;
        if (types[c].kind != .class) return error.BadFile;
        buf[n] = c;
        n += 1;
    }
    std.mem.reverse(u32, buf[0..n]);
    return buf[0..n];
}

/// Reads a tree written by `write`. Objects are made by `al`; the
/// memory their slices (strings, lists) need comes from `data`, which the
/// caller keeps as long as the objects (an arena, say).
pub fn read(r: *Registry, al: Allocator, data: Allocator, bytes: []const u8) ReadError!serial.Tree {
    return readWith(r, al, data, bytes, .{});
}

/// `read`, with options (the identity layer's IDs).
pub fn readWith(r: *Registry, al: Allocator, data: Allocator, bytes: []const u8, opts: serial.ReadOptions) ReadError!serial.Tree {
    return readTree(r, al, data, bytes, opts, null);
}

/// Reads a file `writeValueFile` wrote into `ptr`, a value of type `t`
/// (field by field by name, as objects' parts are), returning the objects
/// it made (`al`'s; the value's slices are `data`'s). With `opts.refs`,
/// references written by ID are found by it; without, they are none.
pub fn readValueFile(r: *Registry, al: Allocator, data: Allocator, bytes: []const u8, t: TypeId, ptr: *anyopaque, opts: serial.ReadOptions) ReadError!serial.Tree {
    return readTree(r, al, data, bytes, opts, .{ .t = t, .ptr = ptr });
}

/// `readValueFile` of a value of Zig type `T` (registered: `Registry.zigType`).
/// The objects it makes stay (`al`'s: an arena suits).
pub fn decodeValue(comptime T: type, r: *Registry, al: Allocator, data: Allocator, bytes: []const u8, opts: serial.ReadOptions) ReadError!T {
    const t = r.idOf(T) orelse return error.UnknownClass;
    var v: T = undefined;
    const tree = try readValueFile(r, al, data, bytes, t, @ptrCast(&v), opts);
    al.free(tree.objects);
    al.free(tree.roots);
    return v;
}

fn readTree(r: *Registry, al: Allocator, data: Allocator, bytes: []const u8, opts: serial.ReadOptions, value: ?Value) ReadError!serial.Tree {
    var arena: std.heap.ArenaAllocator = .init(al);
    defer arena.deinit();
    const sa = arena.allocator();
    var h = try readHead(sa, bytes, opts.types);
    const out = try al.alloc(Obj, h.classes.len);
    var made: usize = 0;
    errdefer {
        // (What they hold is `data`'s.)
        for (out[0..made]) |o| r.free(al, o);
        al.free(out);
    }
    // The classes the reader lacks, each once.
    var lacked: std.AutoArrayHashMapUnmanaged(u32, void) = .empty;
    for (h.classes) |c| if (serial.classOfName(r, h.types[c].name) == null) try lacked.put(sa, c, {});
    const defined: []const TypeId = if (lacked.count() == 0) &.{} else blk: {
        const def: Define = try .init(r, sa, h.types, opts.kept != null);
        break :blk try def.classes(opts.types_al orelse al, lacked.keys());
    };
    for (h.classes, h.ids, 0..) |c, id, k| {
        const t = if (lacked.getIndex(c)) |i| defined[i] else serial.classOfName(r, h.types[c].name).?;
        out[made] = try r.create(al, t);
        made += 1;
        if (opts.identity) |ids| if (id) |v| try ids.assign(al, out[made - 1], @fromBackingInt(@intCast(v)));
        if (h.numbers.len > 0) if (opts.later) |l| {
            l.numbered = true;
            if (h.numbers[k]) |n| try l.objects.put(opts.later_al orelse al, n, out[made - 1]);
        };
    }
    var ctx: Ctx = .{ .r = r, .data = data, .scratch = sa, .types = h.types, .objects = out, .in = &h.in, .later = opts.later, .later_al = opts.later_al orelse al, .refs = opts.refs, .kept_types = h.kept.types };
    var keep: Keep = undefined;
    if (opts.kept) |k| {
        const ka = opts.kept_al orelse data;
        keep = .{ .store = k, .al = ka, .take = .{ .to = &k.types, .al = ka, .scratch = sa } };
        ctx.keep = &keep;
    }
    for (h.classes, out, 0..) |c, obj, oi| {
        ctx.base = h.in.i;
        ctx.entries = h.kept.of(@intCast(oi));
        var top: kept_.Path = .{ .obj = obj };
        ctx.at = &top;
        var fb: [32]u32 = undefined;
        var cb: [32]TypeId = undefined;
        const own = r.chain(obj.type, &cb);
        for (try fileChain(h.types, c, &fb)) |fc| {
            const fpart = h.types[fc].part;
            const lv = for (own) |x| {
                if (serial.classOfName(r, h.types[fc].name) == x) break x;
            } else null;
            if (lv) |x| {
                const cl = r.get(x).?.type.class;
                const p = obj.bytes();
                // From real values: a part's fields may default to
                // `undefined` (data set after `create`).
                initPart(r, cl, p + cl.part_offset);
                try ctx.readAt(.{ .index = @backingInt(x) }, fpart, cl.part, @ptrCast(p + cl.part_offset));
            } else if (ctx.keep == null) {
                try ctx.skip(fpart);
            } else try ctx.keepExtra(.level, h.types[fc].name, try ctx.blob(fpart));
        }
        // Levels another reader had no class for.
        for (ctx.entries) |*e| {
            if (e.kind != .level) continue;
            const lv = for (own) |x| {
                if (serial.classOfName(r, e.name) == x) break x;
            } else null;
            if (lv) |x| {
                const cl = r.get(x).?.type.class;
                const p = obj.bytes() + cl.part_offset;
                initPart(r, cl, p);
                try ctx.readEntryAt(e, .{ .index = @backingInt(x) }, cl.part, @ptrCast(p));
            } else if (ctx.keep != null) try ctx.keepExtra(.level, e.name, try ctx.blobOf(e));
        }
    }
    ctx.keep = null;
    ctx.at = null;
    ctx.entries = &.{};
    if (value) |v| {
        const vf = h.value orelse return error.BadFile;
        initValue(r, v.t, v.ptr);
        try ctx.readValue(vf, v.t, v.ptr);
    } else if (h.value != null) return error.BadFile;
    const roots = try al.alloc(Obj, h.roots.len);
    for (h.roots, roots) |x, *o| o.* = out[x];
    return .{ .objects = out, .roots = roots };
}

/// Types a file's table names that the reader lacks, defined from the
/// table at run time (Mnemopyx, 2026-12-20: the type schema a file carries
/// lets a newer type work in an older Graven; every composite type is
/// unknown but to its build routine). Each is written as a `TypeDef`: a
/// class extends the nearest class the reader has, its part laid out from
/// the file's fields; read and written back as itself. None where the table
/// cannot say enough (an untagged union, a pointer of unknown length, an
/// opaque type).
const Define = struct {
    r: *Registry,
    /// For the definitions, which `Registry.define` copies.
    sa: Allocator,
    types: []const FType,
    /// The reader's own type of that name, for each of the file's.
    known: []const TypeId,
    /// Whether the table says enough of each.
    said: []bool,
    defs: []?*TypeDef,
    /// A field whose type cannot be defined is left out of its struct,
    /// not refused: what is read of it is kept (`serial.ReadOptions.kept`).
    partly: bool,

    fn init(r: *Registry, sa: Allocator, types: []const FType, partly: bool) Allocator.Error!Define {
        const known = try sa.alloc(TypeId, types.len);
        for (types, known) |ft, *k| k.* = (switch (ft.kind) {
            .class => serial.classOfName(r, ft.name),
            .@"struct", .@"enum" => serial.byQualifiedName(r, ft.name),
            else => null,
        }) orelse .none;
        const d: Define = .{ .r = r, .sa = sa, .types = types, .known = known, .said = try sa.alloc(bool, types.len), .defs = try sa.alloc(?*TypeDef, types.len), .partly = partly };
        @memset(d.said, true);
        @memset(d.defs, null);
        // (Types may name each other in a circle: until nothing changes.)
        var again = true;
        while (again) {
            again = false;
            for (d.said, 0..) |*s, f| if (s.* and !d.says(f)) {
                s.* = false;
                again = true;
            };
        }
        return d;
    }

    fn says(d: *const Define, f: usize) bool {
        const ft = &d.types[f];
        if (d.known[f] != .none) return true;
        if (ft.codec) |cd| return d.said[cd];
        return switch (ft.kind) {
            .void, .bool, .int, .float => true,
            .@"enum" => d.saysAll(ft.tag),
            .@"struct" => (d.partly and !ft.list) or d.saysFields(ft.fields),
            // Tagged only: an untagged one's active field is unknown.
            .@"union" => d.saysAll(ft.tag) and d.saysFields(ft.fields),
            .optional, .array, .ref => d.saysAll(ft.child),
            .pointer => (ft.size == .slice or ft.size == .one) and d.saysAll(ft.child),
            .class => blk: {
                if (ft.part == no_part) break :blk false;
                if (ft.parent) |p| if (!d.said[p]) break :blk false;
                const part = &d.types[ft.part];
                break :blk part.kind == .@"struct" and part.codec == null and (d.partly or d.saysFields(part.fields));
            },
            else => false,
        };
    }

    fn saysAll(d: *const Define, f: ?u32) bool {
        return d.said[f orelse return false];
    }

    fn saysFields(d: *const Define, fs: []const FField) bool {
        for (fs) |x| if (!d.said[x.type]) return false;
        return true;
    }

    /// The classes in `wanted`, defined together, for each its ID.
    fn classes(d: *const Define, al: Allocator, wanted: []const u32) ReadError![]const TypeId {
        const defs = try d.sa.alloc(*const TypeDef, wanted.len);
        for (wanted, defs) |f, *o| {
            if (!d.said[f]) return error.UnknownClass;
            o.* = (try d.use(f)).def;
        }
        const out = try d.sa.alloc(TypeId, wanted.len);
        d.r.defineAll(al, defs, out) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.BadFile,
        };
        return out;
    }

    /// File type `f`, named in a definition.
    fn use(d: *const Define, f: u32) ReadError!TypeDef.Use {
        if (d.known[f] != .none) return .{ .id = d.known[f] };
        const ft = &d.types[f];
        // One with a form of its own in files: that form.
        if (ft.codec) |cd| return d.use(cd);
        if (d.defs[f]) |def| return .{ .def = def };
        const def = try d.sa.create(TypeDef);
        d.defs[f] = def;
        def.* = .{ .name = ft.name, .kind = .void };
        def.kind = switch (ft.kind) {
            .void => .void,
            .bool => .bool,
            .int => .{ .int = .{ .signedness = if (ft.signed) .signed else .unsigned, .bits = ft.bits } },
            .float => .{ .float = .{ .bits = ft.bits } },
            .@"enum" => .{ .@"enum" = .{ .tag_type = try d.use(ft.tag.?), .field_names = ft.names, .field_values = ft.values } },
            .@"struct" => .{ .@"struct" = .{ .fields = try d.fields(ft.fields), .list = ft.list } },
            .@"union" => .{ .@"union" = .{ .tag_type = .{ .type = try d.use(ft.tag.?) }, .fields = try d.fields(ft.fields) } },
            .optional => .{ .optional = .{ .child = try d.use(ft.child.?) } },
            .array => .{ .array = .{ .child = try d.use(ft.child.?), .len = ft.len } },
            .pointer => .{ .pointer = .{ .child = try d.use(ft.child.?), .size = ft.size } },
            .ref => .{ .ref = try d.use(ft.child.?) },
            .class => blk: {
                // Its name in its scope: namespaces for the scopes the
                // reader lacks.
                var it = std.mem.splitScalar(u8, ft.name, '.');
                def.name = it.next().?;
                while (it.next()) |next| {
                    def.scope = try d.scopeOf(def.scope, def.name);
                    def.name = next;
                }
                break :blk .{ .class = .{ .parent = if (ft.parent) |p| try d.use(p) else .none, .fields = try d.fields(d.types[ft.part].fields) } };
            },
            else => unreachable,
        };
        return .{ .def = def };
    }

    fn scopeOf(d: *const Define, in: TypeDef.Use, name: []const u8) ReadError!TypeDef.Use {
        if (in != .def) if (d.r.lookup(if (in == .id) in.id else .none, name)) |t| return .{ .id = t };
        const ns = try d.sa.create(TypeDef);
        ns.* = .{ .name = name, .scope = in, .kind = .namespace };
        return .{ .def = ns };
    }

    /// In the file's order, those whose types can be defined.
    fn fields(d: *const Define, from: []const FField) ReadError![]const TypeDef.Field {
        var out: std.ArrayList(TypeDef.Field) = try .initCapacity(d.sa, from.len);
        for (from) |ff| {
            if (d.said[ff.type]) out.appendAssumeCapacity(.{ .name = ff.name, .type = try d.use(ff.type) });
        }
        return out.items;
    }
};

/// Where what the reader does not know goes.
const Keep = struct {
    store: *Kept,
    al: Allocator,
    take: kept_.Take,
};

const Ctx = struct {
    r: *Registry,
    data: Allocator,
    scratch: Allocator,
    types: []const FType,
    objects: []Obj,
    in: *In,
    later: ?*serial.Later = null,
    later_al: ?Allocator = null,
    refs: ?*const serial.RefIds = null,
    /// Null: what the reader does not know is passed over.
    keep: ?*Keep = null,
    /// The value being read, from its object.
    at: ?*kept_.Path = null,
    /// What an older program kept, for the object being read (its values
    /// start at `base`), and its types.
    entries: []const FEntry = &.{},
    base: usize = 0,
    kept_types: []const FType = &.{},
    /// What is passed over is being kept (`blob`).
    passed: ?*Passed = null,

    /// The references in it, and what an older program kept inside it.
    const Passed = struct { refs: std.ArrayList(kept_.Blob.Ref) = .empty, entries: std.ArrayList(*const FEntry) = .empty };

    /// `readValue` one step on.
    fn readAt(c: *Ctx, step: kept_.Step, f: u32, t: TypeId, ptr: *anyopaque) ReadError!void {
        var p: kept_.Path = .{ .up = c.at, .step = step };
        c.at = &p;
        defer c.at = p.up;
        return c.readValue(f, t, ptr);
    }

    /// A value an older program kept, read as if it were there: into
    /// `ptr`, `step` on from here (null: here).
    fn readEntryAt(c: *Ctx, e: *const FEntry, step: ?kept_.Step, t: TypeId, ptr: *anyopaque) ReadError!void {
        var in: In = .{ .b = e.bytes };
        var sub = c.*;
        sub.within(e, &in);
        if (step) |s| return sub.readAt(s, e.type, t, ptr);
        return sub.readValue(e.type, t, ptr);
    }

    fn within(c: *Ctx, e: *const FEntry, in: *In) void {
        c.types = c.kept_types;
        c.in = in;
        c.entries = e.inner;
        c.base = 0;
        c.passed = null;
    }

    /// Those of the entries for the value of file type `f` starting at
    /// `at`, from `i` on: the next.
    fn next(c: *const Ctx, i: *usize, start: usize, f: u32, kind: kept_.Kind) ?*const FEntry {
        const at = start - c.base;
        if (i.* == 0) i.* = std.sort.lowerBound(FEntry, c.entries, at, struct {
            fn before(x: usize, e: FEntry) std.math.Order {
                return std.math.order(x, e.at);
            }
        }.before);
        while (i.* < c.entries.len and c.entries[i.*].at == at) {
            const e = &c.entries[i.*];
            i.* += 1;
            if (e.in == f and e.kind == kind) return e;
        }
        return null;
    }

    /// The value of file type `f` here, passed over and kept: its bytes,
    /// what they are, and its references.
    fn blob(c: *Ctx, f: u32) ReadError!kept_.Blob {
        const k = c.keep.?;
        const start = c.in.i;
        var passed: Passed = .{};
        const was = c.passed;
        c.passed = &passed;
        defer c.passed = was;
        try c.skip(f);
        const b = try k.al.dupe(u8, c.in.b[start..c.in.i]);
        const own = try k.al.alloc(kept_.Blob.Ref, passed.refs.items.len);
        for (passed.refs.items, own) |x, *o| {
            const at = x.at - start;
            const v = std.mem.readInt(u32, b[at..][0..4], .little);
            @memset(b[at..][0..4], 0);
            o.* = .{ .at = @intCast(at) };
            try c.setRef(&o.slot, v);
        }
        const inner = try k.al.alloc(kept_.Inner, passed.entries.items.len);
        for (passed.entries.items, inner) |e, *o| o.* = .{ .at = @intCast(e.at - (start - c.base)), .in = try k.take.take(c.types, e.in), .kind = e.kind, .name = try k.al.dupe(u8, e.name), .blob = try c.blobOf(e) };
        return .{ .type = try k.take.take(c.types, f), .bytes = b, .refs = own, .inner = inner };
    }

    /// The same for one an older program kept.
    fn blobOf(c: *Ctx, e: *const FEntry) ReadError!kept_.Blob {
        var in: In = .{ .b = e.bytes };
        var sub = c.*;
        sub.within(e, &in);
        return sub.blob(e.type);
    }

    fn keepExtra(c: *Ctx, kind: kept_.Kind, name: []const u8, b: kept_.Blob) Allocator.Error!void {
        const k = c.keep.?;
        const n = try k.store.at(k.al, c.at.?);
        try n.extra.append(k.al, .{ .kind = kind, .name = try k.al.dupe(u8, name), .blob = b });
    }

    /// A value the reader's `t` at `ptr` cannot take: kept, to be written
    /// back while what is there stays as it is.
    fn unknown(c: *Ctx, f: u32, t: TypeId, ptr: *anyopaque) ReadError!void {
        const k = c.keep orelse return c.skip(f);
        const b = try c.blob(f);
        const n = try k.store.at(k.al, c.at.?);
        n.whole = .{ .blob = b, .type = t, .hash = try hashValue(c.r, c.scratch, t, ptr) };
    }

    /// A reference as a file has it, set (or put with those to set later).
    fn setRef(c: *Ctx, p: *RefSlot, x: u32) ReadError!void {
        p.set(null);
        if (x == 0 or x == by_id) return;
        if (x & outside_bit != 0) {
            // In another file of the set: set once all are read.
            const l = c.later orelse return error.BadFile;
            return l.list.append(c.later_al.?, .{ .slot = p, .n = x & ~outside_bit });
        }
        if (x - 1 >= c.objects.len) return error.BadFile;
        p.set(c.objects[x - 1]);
    }

    fn ft(c: *const Ctx, i: u32) *const FType {
        return &c.types[i];
    }

    /// Passes over a value of file type `f`.
    fn skip(c: *Ctx, f: u32) ReadError!void {
        const t = c.ft(f);
        if (c.passed) |p| for (c.entries) |*e| {
            if (e.at == c.in.i - c.base and e.in == f and e.kind != .level) try p.entries.append(c.scratch, e);
        };
        if (t.codec) |cd| return c.skip(cd);
        switch (t.kind) {
            .bool => _ = try c.in.take(1),
            .int => _ = try c.in.take(intBytes(t.bits)),
            .float => _ = try c.in.take(floatBytes(t.bits)),
            .@"enum" => _ = try c.in.take(intBytes(c.ft(t.tag.?).bits)),
            .@"struct" => {
                if (t.list) return if (listItems(c.types, t)) |it| c.skip(it);
                for (t.fields) |fd| try c.skip(fd.type);
            },
            .array => for (0..t.len) |_| try c.skip(t.child.?),
            .pointer => {
                if (!t.writable) return;
                if (t.size == .one) return c.skip(t.child.?);
                const n = try c.in.int(u32);
                const ch = c.ft(t.child.?);
                if (ch.kind == .int and ch.bits == 8) {
                    _ = try c.in.take(n);
                } else for (0..n) |_| try c.skip(t.child.?);
            },
            .optional => if ((try c.in.int(u8)) != 0) try c.skip(t.child.?),
            .@"union" => {
                const i = try c.in.int(u32);
                if (i >= t.fields.len) return error.BadFile;
                if (c.ft(t.fields[i].type).writable) try c.skip(t.fields[i].type);
            },
            .ref => {
                const at = c.in.i;
                if (try c.in.int(u32) == by_id) {
                    _ = try c.in.int(u128);
                } else if (c.passed) |p| try p.refs.append(c.scratch, .{ .at = @intCast(at) });
            },
            else => {},
        }
    }

    /// Field `of` of the packed struct at `bytes`, from a value of file
    /// type `f`, or from what was kept of it.
    noinline fn readPacked(c: *Ctx, st: model.Struct, of: model.Field, bytes: [*]u8, f: u32, e: ?*const FEntry) ReadError!void {
        var l: Registry.Loose = undefined;
        const p = l.take(c.r, st, of, bytes);
        const step: kept_.Step = .{ .name = of.name };
        if (e) |x| try c.readEntryAt(x, step, of.type, p) else try c.readAt(step, f, of.type, p);
        l.put(c.r, st, of, bytes);
    }

    /// Reads a value of file type `f` into `ptr`, a value of the reader's
    /// type `t` (already holding its defaults).
    fn readValue(c: *Ctx, f: u32, t: TypeId, ptr: *anyopaque) ReadError!void {
        const r = c.r;
        const inf = r.get(t).?;
        const ftype = c.ft(f);
        if (c.entries.len > 0) {
            // What an older program could not read is in its place.
            var i: usize = 0;
            if (c.next(&i, c.in.i, f, .whole)) |e| {
                const was = c.passed;
                c.passed = null;
                try c.skip(f);
                c.passed = was;
                return c.readEntryAt(e, null, t, ptr);
            }
        }
        // Forms of their own: read the file's form into the reader's.
        if (inf.codec) |cd| {
            // A bare number where the type was a plain float before.
            if (cd.from_number) |num| if (ftype.kind == .float and ftype.codec == null) {
                const s = try c.in.take(floatBytes(ftype.bits));
                const v: f64 = switch (ftype.bits) {
                    64 => @bitCast(std.mem.readInt(u64, s[0..8], .little)),
                    32 => @as(f32, @bitCast(std.mem.readInt(u32, s[0..4], .little))),
                    else => return,
                };
                num(v, ptr);
                return;
            };
            const fi = r.get(cd.file).?;
            const tmp = (c.data.rawAlloc(@max(1, fi.size), fi.alignment, @returnAddress()) orelse return error.OutOfMemory);
            initValue(r, cd.file, @ptrCast(tmp));
            try c.readValue(ftype.codec orelse f, cd.file, @ptrCast(tmp));
            cd.from(c.data, @ptrCast(tmp), ptr) catch |e| return if (e == error.OutOfMemory) error.OutOfMemory else error.BadFile;
            return;
        }
        if (ftype.codec) |fc| return c.readValue(fc, t, ptr);
        const bytes: [*]u8 = @ptrCast(ptr);
        // A value no longer optional: the payload when there is one.
        if (ftype.kind == .optional and inf.type != .optional) {
            if ((try c.in.int(u8)) != 0) try c.readValue(ftype.child.?, t, ptr);
            return;
        }
        switch (inf.type) {
            .bool => switch (ftype.kind) {
                .bool => bytes[0] = @intFromBool((try c.in.int(u8)) != 0),
                else => try c.unknown(f, t, ptr),
            },
            .int => switch (ftype.kind) {
                .int => {
                    const v = try c.in.num(intBytes(ftype.bits), ftype.signed);
                    if (inf.size <= 16) serial.storeInt(bytes[0..inf.size], v);
                },
                .@"enum" => {
                    const tg = c.ft(ftype.tag.?);
                    const v = try c.in.num(intBytes(tg.bits), tg.signed);
                    if (inf.size <= 16) serial.storeInt(bytes[0..inf.size], v);
                },
                else => try c.unknown(f, t, ptr),
            },
            .float => |fl| switch (ftype.kind) {
                .float => {
                    const n = floatBytes(ftype.bits);
                    if (ftype.bits == fl.bits) {
                        const s = try c.in.take(n);
                        if (native == .little) {
                            @memcpy(bytes[0..n], s);
                        } else for (0..n) |k| {
                            bytes[(if (fl.bits == 80) 10 else inf.size) - 1 - k] = s[k];
                        }
                    } else {
                        // Another width: through f64.
                        var buf: [16]u8 align(16) = @splat(0);
                        const s = try c.in.take(n);
                        if (native == .little) {
                            @memcpy(buf[0..n], s);
                        } else {
                            const sz: usize = if (ftype.bits == 80) 10 else n;
                            for (0..n) |k| buf[sz - 1 - k] = s[k];
                        }
                        serial.storeFloat(bytes, fl.bits, serial.readFloat(&buf, ftype.bits));
                    }
                },
                .int => serial.storeFloat(bytes, fl.bits, @floatFromInt(@as(i128, @truncate(try c.in.num(intBytes(ftype.bits), ftype.signed))))),
                else => try c.unknown(f, t, ptr),
            },
            .@"enum" => |e| {
                if (ftype.kind != .@"enum") return c.unknown(f, t, ptr);
                const tg = c.ft(ftype.tag.?);
                const start = c.in.i;
                const v = try c.in.num(intBytes(tg.bits), tg.signed);
                const own_tag = r.get(e.tag_type).?;
                // By name; a value with no name (an ID) as it is.
                const name: ?[]const u8 = for (ftype.names, ftype.values) |nm, x| {
                    if (x == v) break nm;
                } else null;
                if (name) |nm| {
                    for (e.field_names, e.field_values) |on, ov| if (std.mem.eql(u8, on, nm)) {
                        serial.storeInt(bytes[0..own_tag.size], ov);
                        return;
                    };
                    // A value this reader does not know: its default there.
                    c.in.i = start;
                    return c.unknown(f, t, ptr);
                }
                serial.storeInt(bytes[0..own_tag.size], v);
            },
            .@"struct" => |st| {
                if (st.list) {
                    const items = for (st.fields) |fd| {
                        if (std.mem.eql(u8, fd.name, "items")) break fd;
                    } else unreachable;
                    const cap = for (st.fields) |fd| {
                        if (std.mem.eql(u8, fd.name, "capacity")) break fd;
                    } else unreachable;
                    // A list the file holds no items of (pointers into
                    // objects): left empty.
                    const from = if (ftype.kind == .@"struct" and ftype.list) (listItems(c.types, ftype) orelse return) else f;
                    try c.readValue(from, items.type, @ptrCast(bytes + items.offset));
                    const sl: *const []u8 = @ptrCast(@alignCast(bytes + items.offset));
                    const n: usize = sl.len;
                    @memcpy(bytes[cap.offset..][0..@sizeOf(usize)], std.mem.asBytes(&n));
                    return;
                }
                if (ftype.kind != .@"struct" or ftype.list) return c.unknown(f, t, ptr);
                const start = c.in.i;
                var extra: std.ArrayList(kept_.Extra) = .empty;
                for (ftype.fields) |fd| {
                    if (fieldFor(st, fd.name)) |of| {
                        if (st.layout == .@"packed") {
                            try c.readPacked(st, of, bytes, fd.type, null);
                            continue;
                        }
                        initField(r, of, bytes);
                        try c.readAt(.{ .name = of.name }, fd.type, of.type, @ptrCast(bytes + of.offset));
                    } else if (besideFor(r, st, fd.name)) |b| {
                        var level: kept_.Path = .{ .up = c.at, .step = .{ .name = b.in.name } };
                        c.at = &level;
                        defer c.at = level.up;
                        initField(r, b.field, bytes + b.in.offset);
                        try c.readAt(.{ .name = b.field.name }, fd.type, b.field.type, @ptrCast(bytes + b.in.offset + b.field.offset));
                    } else if (c.keep != null and !isGone(st, fd.name)) {
                        try extra.append(c.scratch, .{ .kind = .field, .name = fd.name, .blob = try c.blob(fd.type) });
                    } else try c.skip(fd.type);
                }
                // Those an older program kept.
                if (c.entries.len > 0) {
                    var i: usize = 0;
                    while (c.next(&i, start, f, .field)) |e| {
                        if (fieldFor(st, e.name)) |of| {
                            if (st.layout == .@"packed") {
                                try c.readPacked(st, of, bytes, f, e);
                                continue;
                            }
                            initField(r, of, bytes);
                            try c.readEntryAt(e, .{ .name = of.name }, of.type, @ptrCast(bytes + of.offset));
                        } else if (c.keep != null and !isGone(st, e.name)) {
                            try extra.append(c.scratch, .{ .kind = .field, .name = e.name, .blob = try c.blobOf(e) });
                        }
                    }
                }
                var taken: std.StringHashMapUnmanaged(void) = .empty;
                if (st.upgrade) |up| if (ftype.hash != serial.shapeHash(r, t)) {
                    // The value as the file held it, for the upgrade.
                    var again: In = .{ .b = c.in.b, .i = start };
                    var jc: JsonCtx = .{ .a = c.scratch, .types = c.types, .in = &again, .entries = c.entries, .base = c.base, .kept_types = c.kept_types };
                    const jv = try jc.value(f);
                    const old: serial.Old = .{ .fields = &jv.object, .data = c.data, .taken = &taken, .scratch = c.scratch };
                    up(ptr, &old) catch |e| return if (e == error.OutOfMemory) error.OutOfMemory else error.BadFile;
                };
                // What the upgrade took is in the value now.
                for (extra.items) |x| if (!taken.contains(x.name)) try c.keepExtra(x.kind, x.name, x.blob);
                if (taken.count() > 0) if (c.at) |p| if (p.node) |n| for (n.kids.items) |*k| {
                    if (taken.contains(k.step.name)) k.node.whole = null;
                };
            },
            .array => |a| {
                if (ftype.kind != .array) return c.unknown(f, t, ptr);
                const sz = r.get(a.child).?.size;
                const start = c.in.i;
                for (0..ftype.len) |k| {
                    if (k < a.len) {
                        initValue(r, a.child, @ptrCast(bytes + k * sz));
                        try c.readAt(.{ .index = @intCast(k) }, ftype.child.?, a.child, @ptrCast(bytes + k * sz));
                    } else try c.skip(ftype.child.?);
                }
                if (ftype.len > a.len and c.keep != null) {
                    // More than fit: all of them, while these stay.
                    c.in.i = start;
                    try c.unknown(f, t, ptr);
                }
            },
            .pointer => |p| {
                if (p.child == .none) return c.unknown(f, t, ptr);
                if (p.size == .one) {
                    if (ftype.kind != .pointer or ftype.size != .one or !ftype.writable) return c.unknown(f, t, ptr);
                    const ci = r.get(p.child).?;
                    const mem = c.data.rawAlloc(@max(1, ci.size), ci.alignment, @returnAddress()) orelse return error.OutOfMemory;
                    initValue(r, p.child, mem);
                    try c.readValue(ftype.child.?, p.child, mem);
                    const one: **anyopaque = @ptrCast(@alignCast(ptr));
                    one.* = mem;
                    return;
                }
                if (p.size != .slice) return c.unknown(f, t, ptr);
                // An enum value that is text now: its name.
                if (ftype.kind == .@"enum") {
                    const ci = r.get(p.child).?;
                    if (ci.type != .int or ci.size != 1) return c.unknown(f, t, ptr);
                    const tg = c.ft(ftype.tag.?);
                    const v = try c.in.num(intBytes(tg.bits), tg.signed);
                    const sl: *[]u8 = @ptrCast(@alignCast(ptr));
                    for (ftype.names, ftype.values) |nm, x| if (x == v) {
                        sl.* = try c.data.dupe(u8, nm);
                        return;
                    };
                    return;
                }
                const from = if (ftype.kind == .@"struct" and ftype.list) (listItems(c.types, ftype) orelse return) else f;
                const fp = c.ft(from);
                if (fp.kind != .pointer or !fp.writable) return c.skip(from);
                const n = try c.in.int(u32);
                const ci = r.get(p.child).?;
                const sl: *[]u8 = @ptrCast(@alignCast(ptr));
                const fc = c.ft(fp.child.?);
                if (fc.kind == .int and fc.bits == 8 and ci.type == .int and ci.size == 1) {
                    sl.* = try c.data.dupe(u8, try c.in.take(n));
                    return;
                }
                if (n > c.in.b.len - c.in.i) return error.Truncated;
                const mem = (c.data.rawAlloc(@max(1, n * ci.size), ci.alignment, @returnAddress()) orelse return error.OutOfMemory)[0 .. n * ci.size];
                for (0..n) |k| {
                    initValue(r, p.child, @ptrCast(mem.ptr + k * ci.size));
                    try c.readAt(.{ .index = @intCast(k) }, fp.child.?, p.child, @ptrCast(mem.ptr + k * ci.size));
                }
                sl.* = mem.ptr[0..n];
                // Something kept in its items: what each is known by.
                if (c.at) |x| if (x.node) |nd| if (nd.kids.items.len > 0) {
                    nd.keys = try keysOf(r, c.keep.?.al, p.child, sl.*, ci.size);
                };
            },
            .optional => |o| {
                if (o.set == null and o.payload_size == 0) return c.unknown(f, t, ptr);
                if (ftype.kind == .optional) {
                    if ((try c.in.int(u8)) == 0) {
                        _ = o.put(ptr, false);
                        return;
                    }
                    const pl = o.put(ptr, true).?;
                    initValue(r, o.child, pl);
                    return c.readValue(ftype.child.?, o.child, pl);
                }
                // A value turned optional.
                const pl = o.put(ptr, true).?;
                initValue(r, o.child, pl);
                try c.readValue(f, o.child, pl);
            },
            .@"union" => |u| {
                if (!u.reachable()) return c.unknown(f, t, ptr);
                if (ftype.kind != .@"union") return c.unknown(f, t, ptr);
                const start = c.in.i;
                const i = try c.in.int(u32);
                if (i >= ftype.fields.len) return error.BadFile;
                const fd = ftype.fields[i];
                const fw = c.ft(fd.type).writable;
                for (u.fields, 0..) |of, k| if (std.mem.eql(u8, of.name, fd.name) or (of.notes.was.len > 0 and std.mem.eql(u8, of.notes.was, fd.name))) {
                    const pl = u.activate(ptr, @intCast(k));
                    initValue(r, of.type, pl);
                    if (fw) try c.readAt(.{ .name = of.name }, fd.type, of.type, pl);
                    return;
                };
                // A field this reader does not know: its default there.
                c.in.i = start;
                return c.unknown(f, t, ptr);
            },
            .ref => {
                // An ID where a reference now is (a file from before the
                // field became one): resolved by ID once the set is read
                // (`Later.ids`, `resolveIds`); else none.
                // An optional ID too (none when absent).
                const idt = if (ftype.kind == .optional) c.ft(ftype.child.?) else ftype;
                if (idt.kind == .int or idt.kind == .@"enum") {
                    const p: *RefSlot = @ptrCast(@alignCast(ptr));
                    p.set(null);
                    if (ftype.kind == .optional and try c.in.int(u8) == 0) return;
                    const src = if (idt.kind == .int) idt else c.ft(idt.tag.?);
                    const v = try c.in.num(intBytes(src.bits), src.signed);
                    if (v > 0) if (c.later) |l| try l.ids.append(c.later_al.?, .{ .slot = p, .id = @intCast(v), .target = inf.type.ref });
                    return;
                }
                // A value where a reference now is (an element made an
                // object of its own): an object of the class referred to
                // is made holding it, read into its part (or into the
                // part's one field, where the part only wraps the value).
                if (ftype.kind == .@"struct") {
                    const p: *RefSlot = @ptrCast(@alignCast(ptr));
                    const obj = c.r.create(c.data, inf.type.ref) catch |e| return if (e == error.OutOfMemory) error.OutOfMemory else error.BadFile;
                    const cl = r.get(inf.type.ref).?.type.class;
                    const ob = obj.bytes();
                    // From here on, that object's.
                    var top: kept_.Path = .{ .obj = obj };
                    var level: kept_.Path = .{ .up = &top, .step = .{ .index = @backingInt(inf.type.ref) } };
                    const above = c.at;
                    c.at = &level;
                    defer c.at = above;
                    const part = ob + cl.part_offset;
                    initPart(r, cl, part);
                    const pst = r.get(cl.part).?.type.@"struct";
                    // The part itself when the file's value has its one
                    // field (the part's own shape), else the field.
                    const whole = pst.fields.len != 1 or for (ftype.fields) |ff| {
                        if (std.mem.eql(u8, ff.name, pst.fields[0].name)) break true;
                    } else false;
                    if (!whole) {
                        try c.readAt(.{ .name = pst.fields[0].name }, f, pst.fields[0].type, @ptrCast(part + pst.fields[0].offset));
                    } else try c.readValue(f, cl.part, @ptrCast(part));
                    p.set(obj);
                    return;
                }
                if (ftype.kind != .ref) return c.unknown(f, t, ptr);
                const x = try c.in.int(u32);
                const p: *RefSlot = @ptrCast(@alignCast(ptr));
                if (x == by_id) {
                    const id = try c.in.int(u128);
                    p.set(if (c.refs) |h| h.find(h.ctx, inf.type.ref, id) else null);
                } else try c.setRef(p, x);
            },
            else => try c.unknown(f, t, ptr),
        }
    }
};

/// The reader's field for a file's `name`: its own, or the one it had.
fn fieldFor(st: model.Struct, name: []const u8) ?model.Field {
    for (st.fields) |of| {
        if (of.notes.unsaved) continue;
        if (std.mem.eql(u8, of.name, name) or (of.notes.was.len > 0 and std.mem.eql(u8, of.notes.was, name))) return of;
    }
    return null;
}

/// The reader's field for a file's `name` in a struct whose fields stood
/// beside it (`Notes.beside`), and which struct.
fn besideFor(r: *const Registry, st: model.Struct, name: []const u8) ?struct { in: model.Field, field: model.Field } {
    for (st.fields) |of| {
        if (!of.notes.beside) continue;
        const inner = r.get(of.type).?.type;
        if (inner != .@"struct") continue;
        if (fieldFor(inner.@"struct", name)) |f| return .{ .in = of, .field = f };
    }
    return null;
}

/// Whether the reader once had field `name` and has it no longer (or does
/// not save it now): a file's is dropped, not kept.
fn isGone(st: model.Struct, name: []const u8) bool {
    for (st.gone) |g| if (std.mem.eql(u8, g, name)) return true;
    for (st.fields) |f| if (f.notes.unsaved and std.mem.eql(u8, f.name, name)) return true;
    return false;
}

/// A value before reading: each field its own default, a struct-typed
/// field its type's (a field whose default is `undefined`, a class part's
/// data, so starts from real values), other values zeroed.
fn initValue(r: *const Registry, t: TypeId, ptr: *anyopaque) void {
    const inf = r.get(t).?;
    const bytes: [*]u8 = @ptrCast(ptr);
    if (inf.type == .@"struct") {
        const st = inf.type.@"struct";
        if (st.defaults) |d| {
            const src: [*]const u8 = @ptrCast(d);
            @memcpy(bytes[0..inf.size], src[0..inf.size]);
        } else {
            @memset(bytes[0..inf.size], 0);
            if (st.layout == .@"packed") {
                for (st.fields) |f| initPacked(r, st, f, bytes);
                return;
            }
            for (st.fields) |f| if (f.default_value_ptr) |d| {
                const fs = r.get(f.type).?.size;
                const src: [*]const u8 = @ptrCast(d);
                @memcpy(bytes[f.offset..][0..fs], src[0..fs]);
            };
        }
        if (st.layout != .@"packed") structFields(r, st, bytes);
        return;
    }
    @memset(bytes[0..inf.size], 0);
}

/// Field `f` of packed struct `st` at `bytes`: the struct's default for it,
/// else its own.
pub noinline fn initPacked(r: *const Registry, st: model.Struct, f: model.Field, bytes: [*]u8) void {
    var l: Registry.Loose = undefined;
    if (st.defaults) |d| {
        _ = l.take(r, st, f, @ptrCast(d));
    } else {
        var alone = f;
        alone.offset = 0;
        initFieldOf(r, alone, null, &l.bytes);
    }
    l.put(r, st, f, bytes);
}

/// A struct's struct-typed fields (`plainStruct`) from their types' defaults.
fn structFields(r: *const Registry, st: model.Struct, bytes: [*]u8) void {
    for (st.fields) |f| {
        if (plainStruct(r, f.type)) initValue(r, f.type, @ptrCast(bytes + f.offset));
    }
}

/// Whether `t` is a struct set field by field: not one with a codec (a
/// measure), whose default is the one its field gives it (0° rather than a
/// bare 0).
fn plainStruct(r: *const Registry, t: TypeId) bool {
    const inf = r.get(t).?;
    return inf.type == .@"struct" and inf.codec == null;
}

/// A class's part before reading: its class's defaults, then its
/// struct-typed fields their types' (a part's data field defaults to
/// `undefined`, set after `create`).
fn initPart(r: *const Registry, cl: model.Class, ptr: [*]u8) void {
    const inf = r.get(cl.part).?;
    if (cl.defaults) |d| {
        const src: [*]const u8 = @ptrCast(d);
        @memcpy(ptr[0..inf.size], src[0..inf.size]);
        structFields(r, inf.type.@"struct", ptr);
    } else initValue(r, cl.part, ptr);
}

/// Each field of the reader's struct where the file has one: before it
/// is read, its default (as `initValue`'s).
fn initField(r: *const Registry, f: model.Field, bytes: [*]u8) void {
    if (plainStruct(r, f.type)) return initValue(r, f.type, @ptrCast(bytes + f.offset));
    // Otherwise it holds its default already (the struct's own, set
    // before): what a value the reader cannot take keeps.
}

/// Field `f` of a struct at `bytes` as it is before anything is read into
/// it (`initValue`'s, for the one field): `defaults`, the struct's whole
/// default value when it has one, else its own.
pub fn initFieldOf(r: *const Registry, f: model.Field, defaults: ?*const anyopaque, bytes: [*]u8) void {
    const inf = r.get(f.type).?;
    const to = bytes + f.offset;
    if (plainStruct(r, f.type)) return initValue(r, f.type, to);
    if (defaults) |d| {
        const src: [*]const u8 = @ptrCast(d);
        @memcpy(to[0..inf.size], src[f.offset..][0..inf.size]);
    } else if (f.default_value_ptr) |d| {
        const src: [*]const u8 = @ptrCast(d);
        @memcpy(to[0..inf.size], src[0..inf.size]);
    } else @memset(to[0..inf.size], 0);
}

/// A list's items' slice type, in the file.
fn listItems(types: []const FType, t: *const FType) ?u32 {
    for (t.fields) |fd| if (std.mem.eql(u8, fd.name, "items")) return fd.type;
    _ = types;
    return null;
}

/// Values as JSON, by the file's descriptors alone: for `_upgrade`'s view
/// of an older value, and `dump`.
const JsonCtx = struct {
    a: Allocator,
    types: []const FType,
    in: *In,
    /// What was kept, as `Ctx`'s.
    entries: []const FEntry = &.{},
    base: usize = 0,
    kept_types: []const FType = &.{},

    fn entry(c: *const JsonCtx, e: *const FEntry) ReadError!std.json.Value {
        var in: In = .{ .b = e.bytes };
        var sub: JsonCtx = .{ .a = c.a, .types = c.kept_types, .in = &in, .entries = e.inner, .kept_types = c.kept_types };
        return sub.value(e.type);
    }

    fn value(c: *JsonCtx, f: u32) ReadError!std.json.Value {
        const t = &c.types[f];
        const start = c.in.i;
        for (c.entries) |*e| if (e.kind == .whole and e.at == start - c.base and e.in == f) {
            const all = c.entries;
            c.entries = &.{};
            defer c.entries = all;
            _ = try c.value(f);
            return c.entry(e);
        };
        if (t.codec) |cd| return c.value(cd);
        return switch (t.kind) {
            .bool => .{ .bool = (try c.in.int(u8)) != 0 },
            .int => number(try c.in.num(intBytes(t.bits), t.signed), c.a),
            .float => blk: {
                var buf: [16]u8 align(16) = @splat(0);
                const s = try c.in.take(floatBytes(t.bits));
                if (native == .little) {
                    @memcpy(buf[0..s.len], s);
                } else {
                    const sz: usize = if (t.bits == 80) 10 else s.len;
                    for (0..s.len) |k| buf[sz - 1 - k] = s[k];
                }
                break :blk .{ .float = serial.readFloat(&buf, t.bits) };
            },
            .@"enum" => blk: {
                const tg = &c.types[t.tag.?];
                const v = try c.in.num(intBytes(tg.bits), tg.signed);
                for (t.names, t.values) |n, x| if (x == v) break :blk .{ .string = n };
                break :blk number(v, c.a);
            },
            .@"struct" => blk: {
                if (t.list) break :blk if (listItems(c.types, t)) |it| try c.value(it) else .null;
                var m: std.json.ObjectMap = .empty;
                for (t.fields) |fd| try m.put(c.a, fd.name, try c.value(fd.type));
                for (c.entries) |*e| if (e.kind == .field and e.at == start - c.base and e.in == f) try m.put(c.a, e.name, try c.entry(e));
                break :blk .{ .object = m };
            },
            .array => blk: {
                var l: std.json.Array = .init(c.a);
                for (0..t.len) |_| try l.append(try c.value(t.child.?));
                break :blk .{ .array = l };
            },
            .pointer => blk: {
                if (!t.writable) break :blk .null;
                // One value held out of line: as itself.
                if (t.size == .one) break :blk try c.value(t.child.?);
                const n = try c.in.int(u32);
                const ch = &c.types[t.child.?];
                if (ch.kind == .int and ch.bits == 8) break :blk .{ .string = try c.in.take(n) };
                var l: std.json.Array = .init(c.a);
                for (0..n) |_| try l.append(try c.value(t.child.?));
                break :blk .{ .array = l };
            },
            .optional => if ((try c.in.int(u8)) != 0) try c.value(t.child.?) else .null,
            .@"union" => blk: {
                const i = try c.in.int(u32);
                if (i >= t.fields.len) return error.BadFile;
                var m: std.json.ObjectMap = .empty;
                const fd = t.fields[i];
                try m.put(c.a, fd.name, if (c.types[fd.type].writable) try c.value(fd.type) else .null);
                break :blk .{ .object = m };
            },
            .ref => blk: {
                const x = try c.in.int(u32);
                if (x == by_id) {
                    var m: std.json.ObjectMap = .empty;
                    try m.put(c.a, "id", .{ .string = try std.fmt.allocPrint(c.a, "{x:0>32}", .{try c.in.int(u128)}) });
                    break :blk .{ .object = m };
                }
                if (x & outside_bit != 0) {
                    var m: std.json.ObjectMap = .empty;
                    try m.put(c.a, "outside", .{ .integer = x & ~outside_bit });
                    break :blk .{ .object = m };
                }
                break :blk if (x == 0) .null else .{ .integer = x - 1 };
            },
            else => .null,
        };
    }

    fn number(v: i129, a: Allocator) Allocator.Error!std.json.Value {
        if (std.math.cast(i64, v)) |x| return .{ .integer = x };
        return .{ .number_string = try std.fmt.allocPrint(a, "{d}", .{v}) };
    }
};

/// A binary file as readable JSON, by its own descriptors (no type table
/// needed): `{ "gom", "roots", "objects": [ { "class", "id"?, "parts" } ] }`.
pub fn dump(al: Allocator, bytes: []const u8, shared: ?*const Types, w: *std.Io.Writer) (ReadError || std.Io.Writer.Error)!void {
    var arena: std.heap.ArenaAllocator = .init(al);
    defer arena.deinit();
    const a = arena.allocator();
    var h = try readHead(a, bytes, shared);
    var s: std.json.Stringify = .{ .writer = w, .options = .{ .whitespace = .indent_1 } };
    try s.beginObject();
    try s.objectField("gom");
    try s.write("binary");
    try s.objectField("roots");
    try s.write(h.roots);
    try s.objectField("objects");
    try s.beginArray();
    var jc: JsonCtx = .{ .a = a, .types = h.types, .in = &h.in, .kept_types = h.kept.types };
    for (h.classes, h.ids, 0..) |c, id, k| {
        jc.base = h.in.i;
        jc.entries = h.kept.of(@intCast(k));
        try s.beginObject();
        try s.objectField("class");
        try s.write(h.types[c].name);
        if (id) |v| {
            try s.objectField("id");
            try s.print("\"{x:0>32}\"", .{v});
        }
        try s.objectField("parts");
        try s.beginObject();
        var fb: [32]u32 = undefined;
        for (try fileChain(h.types, c, &fb)) |fc| {
            try s.objectField(h.types[fc].name);
            try s.write(try jc.value(h.types[fc].part));
        }
        for (jc.entries) |*e| if (e.kind == .level) {
            try s.objectField(e.name);
            try s.write(try jc.entry(e));
        };
        try s.endObject();
        try s.endObject();
    }
    try s.endArray();
    jc.entries = &.{};
    if (h.value) |vt| {
        try s.objectField("value");
        try s.beginObject();
        try s.objectField("type");
        try s.write(h.types[vt].name);
        try s.objectField("of");
        try s.write(try jc.value(vt));
        try s.endObject();
    }
    try s.endObject();
}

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
    odd: u24 = 0,
    // f80 where the target has it (LLVM lowers it on x86 only).
    wide: Wide = 0,
    half: f16 = 0,
    rows: std.ArrayList(u32) = .empty,
    image: []const u8 = "",
};

const Wide = if (@import("builtin").cpu.arch.isX86()) f80 else f64;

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

test "a tree written as binary and read again: every kind of value, references, cycles" {
    const al = std.testing.allocator;
    const S = model.Static(.{ Frame, Sketch });
    var r: Registry = .{ .track = false };
    defer r.deinit(al);
    try S.register(&r);
    var arena: std.heap.ArenaAllocator = .init(al);
    defer arena.deinit();
    const aa = arena.allocator();

    const a = try S.create(&r, aa, Frame);
    const b = try S.create(&r, aa, Sketch);
    S.partAs(&r, Space, a).?.* = .{ .name = "Frame \"1\"", .cache = 99 };
    var rows: std.ArrayList(u32) = .empty;
    try rows.appendSlice(aa, &.{ 3, 1, 4 });
    S.partAs(&r, Canvas, a).?.* = .{ .units = .in, .bound = .{ 0, -0.0, std.math.inf(f64), std.math.nan(f64) }, .shape = .{ .rect = .{ .w = 2, .h = 3 } }, .big = std.math.maxInt(u128), .small = -16, .odd = 0xabcdef, .wide = 1.0 / 3.0, .half = 0.5, .rows = rows, .image = "\x89PNG\x00\xff" };
    const refs = [_]model.Ref(Space){ .of(b), .{}, .of(a) };
    const tags = [_][]const u8{ "left", "top" };
    S.partAs(&r, Frame, a).?.* = .{ .margin = 2.5, .shown_in = .of(b), .insets = &refs, .tags = &tags };
    S.partAs(&r, Space, b).?.name = "Sketch1";
    S.partAs(&r, Sketch, b).?.back = .of(a);

    var buf: std.Io.Writer.Allocating = .init(al);
    defer buf.deinit();
    try write(&r, al, &.{a}, &buf.writer);
    const bin = buf.written();
    try std.testing.expect(isBinary(bin));
    try std.testing.expect(std.mem.indexOf(u8, bin, "\x89PNG\x00\xff") != null);

    var r2: Registry = .{ .track = false };
    defer r2.deinit(al);
    try S.register(&r2);
    const tree = try serial.read(&r2, aa, aa, bin);
    try std.testing.expectEqual(@as(usize, 2), tree.objects.len);
    const a2 = tree.roots[0];
    const b2 = tree.objects[1];
    try std.testing.expectEqualStrings("Frame \"1\"", S.partAs(&r2, Space, a2).?.name);
    try std.testing.expectEqual(@as(u32, 7), S.partAs(&r2, Space, a2).?.cache);
    const cv = S.partAs(&r2, Canvas, a2).?;
    try std.testing.expectEqual(.in, cv.units);
    try std.testing.expect(std.math.signbit(cv.bound.?[1]));
    try std.testing.expect(std.math.isInf(cv.bound.?[2]) and std.math.isNan(cv.bound.?[3]));
    try std.testing.expectEqual(@as(f64, 3), cv.shape.rect.h);
    try std.testing.expectEqual(std.math.maxInt(u128), cv.big);
    try std.testing.expectEqual(@as(i5, -16), cv.small);
    try std.testing.expectEqual(@as(u24, 0xabcdef), cv.odd);
    try std.testing.expectEqual(@as(Wide, 1.0 / 3.0), cv.wide);
    try std.testing.expectEqual(@as(f16, 0.5), cv.half);
    try std.testing.expectEqualSlices(u32, &.{ 3, 1, 4 }, cv.rows.items);
    try std.testing.expectEqualSlices(u8, "\x89PNG\x00\xff", cv.image);
    const fr = S.partAs(&r2, Frame, a2).?;
    try std.testing.expectEqual(@as(f32, 2.5), fr.margin);
    try std.testing.expectEqual(b2, fr.shown_in.obj().?);
    try std.testing.expectEqual(@as(?Obj, null), fr.insets[1].obj());
    try std.testing.expectEqual(a2, fr.insets[2].obj().?);
    try std.testing.expectEqualStrings("top", fr.tags[1]);
    try std.testing.expectEqual(a2, S.partAs(&r2, Sketch, b2).?.back.obj().?);

    // Readable as JSON by its own descriptors.
    var js: std.Io.Writer.Allocating = .init(al);
    defer js.deinit();
    try dump(al, bin, null, &js.writer);
    try std.testing.expect(std.mem.indexOf(u8, js.written(), "\"WorkArea\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, js.written(), "\"Sketch1\"") != null);
}

// A later shape of a type: a field renamed, one removed, one added, one
// turned optional, an enum value added, a union field gone, its upgrade.
const OldNote = struct {
    pub const _class = .{ .name = "Note" };
    text: []const u8 = "",
    size: u16 = 0,
    gone: u32 = 0,
    kind: enum { plain, bold } = .plain,
    shape: union(enum) { dot: f32, line: u8 } = .{ .dot = 0 },
    count: u8 = 0,
};

const NewNote = struct {
    pub const _class = .{ .name = "Note" };
    pub const _fields = .{ .body = .{ .was = "text" } };
    body: []const u8 = "",
    size: u64 = 0,
    added: u32 = 42,
    kind: enum { plain, italic, bold } = .plain,
    shape: union(enum) { dot: f64, ring: u8 } = .{ .ring = 9 },
    count: ?u8 = null,
    gone_twice: u32 = 0,

    pub fn _upgrade(n: *NewNote, old: *const serial.Old) !void {
        if (old.get("gone")) |v| n.gone_twice = @intCast(v.integer * 2);
    }
};

test "a binary file of an older shape: by name, converted, upgraded" {
    const al = std.testing.allocator;
    var arena: std.heap.ArenaAllocator = .init(al);
    defer arena.deinit();
    const aa = arena.allocator();
    var r1: Registry = .{ .track = false };
    defer r1.deinit(al);
    _ = try r1.class(al, OldNote);
    const o = try r1.create(aa, r1.idOf(OldNote).?);
    r1.partAs(OldNote, o).?.* = .{ .text = "hi", .size = 500, .gone = 21, .kind = .bold, .shape = .{ .dot = 1.5 }, .count = 3 };
    const o2 = try r1.create(aa, r1.idOf(OldNote).?);
    r1.partAs(OldNote, o2).?.* = .{ .shape = .{ .line = 4 } };
    var buf: std.Io.Writer.Allocating = .init(al);
    defer buf.deinit();
    try write(&r1, al, &.{ o, o2 }, &buf.writer);

    var r2: Registry = .{ .track = false };
    defer r2.deinit(al);
    _ = try r2.class(al, NewNote);
    const tree = try read(&r2, aa, aa, buf.written());
    const n = r2.partAs(NewNote, tree.roots[0]).?;
    try std.testing.expectEqualStrings("hi", n.body);
    try std.testing.expectEqual(@as(u64, 500), n.size);
    try std.testing.expectEqual(@as(u32, 42), n.added);
    try std.testing.expectEqual(.bold, n.kind);
    try std.testing.expectEqual(@as(f64, 1.5), n.shape.dot);
    try std.testing.expectEqual(@as(?u8, 3), n.count);
    try std.testing.expectEqual(@as(u32, 42), n.gone_twice);
    // A union field gone: its default.
    try std.testing.expectEqual(@as(u8, 9), r2.partAs(NewNote, tree.roots[1]).?.shape.ring);
}

// A class renamed, some of its fields gathered into a struct of their own,
// and a union's field renamed.
const Slab = struct {
    pub const _class = .{ .name = "Slab" };
    w: f64 = 0,
    lines: []const []const u8 = &.{},
    made: bool = false,
    on: union(enum) { slab: u8, other } = .other,
};
const FaceUse = struct {
    pub const _class = .{ .name = "FaceUse", .was = "Slab" };
    pub const _fields = .{ .content = .{ .beside = true }, .part = .{ .beside = true } };
    w: f64 = 0,
    content: struct { lines: []const []const u8 = &.{}, margin: f64 = 5 } = .{},
    part: struct {
        pub const _fields = .{ .is = .{ .was = "made" } };
        is: bool = true,
    } = .{},
    on: union(enum) {
        pub const _fields = .{ .face = .{ .was = "slab" } };
        face: u8,
        other,
    } = .other,
};

test "a class renamed, its fields gathered into structs, from an older file" {
    const al = std.testing.allocator;
    var arena: std.heap.ArenaAllocator = .init(al);
    defer arena.deinit();
    const aa = arena.allocator();
    var r1: Registry = .{ .track = false };
    defer r1.deinit(al);
    _ = try r1.class(al, Slab);
    const o = try r1.create(aa, r1.idOf(Slab).?);
    r1.partAs(Slab, o).?.* = .{ .w = 4, .lines = &.{ "a", "b" }, .on = .{ .slab = 7 } };
    var buf: std.Io.Writer.Allocating = .init(al);
    defer buf.deinit();
    try write(&r1, al, &.{o}, &buf.writer);
    var r2: Registry = .{ .track = false };
    defer r2.deinit(al);
    _ = try r2.class(al, FaceUse);
    const got = r2.partAs(FaceUse, (try read(&r2, aa, aa, buf.written())).roots[0]).?;
    try std.testing.expectEqual(@as(f64, 4), got.w);
    try std.testing.expectEqual(@as(usize, 2), got.content.lines.len);
    try std.testing.expectEqualStrings("b", got.content.lines[1]);
    try std.testing.expectEqual(@as(f64, 5), got.content.margin);
    try std.testing.expect(!got.part.is);
    try std.testing.expectEqual(@as(u8, 7), got.on.face);
}

// An enum field that became text (a unit's name, now its symbol).
const OldMeasure = struct {
    pub const _class = .{ .name = "Measured" };
    q: struct { v: f64 = 0, unit: enum { mm, pt, percent } = .mm } = .{},
    name: enum { first, second } = .first,
};
const NewMeasure = struct {
    pub const _class = .{ .name = "Measured" };
    q: @import("units.zig").Quantity = .{ .v = 0 },
    name: []const u8 = "",
    // Not in the older file: in a struct of its own too.
    turn: @import("units.zig").Angle = .{ .v = 90, .unit = @import("units.zig").deg },
    own: struct { rotate: @import("units.zig").Angle = .{ .unit = @import("units.zig").deg } } = .{},
};

test "an enum value read where text is held now: its name" {
    const al = std.testing.allocator;
    var arena: std.heap.ArenaAllocator = .init(al);
    defer arena.deinit();
    const aa = arena.allocator();
    var r1: Registry = .{ .track = false };
    defer r1.deinit(al);
    _ = try r1.class(al, OldMeasure);
    const o = try r1.create(aa, r1.idOf(OldMeasure).?);
    r1.partAs(OldMeasure, o).?.* = .{ .q = .{ .v = 12, .unit = .pt }, .name = .second };
    var buf: std.Io.Writer.Allocating = .init(al);
    defer buf.deinit();
    try write(&r1, al, &.{o}, &buf.writer);

    var r2: Registry = .{ .track = false };
    defer r2.deinit(al);
    _ = try r2.class(al, NewMeasure);
    const tree = try read(&r2, aa, aa, buf.written());
    const n = r2.partAs(NewMeasure, tree.roots[0]).?;
    try std.testing.expectEqualStrings("second", n.name);
    try std.testing.expectEqual(@as(f64, 12), n.q.v);
    try std.testing.expectEqual(@import("units.zig").pt, n.q.unit);
    // A measure the file lacks: its field's default, unit and all.
    const deg = @import("units.zig").deg;
    try std.testing.expectEqual(90, n.turn.v);
    try std.testing.expectEqual(deg, n.turn.unit);
    try std.testing.expectEqual(deg, n.own.rotate.unit);
}

test "a truncated or damaged binary file is refused, not read past" {
    const al = std.testing.allocator;
    var arena: std.heap.ArenaAllocator = .init(al);
    defer arena.deinit();
    const aa = arena.allocator();
    const S = model.Static(.{ Frame, Sketch });
    var r: Registry = .{ .track = false };
    defer r.deinit(al);
    try S.register(&r);
    const a = try S.create(&r, aa, Frame);
    S.partAs(&r, Space, a).?.name = "x";
    var buf: std.Io.Writer.Allocating = .init(al);
    defer buf.deinit();
    try write(&r, al, &.{a}, &buf.writer);
    const bin = buf.written();
    var cut: usize = magic.len;
    while (cut < bin.len) : (cut += 7) {
        var tr = arena;
        _ = &tr;
        if (read(&r, aa, aa, bin[0..cut])) |_| {} else |_| {}
    }
}

test "files sharing one type table: each holds only its values" {
    const al = std.testing.allocator;
    var arena: std.heap.ArenaAllocator = .init(al);
    defer arena.deinit();
    const aa = arena.allocator();
    const S = model.Static(.{ Frame, Sketch });
    var r: Registry = .{ .track = false };
    defer r.deinit(al);
    try S.register(&r);
    const a = try S.create(&r, aa, Frame);
    S.partAs(&r, Space, a).?.name = "one";
    const b = try S.create(&r, aa, Sketch);
    S.partAs(&r, Space, b).?.name = "two";
    S.partAs(&r, Sketch, b).?.back = .of(a);
    var table: TypeTable = .{};
    defer table.deinit(al);
    var f1: std.Io.Writer.Allocating = .init(al);
    defer f1.deinit();
    var f2: std.Io.Writer.Allocating = .init(al);
    defer f2.deinit();
    var alone: std.Io.Writer.Allocating = .init(al);
    defer alone.deinit();
    try serial.writeWith(&r, al, &.{b}, &f1.writer, .{ .types = &table });
    try serial.writeWith(&r, al, &.{b}, &f2.writer, .{ .types = &table });
    try write(&r, al, &.{b}, &alone.writer);
    try std.testing.expect(f2.written().len < alone.written().len);
    var tf: std.Io.Writer.Allocating = .init(al);
    defer tf.deinit();
    try table.write(&r, al, &tf.writer);
    var types = try readTypes(al, tf.written());
    defer types.deinit();
    // Without the table: refused.
    try std.testing.expectError(error.BadFile, serial.read(&r, aa, aa, f1.written()));
    const t1 = try serial.readWith(&r, aa, aa, f1.written(), .{ .types = &types });
    try std.testing.expectEqualStrings("two", S.partAs(&r, Space, t1.roots[0]).?.name);
    try std.testing.expectEqualStrings("one", S.partAs(&r, Space, S.partAs(&r, Sketch, t1.roots[0]).?.back.obj().?).?.name);
}

test "files of one set: an object saved once, referred to from another file by number" {
    const al = std.testing.allocator;
    var arena: std.heap.ArenaAllocator = .init(al);
    defer arena.deinit();
    const aa = arena.allocator();
    const S = model.Static(.{ Frame, Sketch });
    var r: Registry = .{ .track = false };
    defer r.deinit(al);
    try S.register(&r);
    const a = try S.create(&r, aa, Frame);
    S.partAs(&r, Space, a).?.name = "one";
    const b = try S.create(&r, aa, Sketch);
    S.partAs(&r, Space, b).?.name = "two";
    S.partAs(&r, Sketch, b).?.back = .of(a);
    S.partAs(&r, Frame, a).?.shown_in = .of(b);
    // The set: a is its object 0, b its object 1.
    var outside: serial.Outside = .{};
    defer outside.deinit(al);
    try outside.put(al, a, 0);
    try outside.put(al, b, 1);
    var table: TypeTable = .{};
    defer table.deinit(al);
    var fa: std.Io.Writer.Allocating = .init(al);
    defer fa.deinit();
    var fb: std.Io.Writer.Allocating = .init(al);
    defer fb.deinit();
    try serial.writeWith(&r, al, &.{a}, &fa.writer, .{ .types = &table, .outside = &outside });
    try serial.writeWith(&r, al, &.{b}, &fb.writer, .{ .types = &table, .outside = &outside });
    var tf: std.Io.Writer.Allocating = .init(al);
    defer tf.deinit();
    try table.write(&r, al, &tf.writer);
    var types = try readTypes(al, tf.written());
    defer types.deinit();
    // Without somewhere for the other file's references: refused.
    try std.testing.expectError(error.BadFile, serial.readWith(&r, aa, aa, fb.written(), .{ .types = &types }));
    var later: serial.Later = .{};
    defer later.deinit(al);
    const ta = try serial.readWith(&r, aa, aa, fa.written(), .{ .types = &types, .later = &later, .later_al = al });
    const tb = try serial.readWith(&r, aa, aa, fb.written(), .{ .types = &types, .later = &later, .later_al = al });
    // Each file holds its own object only.
    try std.testing.expectEqual(@as(usize, 1), ta.objects.len);
    try std.testing.expectEqual(@as(usize, 1), tb.objects.len);
    try later.resolve(&.{ ta.roots[0], tb.roots[0] });
    try std.testing.expectEqual(ta.roots[0], S.partAs(&r, Sketch, tb.roots[0]).?.back.obj().?);
    try std.testing.expectEqual(tb.roots[0], S.partAs(&r, Frame, ta.roots[0]).?.shown_in.obj().?);
    // A set with a file missing: refused.
    var part: serial.Later = .{};
    defer part.deinit(al);
    _ = try serial.readWith(&r, aa, aa, fb.written(), .{ .types = &types, .later = &part, .later_al = al });
    try std.testing.expectError(error.BadFile, part.resolve(&.{tb.roots[0]}));
    // The dump names the number.
    var d: std.Io.Writer.Allocating = .init(al);
    defer d.deinit();
    try dump(al, fb.written(), &types, &d.writer);
    try std.testing.expect(std.mem.indexOf(u8, d.written(), "\"outside\"") != null);
}

test "a field that held an ID and is a reference now: resolved by ID" {
    const al = std.testing.allocator;
    var arena: std.heap.ArenaAllocator = .init(al);
    defer arena.deinit();
    const aa = arena.allocator();
    const Old = struct {
        pub const _class = .{ .name = "Holder" };
        target: enum(u128) { none = 0, _ } = .none,
        maybe: ?u128 = null,
        absent: ?u128 = null,
    };
    const New = struct {
        pub const _class = .{ .name = "Holder" };
        target: model.Ref(Space) = .{},
        maybe: model.Ref(Space) = .{},
        absent: model.Ref(Space) = .{},
    };
    var r0: Registry = .{ .track = false };
    defer r0.deinit(al);
    const S0 = model.Static(.{Old});
    try S0.register(&r0);
    const o = try S0.create(&r0, aa, Old);
    S0.partAs(&r0, Old, o).?.target = @fromBackingInt(@intCast(77));
    S0.partAs(&r0, Old, o).?.maybe = 77;
    var f: std.Io.Writer.Allocating = .init(al);
    defer f.deinit();
    try write(&r0, al, &.{o}, &f.writer);

    var r1: Registry = .{ .track = false };
    defer r1.deinit(al);
    const S1 = model.Static(.{ New, Space });
    try S1.register(&r1);
    const sp = try S1.create(&r1, aa, Space);
    var later: serial.Later = .{};
    defer later.deinit(al);
    const t = try serial.readWith(&r1, aa, aa, f.written(), .{ .later = &later, .later_al = al });
    try std.testing.expectEqual(@as(usize, 2), later.ids.items.len);
    const Find = struct {
        h: Obj,
        fn find(c: @This(), target: TypeId, id: u128) ?Obj {
            _ = target;
            return if (id == 77) c.h else null;
        }
    };
    later.resolveIds(Find{ .h = sp }, Find.find);
    try std.testing.expectEqual(sp, S1.partAs(&r1, New, t.roots[0]).?.target.obj().?);
    try std.testing.expectEqual(sp, S1.partAs(&r1, New, t.roots[0]).?.maybe.obj().?);
    try std.testing.expect(S1.partAs(&r1, New, t.roots[0]).?.absent.obj() == null);
}

test "values in a list that holds references now: each made an object holding it" {
    const al = std.testing.allocator;
    var arena: std.heap.ArenaAllocator = .init(al);
    defer arena.deinit();
    const aa = arena.allocator();
    const Pin = struct { x: i32 = 0, name: []const u8 = "" };
    const Old = struct {
        pub const _class = .{ .name = "Board" };
        pins: []const Pin = &.{},
    };
    // The element's class wraps the value (its part's one field).
    const PinObj = struct {
        pub const _class = .{ .name = "Pin" };
        data: Pin = .{},
    };
    const New = struct {
        pub const _class = .{ .name = "Board" };
        pins: []const model.Ref(PinObj) = &.{},
    };
    var r0: Registry = .{ .track = false };
    defer r0.deinit(al);
    const S0 = model.Static(.{Old});
    try S0.register(&r0);
    const o = try S0.create(&r0, aa, Old);
    S0.partAs(&r0, Old, o).?.pins = &.{ .{ .x = 3, .name = "a" }, .{ .x = 5, .name = "b" } };
    var f: std.Io.Writer.Allocating = .init(al);
    defer f.deinit();
    try write(&r0, al, &.{o}, &f.writer);

    var r1: Registry = .{ .track = false };
    defer r1.deinit(al);
    const S1 = model.Static(.{ New, PinObj });
    try S1.register(&r1);
    const t = try serial.readWith(&r1, aa, aa, f.written(), .{});
    const pins = S1.partAs(&r1, New, t.roots[0]).?.pins;
    try std.testing.expectEqual(@as(usize, 2), pins.len);
    try std.testing.expectEqual(@as(i32, 5), S1.partAs(&r1, PinObj, pins[1].obj().?).?.data.x);
    try std.testing.expectEqualStrings("a", S1.partAs(&r1, PinObj, pins[0].obj().?).?.data.name);
}

test "a class held by value inside another keeps its fields" {
    const al = std.testing.allocator;
    var arena: std.heap.ArenaAllocator = .init(al);
    defer arena.deinit();
    const aa = arena.allocator();
    const ProbeFormula = struct {
        pub const _class = .{};
        pub const _fields = .{ .code = .unsaved };
        source: []const u8 = "",
        code: []const u8 = "",
    };
    const BindProbe = struct {
        pub const _class = .{};
        target: union(enum) { other: u64, field: struct { object: u128, name: []const u8 } } = .{ .other = 0 },
        formula: ProbeFormula = .{},
        applied: ?f64 = null,
    };
    var r: Registry = .{ .track = false };
    defer r.deinit(al);
    const S = model.Static(.{ ProbeFormula, BindProbe });
    try S.register(&r);
    const o = try S.create(&r, aa, BindProbe);
    const p = S.partAs(&r, BindProbe, o).?;
    p.target = .{ .field = .{ .object = 9, .name = "w" } };
    p.formula = .{ .source = "=4*u", .code = "xx" };
    p.applied = 2.5;
    var f: std.Io.Writer.Allocating = .init(al);
    defer f.deinit();
    try write(&r, al, &.{o}, &f.writer);
    const t = try serial.readWith(&r, aa, aa, f.written(), .{});
    const b = S.partAs(&r, BindProbe, t.roots[0]).?;
    try std.testing.expectEqualStrings("=4*u", b.formula.source);
    try std.testing.expectEqualStrings("", b.formula.code);
    try std.testing.expectEqualStrings("w", b.target.field.name);
    try std.testing.expectEqual(@as(?f64, 2.5), b.applied);
}

test "an object nested in another file's object: saved there, referred to by number" {
    const al = std.testing.allocator;
    var arena: std.heap.ArenaAllocator = .init(al);
    defer arena.deinit();
    const aa = arena.allocator();
    const Pin = struct {
        pub const _class = .{ .name = "Pin" };
        x: i32 = 0,
        peer: model.Ref(@This()) = .{},
    };
    const Board = struct {
        pub const _class = .{ .name = "Board" };
        pins: []const model.Ref(Pin) = &.{},
    };
    const S = model.Static(.{ Board, Pin });
    var r: Registry = .{ .track = false };
    defer r.deinit(al);
    try S.register(&r);
    const a = try S.create(&r, aa, Board);
    const b = try S.create(&r, aa, Board);
    const pa = try S.create(&r, aa, Pin);
    const pb = try S.create(&r, aa, Pin);
    S.partAs(&r, Pin, pa).?.x = 3;
    S.partAs(&r, Pin, pb).?.x = 5;
    S.partAs(&r, Pin, pb).?.peer = .of(pa);
    S.partAs(&r, Pin, pa).?.peer = .of(pb);
    S.partAs(&r, Board, a).?.pins = try aa.dupe(model.Ref(Pin), &.{.of(pa)});
    S.partAs(&r, Board, b).?.pins = try aa.dupe(model.Ref(Pin), &.{.of(pb)});
    // The set: the boards 0 and 1, then their pins, each within its board.
    var outside: serial.Outside = .{};
    defer outside.deinit(al);
    try outside.put(al, a, 0);
    try outside.put(al, b, 1);
    try outside.putWithin(al, pa, 2, a);
    try outside.putWithin(al, pb, 3, b);
    var table: TypeTable = .{};
    defer table.deinit(al);
    var fa: std.Io.Writer.Allocating = .init(al);
    defer fa.deinit();
    var fb: std.Io.Writer.Allocating = .init(al);
    defer fb.deinit();
    try serial.writeWith(&r, al, &.{a}, &fa.writer, .{ .types = &table, .outside = &outside });
    try serial.writeWith(&r, al, &.{b}, &fb.writer, .{ .types = &table, .outside = &outside });
    var tf: std.Io.Writer.Allocating = .init(al);
    defer tf.deinit();
    try table.write(&r, al, &tf.writer);
    var types = try readTypes(al, tf.written());
    defer types.deinit();
    var later: serial.Later = .{};
    defer later.deinit(al);
    const ta = try serial.readWith(&r, aa, aa, fa.written(), .{ .types = &types, .later = &later, .later_al = al });
    const tb = try serial.readWith(&r, aa, aa, fb.written(), .{ .types = &types, .later = &later, .later_al = al });
    // Each file holds its board and its own pin.
    try std.testing.expectEqual(@as(usize, 2), ta.objects.len);
    try std.testing.expectEqual(@as(usize, 2), tb.objects.len);
    const ra = S.partAs(&r, Board, ta.roots[0]).?.pins[0].obj().?;
    const rb = S.partAs(&r, Board, tb.roots[0]).?.pins[0].obj().?;
    try later.resolve(&.{ ta.roots[0], tb.roots[0], ra, rb });
    try std.testing.expectEqual(@as(i32, 3), S.partAs(&r, Pin, ra).?.x);
    try std.testing.expectEqual(ra, S.partAs(&r, Pin, rb).?.peer.obj().?);
    try std.testing.expectEqual(rb, S.partAs(&r, Pin, ra).?.peer.obj().?);
}

test "a class the reader lacks: defined from the file's types, read and written back as itself" {
    const al = std.testing.allocator;
    var arena: std.heap.ArenaAllocator = .init(al);
    defer arena.deinit();
    const aa = arena.allocator();
    const Composite = struct {
        pub const _class = .{};
        name: []const u8 = "",
    };
    const Pt = struct { x: f64 = 0, y: f64 = 0 };
    const Mode = enum(u8) { inscribed, circumscribed };
    const Star = struct {
        pub const _class = .{ .extends = Composite };
        points: u32 = 5,
        r: f64 = 1,
        inner: ?f64 = null,
        mode: Mode = .inscribed,
        corners: []const Pt = &.{},
        label: ?[]const u8 = null,
        base: model.Ref(Composite) = .{},
        shape: union(enum) { none, round: f64, notched: struct { depth: f64 = 0, count: u16 = 0 } } = .none,
    };
    // The newer app: knows Star.
    var rn: Registry = .{ .track = false };
    defer rn.deinit(al);
    const N = model.Static(.{ Composite, Star });
    try N.register(&rn);
    const plain = try N.create(&rn, aa, Composite);
    N.partAs(&rn, Composite, plain).?.name = "plain";
    const o = try N.create(&rn, aa, Star);
    N.partAs(&rn, Composite, o).?.name = "star";
    const sp = N.partAs(&rn, Star, o).?;
    sp.* = .{ .points = 7, .r = 12.5, .inner = 4, .mode = .circumscribed, .corners = &.{ .{ .x = 1, .y = 2 }, .{ .x = 3, .y = 4 } }, .label = "S", .base = .of(plain), .shape = .{ .notched = .{ .depth = 0.5, .count = 3 } } };
    var f: std.Io.Writer.Allocating = .init(al);
    defer f.deinit();
    try write(&rn, al, &.{ o, plain }, &f.writer);

    // The older app: knows only Composite.
    var ro: Registry = .{ .track = false };
    defer ro.deinit(al);
    const O = model.Static(.{Composite});
    try O.register(&ro);
    const t = try serial.readWith(&ro, aa, aa, f.written(), .{ .types_al = al });
    const got = t.roots[0];
    try std.testing.expect(O.isA(&ro, got, Composite));
    try std.testing.expectEqualStrings("star", O.partAs(&ro, Composite, got).?.name);
    var nb: [64]u8 = undefined;
    try std.testing.expect(std.mem.endsWith(u8, ro.qualifiedName(got.type, &nb), "Star"));
    var g: std.Io.Writer.Allocating = .init(al);
    defer g.deinit();
    try write(&ro, al, t.roots, &g.writer);

    // Back in the newer app: as it was.
    const u = try serial.readWith(&rn, aa, aa, g.written(), .{});
    const b = N.partAs(&rn, Star, u.roots[0]).?;
    try std.testing.expectEqualStrings("star", N.partAs(&rn, Composite, u.roots[0]).?.name);
    try std.testing.expectEqual(@as(u32, 7), b.points);
    try std.testing.expectEqual(@as(f64, 12.5), b.r);
    try std.testing.expectEqual(@as(?f64, 4), b.inner);
    try std.testing.expectEqual(Mode.circumscribed, b.mode);
    try std.testing.expectEqual(@as(usize, 2), b.corners.len);
    try std.testing.expectEqual(@as(f64, 4), b.corners[1].y);
    try std.testing.expectEqualStrings("S", b.label.?);
    try std.testing.expectEqualStrings("plain", N.partAs(&rn, Composite, b.base.obj().?).?.name);
    try std.testing.expectEqual(@as(u16, 3), b.shape.notched.count);
    try std.testing.expectEqual(@as(f64, 0.5), b.shape.notched.depth);
}

test "a value held out of line (a pointer to one value): saved as itself, read into the data allocator" {
    const al = std.testing.allocator;
    var arena: std.heap.ArenaAllocator = .init(al);
    defer arena.deinit();
    const aa = arena.allocator();
    const Xf = struct { rotate: f64 = 0, skew_x: f64 = 0, scale: [2]f64 = .{ 1, 1 }, move: [2]f64 = .{ 0, 0 } };
    const Probe = struct {
        pub const _class = .{};
        name: []const u8 = "",
        xf: ?*const Xf = null,
        other: ?*const Xf = null,
    };
    var r: Registry = .{ .track = false };
    defer r.deinit(al);
    const S = model.Static(.{Probe});
    try S.register(&r);
    const o = try S.create(&r, aa, Probe);
    const xf: Xf = .{ .rotate = 30, .skew_x = 5, .scale = .{ 2, -1 }, .move = .{ 7, 8 } };
    S.partAs(&r, Probe, o).?.* = .{ .name = "p", .xf = &xf };
    var f: std.Io.Writer.Allocating = .init(al);
    defer f.deinit();
    try write(&r, al, &.{o}, &f.writer);
    const t = try serial.readWith(&r, aa, aa, f.written(), .{});
    const b = S.partAs(&r, Probe, t.roots[0]).?;
    try std.testing.expectEqual(@as(f64, 30), b.xf.?.rotate);
    try std.testing.expectEqual(@as(f64, -1), b.xf.?.scale[1]);
    try std.testing.expect(b.xf.? != &xf);
    try std.testing.expect(b.other == null);
    // JSON too.
    var j: std.Io.Writer.Allocating = .init(al);
    defer j.deinit();
    try serial.writeJson(&r, al, &.{o}, &j.writer);
    const tj = try serial.readWith(&r, aa, aa, j.written(), .{});
    try std.testing.expectEqual(@as(f64, 8), S.partAs(&r, Probe, tj.roots[0]).?.xf.?.move[1]);
}

test "one value written alone: objects it reaches with it, references by ID found again" {
    const al = std.testing.allocator;
    const S = model.Static(.{ Frame, Sketch });
    var r: Registry = .{ .track = false };
    defer r.deinit(al);
    try S.register(&r);
    var arena: std.heap.ArenaAllocator = .init(al);
    defer arena.deinit();
    const aa = arena.allocator();

    // `kept` outlives the file (an item the host gives IDs); `own` goes
    // with the value.
    const kept = try S.create(&r, aa, Sketch);
    S.partAs(&r, Space, kept).?.name = "kept";
    const own = try S.create(&r, aa, Sketch);
    S.partAs(&r, Space, own).?.name = "own";
    const Args = struct { []const u8, model.Ref(Space), ?model.Ref(Space), union(enum) { n: u32, s: []const u8 } };
    _ = try r.zigType(al, Args);
    const v: Args = .{ "named", .of(kept), .of(own), .{ .s = "text" } };

    const Host = struct {
        kept: Obj,
        fn idOf(ctx: *anyopaque, o: Obj) ?u128 {
            const h: *@This() = @ptrCast(@alignCast(ctx));
            return if (o.eql(h.kept)) 42 else null;
        }
        fn find(ctx: *anyopaque, target: TypeId, id: u128) ?Obj {
            const h: *@This() = @ptrCast(@alignCast(ctx));
            _ = target;
            return if (id == 42) h.kept else null;
        }
        fn shallow(ctx: *anyopaque, class: TypeId) bool {
            _ = ctx;
            _ = class;
            return true;
        }
    };
    var host: Host = .{ .kept = kept };
    // Every class described by name alone where only references reach it:
    // `own`'s (Sketch) is described whole, as an object is written.
    const ids: serial.RefIds = .{ .ctx = @ptrCast(&host), .idOf = Host.idOf, .find = Host.find, .shallow = Host.shallow };
    const bytes = try encodeValue(&r, al, r.idOf(Args).?, @ptrCast(&v), .{ .refs = &ids });
    defer al.free(bytes);

    // Read in another registry: by name, the kept object found by ID.
    var r2: Registry = .{ .track = false };
    defer r2.deinit(al);
    try S.register(&r2);
    _ = try r2.zigType(al, Args);
    const back = try decodeValue(Args, &r2, aa, aa, bytes, .{ .refs = &ids });
    try std.testing.expectEqualStrings("named", back[0]);
    try std.testing.expect(back[1].obj().?.eql(kept));
    const own2 = back[2].?.obj().?;
    try std.testing.expect(!own2.eql(own));
    try std.testing.expectEqualStrings("own", S.partAs(&r2, Space, own2).?.name);
    try std.testing.expectEqualStrings("text", back[3].s);

    // Only references by ID: their classes by name alone (no fields).
    const v2: Args = .{ "by id", .of(kept), null, .{ .n = 1 } };
    const bytes2 = try encodeValue(&r, al, r.idOf(Args).?, @ptrCast(&v2), .{ .refs = &ids });
    defer al.free(bytes2);
    try std.testing.expect(std.mem.indexOf(u8, bytes2, "back") == null);
    try std.testing.expect(std.mem.indexOf(u8, bytes, "back") != null);
    const back2 = try decodeValue(Args, &r2, aa, aa, bytes2, .{ .refs = &ids });
    try std.testing.expect(back2[1].obj().?.eql(kept));
    try std.testing.expectEqual(@as(u32, 1), back2[3].n);

    // Without the host: references by ID read as none.
    const bare = try decodeValue(Args, &r2, aa, aa, bytes, .{});
    try std.testing.expect(bare[1].obj() == null);

    var out: std.Io.Writer.Allocating = .init(al);
    defer out.deinit();
    try dump(al, bytes, null, &out.writer);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "0000000000000000000000000000002a") != null);
}

const Packed = struct {
    pub const _class = .{};
    const Fit = enum(u3) { loose, close, tight };
    const Bits = packed struct(u72) {
        pub const _fields = .{ .scratch = .unsaved };
        on: bool = false,
        up: bool = true,
        level: i5 = -3,
        scratch: u2 = 1,
        fit: Fit = .close,
        in: packed struct(u9) { a: bool = true, n: i8 = -1 } = .{},
        x: f32 = 1.5,
        rest: u19 = 7,
    };
    bits: Bits = .{},
    after: u32 = 5,
};

test "a packed struct's fields, saved each by its own bits" {
    const al = std.testing.allocator;
    const S = model.Static(.{Packed});
    var r = S.registry();
    r.track = false; // (copies are the arena's)
    defer r.deinit(al);
    var prng: std.Random.DefaultPrng = .init(1);
    const rnd = prng.random();
    for (0..200) |_| {
        const o = try S.create(&r, al, Packed);
        defer r.destroy(al, o);
        const v = r.partAs(Packed, o).?;
        v.bits = .{
            .on = rnd.boolean(),
            .up = rnd.boolean(),
            .level = rnd.int(i5),
            .fit = rnd.enumValue(Packed.Fit),
            .in = .{ .a = rnd.boolean(), .n = rnd.int(i8) },
            .x = @floatFromInt(rnd.int(i16)),
            .rest = rnd.int(u19),
        };
        const want = v.*;
        // What is not saved comes back as it starts.
        v.bits.scratch = 2;
        var arena: std.heap.ArenaAllocator = .init(al);
        defer arena.deinit();
        const aa = arena.allocator();

        var bin: std.Io.Writer.Allocating = .init(aa);
        try write(&r, aa, &.{o}, &bin.writer);
        const from_bin = try read(&r, al, aa, bin.written());
        defer from_bin.deinit(&r, al);
        try std.testing.expectEqual(want, r.partAs(Packed, from_bin.roots[0]).?.*);

        var json: std.Io.Writer.Allocating = .init(aa);
        try serial.writeJson(&r, aa, &.{o}, &json.writer);
        const from_json = try serial.read(&r, al, aa, json.written());
        defer from_json.deinit(&r, al);
        try std.testing.expectEqual(want, r.partAs(Packed, from_json.roots[0]).?.*);

        var c: @import("copy.zig").Copier = .init(&r, aa, al);
        defer c.deinit();
        const again = try c.object(o);
        try c.finish();
        try std.testing.expectEqual(want, r.partAs(Packed, again).?.*);
    }
}
