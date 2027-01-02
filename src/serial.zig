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
//! - **Type descriptors** (Mnemopyx, 2026-12-20). The file carries every
//!   type its values are made of (`"types"`): kind, fields by name and
//!   type, enum names, children by index, and each type's shape hash
//!   (`shapeHash`). Reading compares each struct's hash with its own: a
//!   struct written in another shape reads what still fits (a field
//!   whose type changed keeps its default), a field renamed is found by
//!   its old name (`_fields = .{ .x = .{ .was = "old" } }`), and the
//!   type's `_upgrade(self, old)` brings the rest over from the value as
//!   the file held it (`Old`). A file without descriptors (version 1) is
//!   taken as changed wherever it holds a field the type lacks.
//!
//! The text is JSON:
//!
//!     { "gom": 2, "roots": [0],
//!       "objects": [ { "class": "WorkArea",
//!                      "parts": { "Space": { "name": "Frame1" }, … } }, … ],
//!       "types": [ { "name": "WorkArea", "kind": "class", "extends": 1,
//!                    "part": 2, "hash": "…" }, … ] }

const std = @import("std");
const Allocator = std.mem.Allocator;
const model = @import("model.zig");
const Registry = model.Registry;
const Obj = model.Obj;
const RefSlot = model.RefSlot;
const TypeId = model.TypeId;
const identity = @import("identity.zig");
const Identity = identity.Identity;

/// 2: the file carries its type descriptors (`"types"`).
pub const version = 2;

pub const WriteError = std.Io.Writer.Error || Allocator.Error || error{
    /// An object whose class is stored as another: what is written is what
    /// `copy.Copier` makes of it (`.way = .store`).
    NotStored,
};

/// That nothing in `order` is to be stored as something else.
pub fn allStored(r: *const Registry, order: []const Obj) error{NotStored}!void {
    for (order) |o| if (r.get(o.type).?.type.class.stored != null) return error.NotStored;
}

/// Objects saved in other files of one set (an archive's entries), each
/// by its number in the set. A file written with it holds a reference to
/// one of them as that number, not the object: each object is saved once,
/// in its own file, however many files refer to it (Mnemopyx 2026-12-20:
/// "getting everything in the GOM tree to be legit serializable GOM
/// objects").
pub const Outside = struct {
    at: std.AutoHashMapUnmanaged(Obj, u32) = .empty,
    /// An object saved inside another's file (a nested element of it), by
    /// that file's root: written in that file, referred to by number from
    /// the others.
    owner: std.AutoHashMapUnmanaged(Obj, Obj) = .empty,

    pub fn deinit(o: *Outside, al: Allocator) void {
        o.at.deinit(al);
        o.owner.deinit(al);
    }

    /// Numbers `obj` as the set's object `n`.
    pub fn put(o: *Outside, al: Allocator, obj: Obj, n: u32) Allocator.Error!void {
        try o.at.put(al, obj, n);
    }

    /// Numbers `obj` as the set's object `n`, saved in the file whose
    /// root is `root`.
    pub fn putWithin(o: *Outside, al: Allocator, obj: Obj, n: u32, root: Obj) Allocator.Error!void {
        try o.at.put(al, obj, n);
        try o.owner.put(al, obj, root);
    }

    /// Whether `obj` is saved in another file than the one gathered in
    /// `index` (which holds its roots).
    fn away(o: *const Outside, obj: Obj, index: *const std.AutoHashMapUnmanaged(Obj, u32)) bool {
        if (!o.at.contains(obj) or index.contains(obj)) return false;
        if (o.owner.get(obj)) |root| return !index.contains(root);
        return true;
    }
};

/// References to objects in other files of the set, as read: each slot
/// and the number its object has in the set. Set once every file of the
/// set is read (`resolve`).
pub const Later = struct {
    list: std.ArrayList(Slot) = .empty,

    /// Fields that held an ID in the file and are references now (a
    /// file from before the change): each slot and that ID.
    ids: std.ArrayList(IdSlot) = .empty,

    /// The set's objects by number, where its files say their numbers
    /// (`numbered`; those before 26 Dec 2026 do not).
    objects: std.AutoHashMapUnmanaged(u32, Obj) = .empty,
    numbered: bool = false,

    pub const Slot = struct { slot: *RefSlot, n: u32 };
    /// `target`: the class the reference is to.
    pub const IdSlot = struct { slot: *RefSlot, id: u128, target: TypeId };

    pub fn deinit(l: *Later, al: Allocator) void {
        l.list.deinit(al);
        l.ids.deinit(al);
        l.objects.deinit(al);
    }

    /// Points every slot that held an ID at the object `find` gives for
    /// it (`find(ctx, class referred to, id)`: IDs may repeat across
    /// classes); one it finds none for stays none.
    pub fn resolveIds(l: *const Later, ctx: anytype, comptime find: fn (@TypeOf(ctx), TypeId, u128) ?Obj) void {
        for (l.ids.items) |x| x.slot.set(find(ctx, x.target, x.id));
    }

    /// Points every slot at its object: `objects[n]`, the set's object
    /// `n`, unless its files say (`numbered`). A number past them, or one
    /// with no object, is a bad file.
    pub fn resolve(l: *const Later, objects: []const ?Obj) error{BadFile}!void {
        for (l.list.items) |x| {
            if (l.numbered) {
                x.slot.set(l.objects.get(x.n) orelse return error.BadFile);
                continue;
            }
            if (x.n >= objects.len) return error.BadFile;
            x.slot.set(objects[x.n] orelse return error.BadFile);
        }
    }
};

pub const WriteOptions = struct {
    /// Binary: objects saved in other files of the set; references to
    /// them are written by number (`Outside`).
    outside: ?*const Outside = null,
    /// Records the ID of each object that has one in this table.
    identity: ?*const Identity = null,
    /// Binary: the type descriptors go into this table, shared by several
    /// files (an archive's entries), not into the file.
    types: ?*binary.TypeTable = null,
    /// Binary: references this gives an ID for are written as that ID,
    /// not followed (objects that outlive the file, such as the items an
    /// action names: `binary.writeValueFile`).
    refs: ?*const RefIds = null,
    /// Binary: what reading these objects kept (`ReadOptions.kept`),
    /// written back with them.
    kept: ?*const Kept = null,
};

/// References by ID, outside a tree: `idOf` gives an object's ID (null:
/// the object is written into the file, as usual); `find` the object of
/// class `target` (or one extending it) with ID `id` (null: none).
pub const RefIds = struct {
    ctx: *anyopaque,
    idOf: *const fn (ctx: *anyopaque, obj: Obj) ?u128,
    find: *const fn (ctx: *anyopaque, target: TypeId, id: u128) ?Obj,
    /// Classes whose objects are always written by ID: where only
    /// references reach them, described by name alone (their fields not
    /// in the file's type table). Null: none.
    shallow: ?*const fn (ctx: *anyopaque, class: TypeId) bool = null,
};

pub const ReadOptions = struct {
    /// Binary: where references to objects in other files of the set go,
    /// to be set once they are all read (`Later.resolve`). A file with
    /// such references read without it is a bad file.
    later: ?*Later = null,
    /// The allocator `later` grows by.
    later_al: ?Allocator = null,
    /// Gives each object read with an ID that ID in this table.
    identity: ?*Identity = null,
    /// Binary: the shared type table a file written with one needs
    /// (`binary.readTypes`).
    types: ?*const binary.Types = null,
    /// Binary: the allocator the registry was made with (`Registry.deinit`
    /// is given), for classes the file names that the registry lacks,
    /// defined from the file's type table; null: the objects' allocator.
    types_al: ?Allocator = null,
    /// Binary: where references written by ID are looked up; none: they
    /// are read as none.
    refs: ?*const RefIds = null,
    /// Binary: where what this program does not know goes, to be written
    /// back (`WriteOptions.kept`); none: it is passed over.
    kept: ?*Kept = null,
    /// The allocator `kept` grows by (an arena suits); null: the data's.
    kept_al: ?Allocator = null,
};

/// Writes the objects reachable from `roots` (through `Ref`s) to `w`.
/// As binary (`binary.zig`, Mnemopyx 2026-12-20: files are binary,
/// JSON is the readable form).
pub const write = binary.write;
pub const writeWith = binary.writeWith;
pub const binary = @import("binary.zig");
pub const kept = @import("kept.zig");
pub const Kept = kept.Kept;

/// The readable form: JSON.
pub fn writeJson(r: *const Registry, al: Allocator, roots: []const Obj, w: *std.Io.Writer) WriteError!void {
    return writeJsonWith(r, al, roots, w, .{});
}

/// Every object reachable from `roots` through `Ref`s, each once,
/// breadth-first (the roots first), and each one's place.
pub fn gather(r: *const Registry, al: Allocator, roots: []const Obj, order: *std.ArrayList(Obj), index: *std.AutoHashMapUnmanaged(Obj, u32)) Allocator.Error!void {
    return gatherWith(r, al, roots, order, index, null);
}

/// `gather`, stopping at objects saved in other files of the set
/// (`outside`; the roots are always gathered).
pub fn gatherWith(r: *const Registry, al: Allocator, roots: []const Obj, order: *std.ArrayList(Obj), index: *std.AutoHashMapUnmanaged(Obj, u32), outside: ?*const Outside) Allocator.Error!void {
    return gatherKept(r, al, roots, order, index, outside, null);
}

/// `gatherWith`, through what was kept of the objects too.
pub fn gatherKept(r: *const Registry, al: Allocator, roots: []const Obj, order: *std.ArrayList(Obj), index: *std.AutoHashMapUnmanaged(Obj, u32), outside: ?*const Outside, more: ?*const Kept) Allocator.Error!void {
    for (roots) |o| try reach(r, al, o, order, index);
    var i: usize = 0;
    while (i < order.items.len) : (i += 1) {
        const C = struct {
            al: Allocator,
            r: *const Registry,
            order: *std.ArrayList(Obj),
            index: *std.AutoHashMapUnmanaged(Obj, u32),
            outside: ?*const Outside,
            err: ?Allocator.Error = null,
            fn ofKept(c: *@This(), x: *kept.Blob.Ref) void {
                const to = x.slot.get() orelse return;
                if (x.listed) if (c.outside) |os| if (!os.at.contains(to)) return;
                c.f(to);
            }
            fn f(c: *@This(), to: Obj) void {
                if (c.err != null) return;
                if (c.outside) |os| if (os.away(to, c.index)) return;
                reach(c.r, c.al, to, c.order, c.index) catch |e| {
                    c.err = e;
                };
            }
        };
        var c: C = .{ .al = al, .r = r, .order = order, .index = index, .outside = outside };
        r.eachSavedRef(order.items[i], &c, C.f);
        if (more) |k| k.eachRef(order.items[i], &c, C.ofKept);
        if (c.err) |e| return e;
    }
}

/// `writeJson`, with options (the identity layer's IDs).
pub fn writeJsonWith(r: *const Registry, al: Allocator, roots: []const Obj, w: *std.Io.Writer, opts: WriteOptions) WriteError!void {
    var order: std.ArrayList(Obj) = .empty;
    defer order.deinit(al);
    var index: std.AutoHashMapUnmanaged(Obj, u32) = .empty;
    defer index.deinit(al);
    for (roots) |o| try reach(r, al, o, &order, &index);
    // Breadth-first: each object's references join the end of the list.
    var i: usize = 0;
    while (i < order.items.len) : (i += 1) {
        const C = struct {
            al: Allocator,
            r: *const Registry,
            order: *std.ArrayList(Obj),
            index: *std.AutoHashMapUnmanaged(Obj, u32),
            err: ?Allocator.Error = null,
            fn f(c: *@This(), to: Obj) void {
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
            const p = o.bytes();
            try s.objectField(r.qualifiedName(lv, &nb));
            try writeValue(r, &s, seen, c.part, @ptrCast(p + c.part_offset));
        }
        try s.endObject();
        try s.endObject();
    }
    try s.endArray();
    try allStored(r, order.items);
    // Every type the objects' values are made of, described (Mnemopyx,
    // 2026-12-20: "The new type descriptors should be serialized into the
    // file"): the file says what shape it was written in.
    try s.objectField("types");
    try writeTypes(r, al, &s, order.items);
    try s.endObject();
}

/// The types of `objects`' classes and every type their values are made
/// of, each once: `{ "name", "kind", …, "hash" }`, children by index in
/// this list. `hash` is the type's shape (`shapeHash`): a reader compares
/// it with its own to tell a type changed.
fn writeTypes(r: *const Registry, al: Allocator, s: *std.json.Stringify, objects: []const Obj) WriteError!void {
    var list: std.ArrayList(TypeId) = .empty;
    defer list.deinit(al);
    var at: std.AutoHashMapUnmanaged(TypeId, u32) = .empty;
    defer at.deinit(al);
    for (objects) |o| try collect(r, al, o.type, &list, &at);
    try s.beginArray();
    var nb: [256]u8 = undefined;
    for (list.items) |t| {
        const inf = r.get(t).?;
        try s.beginObject();
        try s.objectField("name");
        try s.write(if (inf.type == .class) r.qualifiedName(t, &nb) else inf.name);
        try s.objectField("kind");
        try s.write(@tagName(inf.type));
        switch (inf.type) {
            .int => |i| {
                try s.objectField("signed");
                try s.write(i.signedness == .signed);
                try s.objectField("bits");
                try s.write(i.bits);
            },
            .float => |fl| {
                const bits = fl.bits;
                try s.objectField("bits");
                try s.write(bits);
            },
            .@"enum" => |e| {
                try s.objectField("tag");
                try s.write(at.get(e.tag_type).?);
                try s.objectField("names");
                try s.write(e.field_names);
                try s.objectField("values");
                try s.write(e.field_values);
            },
            .@"struct" => |st| {
                if (st.list) {
                    try s.objectField("list");
                    try s.write(true);
                }
                try s.objectField("fields");
                try s.beginArray();
                for (st.fields) |f| {
                    // Only what the file holds.
                    if (f.notes.unsaved or !writable(r, f.type)) continue;
                    try s.beginObject();
                    try s.objectField("name");
                    try s.write(f.name);
                    try s.objectField("type");
                    try s.write(at.get(f.type).?);
                    if (f.notes.was.len > 0) {
                        try s.objectField("was");
                        try s.write(f.notes.was);
                    }
                    try s.endObject();
                }
                try s.endArray();
            },
            .@"union" => |u| {
                if (u.tag_type != .none) {
                    try s.objectField("tag");
                    try s.write(at.get(u.tag_type).?);
                }
                try s.objectField("fields");
                try s.beginArray();
                for (u.fields) |f| {
                    try s.beginObject();
                    try s.objectField("name");
                    try s.write(f.name);
                    try s.objectField("type");
                    try s.write(at.get(f.type).?);
                    try s.endObject();
                }
                try s.endArray();
            },
            .optional => |o| {
                try s.objectField("child");
                try s.write(at.get(o.child).?);
            },
            .array => |a| {
                try s.objectField("child");
                try s.write(at.get(a.child).?);
                try s.objectField("len");
                try s.write(a.len);
            },
            .pointer => |p| {
                try s.objectField("size");
                try s.write(@tagName(p.size));
                try s.objectField("child");
                if (p.child == .none) try s.write(null) else try s.write(at.get(p.child).?);
            },
            .ref => |target| {
                try s.objectField("target");
                try s.write(at.get(target).?);
            },
            .class => |c| {
                try s.objectField("extends");
                if (c.parent == .none) try s.write(null) else try s.write(at.get(c.parent).?);
                try s.objectField("part");
                try s.write(at.get(c.part).?);
            },
            else => {},
        }
        if (inf.codec) |cd| {
            try s.objectField("codec");
            try s.write(at.get(cd.file).?);
        }
        try s.objectField("hash");
        try s.print("\"{x:0>16}\"", .{shapeHash(r, t)});
        try s.endObject();
    }
    try s.endArray();
}

pub fn collect(r: *const Registry, al: Allocator, t: TypeId, list: *std.ArrayList(TypeId), at: *std.AutoHashMapUnmanaged(TypeId, u32)) Allocator.Error!void {
    return collectWith(r, al, t, list, at, null);
}

/// `collect`, the classes `refs.shallow` names described by name alone
/// where only references reach them (their objects written by ID).
pub fn collectWith(r: *const Registry, al: Allocator, t: TypeId, list: *std.ArrayList(TypeId), at: *std.AutoHashMapUnmanaged(TypeId, u32), refs: ?*const RefIds) Allocator.Error!void {
    if (t == .none) return;
    const g = try at.getOrPut(al, t);
    if (g.found_existing) {
        // A class described by name alone so far, reached itself now:
        // described whole.
        const inf = r.get(t).?;
        if (inf.type == .class and !at.contains(inf.type.class.part)) {
            try collectWith(r, al, inf.type.class.parent, list, at, refs);
            try collectWith(r, al, inf.type.class.part, list, at, refs);
        }
        return;
    }
    g.value_ptr.* = @intCast(list.items.len);
    try list.append(al, t);
    const inf = r.get(t).?;
    if (inf.codec) |cd| try collectWith(r, al, cd.file, list, at, refs);
    switch (inf.type) {
        .@"enum" => |e| try collectWith(r, al, e.tag_type, list, at, refs),
        .@"struct" => |st| for (st.fields) |f| {
            if (!f.notes.unsaved and writable(r, f.type)) try collectWith(r, al, f.type, list, at, refs);
        },
        .@"union" => |u| {
            try collectWith(r, al, u.tag_type, list, at, refs);
            for (u.fields) |f| try collectWith(r, al, f.type, list, at, refs);
        },
        .optional => |o| try collectWith(r, al, o.child, list, at, refs),
        .array => |a| try collectWith(r, al, a.child, list, at, refs),
        .pointer => |p| try collectWith(r, al, p.child, list, at, refs),
        .ref => |to| {
            const target = r.storedOf(to);
            if (refs) |x| if (x.shallow) |sh| if (sh(x.ctx, to)) {
                const tg = try at.getOrPut(al, target);
                if (!tg.found_existing) {
                    tg.value_ptr.* = @intCast(list.items.len);
                    try list.append(al, target);
                }
                return;
            };
            try collectWith(r, al, target, list, at, refs);
        },
        .@"fn" => |sg| {
            for (sg.param_types) |p| try collectWith(r, al, p, list, at, refs);
            try collectWith(r, al, sg.return_type, list, at, refs);
        },
        .function => |sg| try collectWith(r, al, sg, list, at, refs),
        .class => |c| {
            try collectWith(r, al, c.parent, list, at, refs);
            try collectWith(r, al, c.part, list, at, refs);
        },
        else => {},
    }
}

/// A type's shape: its kind and what a file holds of it (fields by name
/// and type, enum names, sizes), the types it is made of by their own
/// shape where they have no name of their own (an optional, a slice, an
/// array) and by name where they do (a struct, union, enum or class, each
/// compared on its own). Equal in two type tables: read the same way.
pub fn shapeHash(r: *const Registry, t: TypeId) u64 {
    var h = std.hash.Wyhash.init(0);
    shapeInto(r, t, &h, true);
    return h.final();
}

fn shapeInto(r: *const Registry, t: TypeId, h: *std.hash.Wyhash, top: bool) void {
    if (t == .none) return h.update("none");
    const inf = r.get(t).?;
    h.update(@tagName(inf.type));
    const named = switch (inf.type) {
        .@"struct", .@"union", .@"enum", .class => true,
        else => false,
    };
    if (named and !top) {
        var nb: [256]u8 = undefined;
        h.update(if (inf.type == .class) r.qualifiedName(t, &nb) else inf.name);
        return;
    }
    switch (inf.type) {
        .int => |i| h.update(std.mem.asBytes(&[2]u16{ @backingInt(i.signedness), i.bits })),
        .float => |fl| h.update(std.mem.asBytes(&fl.bits)),
        .@"enum" => |e| {
            shapeInto(r, e.tag_type, h, false);
            for (e.field_names, e.field_values) |n, v| {
                h.update(n);
                h.update(std.mem.asBytes(&v));
            }
        },
        .@"struct" => |st| {
            h.update(if (st.list) "list" else "fields");
            for (st.fields) |f| {
                if (f.notes.unsaved or !writable(r, f.type)) continue;
                h.update(f.name);
                shapeInto(r, f.type, h, false);
            }
        },
        .@"union" => |u| for (u.fields) |f| {
            h.update(f.name);
            shapeInto(r, f.type, h, false);
        },
        .optional => |o| shapeInto(r, o.child, h, false),
        .array => |a| {
            h.update(std.mem.asBytes(&a.len));
            shapeInto(r, a.child, h, false);
        },
        .pointer => |p| {
            h.update(@tagName(p.size));
            shapeInto(r, p.child, h, false);
        },
        .ref => |target| shapeInto(r, r.storedOf(target), h, false),
        // A function's type: its parameters and result by shape (named
        // types by name), so code compiled elsewhere hashes it the same.
        .@"fn" => |g| {
            var n: [4]u8 = undefined;
            std.mem.writeInt(u32, &n, @intCast(g.param_types.len), .little);
            h.update(&n);
            for (g.param_types) |p| shapeInto(r, p, h, false);
            // Not whether it may fail: every call through a thunk may
            // (`Fn.call` returns an error union), so a function that never
            // fails fits where one that may is expected, and the other way.
            h.update("->");
            shapeInto(r, g.return_type, h, false);
        },
        .function => |g| shapeInto(r, g, h, false),
        .class => |c| {
            shapeInto(r, c.parent, h, false);
            shapeInto(r, c.part, h, false);
        },
        else => {},
    }
    if (inf.codec) |cd| shapeInto(r, cd.file, h, false);
}

pub fn reach(r: *const Registry, al: Allocator, o: Obj, order: *std.ArrayList(Obj), index: *std.AutoHashMapUnmanaged(Obj, u32)) Allocator.Error!void {
    _ = r;
    const g = try index.getOrPut(al, o);
    if (g.found_existing) return;
    g.value_ptr.* = @intCast(order.items.len);
    try order.append(al, o);
}

/// Whether a value of `t` is written at all.
pub fn writable(r: *const Registry, t: TypeId) bool {
    return switch (r.get(t).?.type) {
        .void, .namespace, .@"opaque", .class, .interface, .@"fn", .function => false,
        .pointer => |p| p.child != .none and (p.size == .slice or (p.size == .one and p.attrs.@"const" and r.get(p.child).?.type != .class and !r.get(p.child).?.is_part)) and writable(r, p.child),
        .@"union" => |u| u.reachable(),
        .optional => |o| (o.some != null or o.payload_size != 0) and writable(r, o.child),
        .array => |a| writable(r, a.child),
        else => true,
    };
}

/// The objects written and to write: reached through the type table
/// first; a reference found only while writing (inside a value saved in a
/// form of its own: a codec) joins the end.
pub const Seen = struct {
    al: Allocator,
    order: *std.ArrayList(Obj),
    index: *std.AutoHashMapUnmanaged(Obj, u32),
    outside: ?*const Outside = null,
    refs: ?*const RefIds = null,
    /// Binary: where what was kept goes (none: nothing was).
    put: ?*binary.Put = null,
    /// Binary: every reference as none (values compared, not written).
    blank: bool = false,

    /// Object `o`'s number in the set, if it is saved in another file.
    pub fn elsewhere(x: Seen, o: Obj) ?u32 {
        const os = x.outside orelse return null;
        if (!os.away(o, x.index)) return null;
        return os.at.get(o);
    }

    pub fn get(x: Seen, o: Obj) Allocator.Error!u32 {
        const g = try x.index.getOrPut(x.al, o);
        if (!g.found_existing) {
            g.value_ptr.* = @intCast(x.order.items.len);
            try x.order.append(x.al, o);
        }
        return g.value_ptr.*;
    }
};

noinline fn writePacked(r: *const Registry, s: *std.json.Stringify, index: Seen, st: model.Struct, f: model.Field, from: [*]const u8) WriteError!void {
    var l: Registry.Loose = undefined;
    return writeValue(r, s, index, f.type, l.take(r, st, f, from));
}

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
        .float => |fl| try writeFloat(s, readFloat(bytes, fl.bits)),
        .@"enum" => |e| {
            const tag = r.get(e.tag_type).?;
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
            // What of it is saved (`_saved`): a copy, written instead.
            var arena: ?std.heap.ArenaAllocator = null;
            defer if (arena) |*x| x.deinit();
            const from: [*]u8 = if (st.saved) |sv| blk: {
                arena = .init(std.heap.page_allocator);
                const tmp = arena.?.allocator().rawAlloc(@max(1, inf.size), inf.alignment, @returnAddress()) orelse return error.OutOfMemory;
                sv(ptr, @ptrCast(tmp));
                break :blk tmp;
            } else bytes;
            try s.beginObject();
            for (st.fields) |f| {
                if (f.notes.unsaved or !writable(r, f.type)) continue;
                try s.objectField(f.name);
                if (st.layout == .@"packed") try writePacked(r, s, index, st, f, from) else try writeValue(r, s, index, f.type, @ptrCast(from + f.offset));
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
            // One value (a transform held out of line): written as itself.
            if (p.size == .one) {
                const one: *const *anyopaque = @ptrCast(@alignCast(ptr));
                return writeValue(r, s, index, p.child, one.*);
            }
            const sl: *const []u8 = @ptrCast(@alignCast(ptr));
            const ci = r.get(p.child).?;
            if (ci.type == .int and ci.size == 1) return writeBytes(s, sl.ptr[0..sl.len]);
            try s.beginArray();
            for (0..sl.len) |k| try writeValue(r, s, index, p.child, @ptrCast(sl.ptr + k * ci.size));
            try s.endArray();
        },
        .optional => |o| if (o.get(ptr)) |pl| try writeValue(r, s, index, o.child, pl) else try s.write(null),
        .@"union" => |u| {
            const fd = u.fields[u.active(ptr)];
            try s.beginObject();
            try s.objectField(fd.name);
            if (writable(r, fd.type)) try writeValue(r, s, index, fd.type, u.payload(ptr)) else try s.write(null);
            try s.endObject();
        },
        .ref => {
            const p: *const RefSlot = @ptrCast(@alignCast(ptr));
            if (p.get()) |to| try s.write(try index.get(to)) else try s.write(null);
        },
        else => try s.write(null),
    }
}

pub fn loadInt(b: []const u8, i: model.Int) i129 {
    // The value in memory, in the host's byte order (its whole size: a
    // u24 takes four bytes).
    const raw = std.mem.readVarInt(u128, b, native);
    const bits: u8 = @intCast(@min(i.bits, 128));
    if (bits == 0) return 0;
    const masked: u128 = if (bits == 128) raw else raw & ((@as(u128, 1) << @intCast(bits)) - 1);
    if (i.signedness == .signed and bits > 0 and (masked >> @intCast(bits - 1)) & 1 == 1) {
        return @as(i129, masked) - (@as(i129, 1) << @intCast(bits));
    }
    return masked;
}

pub fn storeInt(b: []u8, v: i129) void {
    const raw: u128 = @truncate(@as(u129, @bitCast(v)));
    var buf: [16]u8 = undefined;
    std.mem.writeInt(u128, &buf, raw, native);
    // Its low bytes, where the host keeps them.
    if (native == .little) @memcpy(b, buf[0..b.len]) else @memcpy(b, buf[16 - b.len ..]);
}

const native = @import("builtin").cpu.arch.endian();

fn writeInt(s: *std.json.Stringify, b: []const u8, i: model.Int) std.Io.Writer.Error!void {
    if (b.len > 16) return s.write(null);
    try s.print("{d}", .{loadInt(b, i)});
}

/// A float as JSON: a number that reads back bit for bit; what JSON has
/// no number for as a string ("nan", "inf", "-inf"), and negative zero as
/// "-0.0" (a bare -0 reads as the integer 0).
fn writeFloat(s: *std.json.Stringify, v: f64) WriteError!void {
    if (std.math.isNan(v)) return s.write("nan");
    if (std.math.isInf(v)) return s.write(if (v > 0) "inf" else "-inf");
    if (v == 0 and std.math.signbit(v)) return s.print("-0.0", .{});
    return s.write(v);
}

fn floatOf(v: std.json.Value) ReadError!f64 {
    return switch (v) {
        .float => |f| f,
        .integer => |n| @floatFromInt(n),
        .number_string => |x| std.fmt.parseFloat(f64, x) catch error.BadFile,
        .string => |x| if (std.mem.eql(u8, x, "nan")) std.math.nan(f64) else if (std.mem.eql(u8, x, "inf")) std.math.inf(f64) else if (std.mem.eql(u8, x, "-inf")) -std.math.inf(f64) else error.BadFile,
        else => error.BadFile,
    };
}

/// Bytes as a string when they are UTF-8 text, else as `{ "base64": … }`
/// (an image's, a font's).
fn writeBytes(s: *std.json.Stringify, b: []const u8) WriteError!void {
    if (std.unicode.utf8ValidateSlice(b)) return s.write(b);
    const enc = std.base64.standard.Encoder;
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const out = try arena.allocator().alloc(u8, enc.calcSize(b.len));
    try s.beginObject();
    try s.objectField("base64");
    try s.write(enc.encode(out, b));
    try s.endObject();
}

pub fn readFloat(b: [*]const u8, bits: u16) f64 {
    return switch (bits) {
        16 => @floatCast(@as(*align(1) const f16, @ptrCast(b)).*),
        32 => @floatCast(@as(*align(1) const f32, @ptrCast(b)).*),
        64 => @as(*align(1) const f64, @ptrCast(b)).*,
        80 => @floatCast(@as(*align(1) const f80, @ptrCast(b)).*),
        else => @floatCast(@as(*align(1) const f128, @ptrCast(b)).*),
    };
}

pub fn storeFloat(b: [*]u8, bits: u16, v: f64) void {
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
    objects: []Obj,
    roots: []Obj,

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
    if (binary.isBinary(text)) return binary.readWith(r, al, data, text, opts) catch |e| switch (e) {
        error.Truncated => error.BadFile,
        else => |x| x,
    };
    var arena: std.heap.ArenaAllocator = .init(al);
    defer arena.deinit();
    const doc = try std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), text, .{});
    const top = switch (doc) {
        .object => |o| o,
        else => return error.BadFile,
    };
    const objs = (top.get("objects") orelse return error.BadFile).array.items;
    const out = try al.alloc(Obj, objs.len);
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
        const t = classOfName(r, cls.string) orelse return error.UnknownClass;
        out[made] = try r.create(al, t);
        made += 1;
        if (opts.identity) |ids| if (o.get("id")) |iv| {
            const id = if (iv == .string) identity.Id.parse(iv.string) orelse return error.BadFile else return error.BadFile;
            try ids.assign(al, out[made - 1], id);
        };
    }
    var files: FileTypes = .{};
    defer files.deinit(al);
    if (top.get("types")) |tv| try files.load(al, tv);
    const ctx: Ctx = .{ .r = r, .data = data, .objects = out, .files = if (top.get("types") != null) &files else null };
    var nb: [256]u8 = undefined;
    for (objs, out) |ov, obj| {
        const parts = (ov.object.get("parts") orelse continue);
        if (parts != .object) return error.BadFile;
        var cb: [32]TypeId = undefined;
        for (r.chain(obj.type, &cb)) |lv| {
            const pv = parts.object.get(r.qualifiedName(lv, &nb)) orelse continue;
            const c = r.get(lv).?.type.class;
            const p = obj.bytes();
            try ctx.readValue(c.part, @ptrCast(p + c.part_offset), pv);
        }
    }
    const rv = (top.get("roots") orelse return error.BadFile).array.items;
    const roots = try al.alloc(Obj, rv.len);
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

/// The class a file calls `name`: that name's, or one that had it once
/// (`Class.was`).
pub fn classOfName(r: *const Registry, name: []const u8) ?TypeId {
    if (byQualifiedName(r, name)) |t| return t;
    for (0..r.count()) |i| {
        const inf = r.get(@fromBackingInt(@intCast(i))).?;
        if (inf.type != .class or inf.type.class.was.len == 0) continue;
        if (std.mem.eql(u8, inf.type.class.was, name)) return @fromBackingInt(@intCast(i));
    }
    return null;
}

/// The type descriptors a file carries (`"types"`): each named type's
/// shape hash, by kind and name.
const FileTypes = struct {
    hashes: std.StringHashMapUnmanaged(?u64) = .empty,
    keys: std.ArrayList([]u8) = .empty,

    fn deinit(f: *FileTypes, al: Allocator) void {
        for (f.keys.items) |k| al.free(k);
        f.keys.deinit(al);
        f.hashes.deinit(al);
    }

    fn load(f: *FileTypes, al: Allocator, v: std.json.Value) ReadError!void {
        if (v != .array) return error.BadFile;
        for (v.array.items) |d| {
            if (d != .object) return error.BadFile;
            const name = d.object.get("name") orelse continue;
            const kind = d.object.get("kind") orelse continue;
            const hv = d.object.get("hash") orelse continue;
            if (name != .string or kind != .string or hv != .string) return error.BadFile;
            const h = std.fmt.parseInt(u64, hv.string, 16) catch return error.BadFile;
            const key = try std.fmt.allocPrint(al, "{s}:{s}", .{ kind.string, name.string });
            const g = try f.hashes.getOrPut(al, key);
            if (g.found_existing) {
                al.free(key);
                // Two types of one name: which one a value is cannot be
                // told; taken as unchanged.
                if (g.value_ptr.* != h) g.value_ptr.* = null;
            } else {
                try f.keys.append(al, key);
                g.value_ptr.* = h;
            }
        }
    }

    /// Whether struct `t` was written in another shape than it has now.
    fn changed(f: *const FileTypes, r: *const Registry, t: TypeId) bool {
        var kb: [300]u8 = undefined;
        const key = std.fmt.bufPrint(&kb, "struct:{s}", .{r.get(t).?.name}) catch return false;
        const h = f.hashes.get(key) orelse return true;
        return (h orelse return false) != shapeHash(r, t);
    }
};

/// A value as an older file held it, for a type's `_upgrade`: its fields
/// by name as the file wrote them (JSON values).
pub const Old = struct {
    fields: *const std.json.ObjectMap,
    /// Where what the upgrade keeps is made (the data allocator).
    data: Allocator,
    /// The fields asked for: what the upgrade takes into the value is not
    /// also kept as unknown (`ReadOptions.kept`).
    taken: ?*std.StringHashMapUnmanaged(void) = null,
    scratch: ?Allocator = null,

    pub fn get(o: *const Old, name: []const u8) ?std.json.Value {
        if (o.taken) |t| t.put(o.scratch.?, name, {}) catch {};
        return o.fields.get(name);
    }

    /// Field `name` if the file held it as a string, copied into `data`.
    pub fn string(o: *const Old, name: []const u8) Allocator.Error!?[]const u8 {
        const v = o.get(name) orelse return null;
        return if (v == .string) try o.data.dupe(u8, v.string) else null;
    }
};

const Ctx = struct {
    r: *Registry,
    data: Allocator,
    objects: []Obj,
    /// The file's type descriptors (null: a file written before they were).
    files: ?*const FileTypes = null,

    /// Whether struct `t`'s value `v` was written in another shape: by
    /// the file's descriptors, else (an older file) by a field the type
    /// does not have.
    fn changed(c: Ctx, t: TypeId, st: model.Struct, v: *const std.json.ObjectMap) bool {
        if (c.files) |f| return f.changed(c.r, t);
        var it = v.iterator();
        while (it.next()) |e| {
            for (st.fields) |fd| {
                if (std.mem.eql(u8, fd.name, e.key_ptr.*) or std.mem.eql(u8, fd.notes.was, e.key_ptr.*)) break;
            } else return true;
        }
        return false;
    }

    /// A value about to be read: its type's defaults where it has them
    /// (fields the file lacks, or never saved, keep them), else zeros.
    fn initValue(c: Ctx, t: TypeId, ptr: *anyopaque) void {
        initValueOf(c.r, t, ptr);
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

    noinline fn readPacked(c: Ctx, st: model.Struct, f: model.Field, bytes: [*]u8, v: std.json.Value) ReadError!void {
        var l: Registry.Loose = undefined;
        try c.readValue(f.type, l.take(c.r, st, f, bytes), v);
        l.put(c.r, st, f, bytes);
    }

    fn readValue(c: Ctx, t: TypeId, ptr: *anyopaque, v: std.json.Value) ReadError!void {
        const r = c.r;
        const inf = r.get(t).?;
        const bytes: [*]u8 = @ptrCast(ptr);
        if (inf.codec) |cd| {
            // A bare number where the type was a plain float before.
            if (cd.from_number) |num| switch (v) {
                .integer, .float, .number_string => {
                    num(try floatOf(v), ptr);
                    return;
                },
                else => {},
            };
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
            .float => |fl| storeFloat(bytes, fl.bits, try floatOf(v)),
            .@"enum" => |e| {
                const tag = r.get(e.tag_type).?;
                const n: i129 = switch (v) {
                    .string => |s| for (e.field_names, e.field_values) |nm, x| {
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
                const reshaped = c.changed(t, st, &v.object);
                for (st.fields) |f| {
                    if (f.notes.unsaved) continue;
                    const fv = v.object.get(f.name) orelse
                        (if (f.notes.was.len > 0) v.object.get(f.notes.was) else null) orelse continue;
                    if (st.layout == .@"packed") {
                        try c.readPacked(st, f, bytes, fv);
                        continue;
                    }
                    // A value the file has starts from its type's
                    // defaults (not whatever the field held: a part's
                    // field may be `undefined` by default).
                    c.initValue(f.type, @ptrCast(bytes + f.offset));
                    c.readValue(f.type, @ptrCast(bytes + f.offset), fv) catch |e| {
                        // A field whose type changed since: its default,
                        // for the upgrade to fill.
                        if (!(reshaped and e == error.BadFile)) return e;
                        c.initValue(f.type, @ptrCast(bytes + f.offset));
                    };
                }
                if (reshaped) if (st.upgrade) |up| {
                    const old: Old = .{ .fields = &v.object, .data = c.data };
                    up(ptr, &old) catch |e| return if (e == error.OutOfMemory) error.OutOfMemory else error.BadFile;
                };
            },
            .array => |a| {
                if (v != .array) return error.BadFile;
                const sz = r.get(a.child).?.size;
                for (v.array.items[0..@min(a.len, v.array.items.len)], 0..) |x, k|
                    try c.readValue(a.child, @ptrCast(bytes + k * sz), x);
            },
            .pointer => |p| {
                if (p.child == .none) return;
                if (p.size == .one) {
                    const ci = r.get(p.child).?;
                    const mem = c.data.rawAlloc(@max(1, ci.size), ci.alignment, @returnAddress()) orelse return error.OutOfMemory;
                    c.initValue(p.child, mem);
                    try c.readValue(p.child, mem, v);
                    const one: **anyopaque = @ptrCast(@alignCast(ptr));
                    one.* = mem;
                    return;
                }
                if (p.size != .slice) return;
                const ci = r.get(p.child).?;
                const sl: *[]u8 = @ptrCast(@alignCast(ptr));
                if (v == .string and ci.type == .int and ci.size == 1) {
                    const m = try c.data.dupe(u8, v.string);
                    sl.* = m;
                    return;
                }
                if (v == .object and ci.type == .int and ci.size == 1) {
                    const b64 = v.object.get("base64") orelse return error.BadFile;
                    if (b64 != .string) return error.BadFile;
                    const dec = std.base64.standard.Decoder;
                    const n = dec.calcSizeForSlice(b64.string) catch return error.BadFile;
                    const m = try c.data.alloc(u8, n);
                    dec.decode(m, b64.string) catch return error.BadFile;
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
                if (o.set == null and o.payload_size == 0) return;
                if (v == .null) {
                    _ = o.put(ptr, false);
                } else {
                    const pl = o.put(ptr, true).?;
                    c.initValue(o.child, pl);
                    try c.readValue(o.child, pl, v);
                }
            },
            .@"union" => |u| {
                if (!u.reachable()) return;
                if (v != .object or v.object.count() != 1) return error.BadFile;
                const name = v.object.keys()[0];
                for (u.fields, 0..) |f, k| if (std.mem.eql(u8, f.name, name)) {
                    const pl = u.activate(ptr, @intCast(k));
                    c.initValue(f.type, pl);
                    const x = v.object.values()[0];
                    if (x != .null or r.get(f.type).?.type == .optional) try c.readValue(f.type, pl, x);
                    return;
                };
                return error.BadFile;
            },
            .ref => {
                const p: *RefSlot = @ptrCast(@alignCast(ptr));
                p.set(if (try c.indexOf(v)) |k| c.objects[k] else null);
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

/// A value about to be read: its type's defaults where it has them
/// (fields the file lacks, or never saved, keep them), else zeros.
pub fn initValueOf(r: *const Registry, t: TypeId, ptr: *anyopaque) void {
    const inf = r.get(t).?;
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
        if (st.layout == .@"packed") {
            for (st.fields) |f| binary.initPacked(r, st, f, bytes);
            return;
        }
        for (st.fields) |f| {
            const fs = r.get(f.type).?.size;
            if (f.default_value_ptr) |d| {
                const src: [*]const u8 = @ptrCast(d);
                @memcpy(bytes[f.offset..][0..fs], src[0..fs]);
            } else initValueOf(r, f.type, @ptrCast(bytes + f.offset));
        }
        return;
    }
    @memset(bytes[0..inf.size], 0);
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
    try S.register(&r);

    const a = try S.create(&r, al, Frame);
    defer r.destroy(al, a);
    const b = try S.create(&r, al, Sketch);
    defer r.destroy(al, b);
    S.partAs(&r, Space, a).?.* = .{ .name = "Frame \"1\"", .cache = 99 };
    S.partAs(&r, Canvas, a).?.* = .{ .units = .in, .bound = .{ 0, 0, 120, 150.5 }, .shape = .{ .rect = .{ .w = 2, .h = 3 } }, .big = std.math.maxInt(u128), .small = -16 };
    const refs = [_]model.Ref(Space){ .of(b), .{}, .of(a) };
    const tags = [_][]const u8{ "left", "top" };
    S.partAs(&r, Frame, a).?.* = .{ .margin = 2.5, .shown_in = .of(b), .insets = &refs, .tags = &tags };
    S.partAs(&r, Space, b).?.name = "Sketch1";
    // A cycle: the sketch refers back to the frame.
    S.partAs(&r, Sketch, b).?.back = .of(a);

    var buf: std.Io.Writer.Allocating = .init(al);
    defer buf.deinit();
    try writeJson(&r, al, &.{a}, &buf.writer);
    const text = buf.written();
    // The unsaved field is left out.
    try std.testing.expect(std.mem.indexOf(u8, text, "cache") == null);

    // Read into a registry of its own, as another run would.
    var r2: Registry = .{};
    defer r2.deinit(al);
    try S.register(&r2);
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
    const b2 = fr.shown_in.obj().?;
    try std.testing.expectEqualStrings("Sketch1", S.partAs(&r2, Space, b2).?.name);
    try std.testing.expectEqual(@as(usize, 3), fr.insets.len);
    try std.testing.expect(fr.insets[0].obj().?.eql(b2) and fr.insets[1].obj() == null and fr.insets[2].obj().?.eql(a2));
    try std.testing.expectEqualStrings("top", fr.tags[1]);
    try std.testing.expect(S.partAs(&r2, Sketch, b2).?.back.obj().?.eql(a2));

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
    try writeJson(&r, al, &.{b}, &out.writer);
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
    try bd.notes.list.append(a, .of(n));
    var out: std.Io.Writer.Allocating = .init(al);
    defer out.deinit();
    try writeJson(&r, al, &.{b}, &out.writer);
    const back = try read(&r, a, a, out.written());
    const nb = r.partAs(Board, back.roots[0]).?;
    try std.testing.expectEqual(@as(usize, 1), nb.notes.list.items.len);
    try std.testing.expectEqualStrings("hello", r.partAs(Note, nb.notes.list.items[0].obj().?).?.text);
}

const OldNote = struct {
    pub const _class = .{ .name = "Note" };
    text: []const u8 = "",
    size: u32 = 0,
    colour: u8 = 0,
};

const NewNote = struct {
    pub const _class = .{ .name = "Note" };
    pub const _fields = .{ .points = .{ .was = "size" } };
    content: Content = .empty,
    points: u32 = 0,
    /// Was a number, now a name: an old file's number is not read.
    colour: []const u8 = "",
    pub const Content = union(enum) { empty, text: []const u8 };

    pub fn _upgrade(n: *NewNote, old: *const Old) !void {
        if (try old.string("text")) |t| n.content = .{ .text = t };
    }
};

test "a file carries its type descriptors: renamed fields, changed types and upgrades read older files" {
    const al = std.testing.allocator;
    var arena: std.heap.ArenaAllocator = .init(al);
    defer arena.deinit();
    var r1: Registry = .{ .track = false };
    defer r1.deinit(al);
    _ = try r1.class(al, OldNote);
    const o = try r1.create(al, r1.idOf(OldNote).?);
    defer r1.destroy(al, o);
    r1.partAs(OldNote, o).?.* = .{ .text = "hello", .size = 12, .colour = 3 };
    var buf: std.Io.Writer.Allocating = .init(al);
    defer buf.deinit();
    try writeJson(&r1, al, &.{o}, &buf.writer);
    // The descriptors: the class, its part's fields and their types.
    try std.testing.expect(std.mem.indexOf(u8, buf.written(), "\"types\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, buf.written(), "\"kind\": \"class\"") != null);

    var r2: Registry = .{ .track = false };
    defer r2.deinit(al);
    _ = try r2.class(al, NewNote);
    // The part's shape differs: read with the upgrade.
    try std.testing.expect(shapeHash(&r1, r1.get(r1.idOf(OldNote).?).?.type.class.part) != shapeHash(&r2, r2.get(r2.idOf(NewNote).?).?.type.class.part));
    const back = try read(&r2, al, arena.allocator(), buf.written());
    defer back.deinit(&r2, al);
    const n = r2.partAs(NewNote, back.roots[0]).?;
    try std.testing.expectEqualStrings("hello", n.content.text);
    try std.testing.expectEqual(@as(u32, 12), n.points);
    try std.testing.expectEqualStrings("", n.colour);

    // A file written before descriptors were (version 1): the same, told
    // by the field the type no longer has.
    const v1 =
        \\{"gom":1,"roots":[0],"objects":[{"class":"Note","parts":{"Note":{"text":"hi","size":9}}}]}
    ;
    const b1 = try read(&r2, al, arena.allocator(), v1);
    defer b1.deinit(&r2, al);
    try std.testing.expectEqualStrings("hi", r2.partAs(NewNote, b1.roots[0]).?.content.text);
    try std.testing.expectEqual(@as(u32, 9), r2.partAs(NewNote, b1.roots[0]).?.points);

    // Written and read by the same shape: no upgrade.
    var buf2: std.Io.Writer.Allocating = .init(al);
    defer buf2.deinit();
    n.content = .{ .text = "kept" };
    try writeJson(&r2, al, back.roots, &buf2.writer);
    const again = try read(&r2, al, arena.allocator(), buf2.written());
    defer again.deinit(&r2, al);
    try std.testing.expectEqualStrings("kept", r2.partAs(NewNote, again.roots[0]).?.content.text);
}

const Picture = struct {
    pub const _class = .{};
    bytes: []const u8 = "",
    scale: f64 = 1,
    lo: f64 = 0,
    hi: f64 = 0,
    zero: f64 = 0,
    cache: []const u8 = "",
    pub fn _saved(p: Picture) Picture {
        var v = p;
        v.cache = "";
        return v;
    }
};

test "bytes that are not text, floats JSON has no number for, and what of a value is saved" {
    const al = std.testing.allocator;
    var r: Registry = .{ .track = false };
    defer r.deinit(al);
    _ = try r.class(al, Picture);
    var arena = std.heap.ArenaAllocator.init(al);
    defer arena.deinit();
    const a = arena.allocator();
    const o = try r.create(a, r.idOf(Picture).?);
    const p = r.partAs(Picture, o).?;
    p.* = .{ .bytes = "\x89PNG\x00\xff", .scale = std.math.nan(f64), .lo = -std.math.inf(f64), .hi = std.math.inf(f64), .zero = -0.0, .cache = "made again" };
    var out: std.Io.Writer.Allocating = .init(al);
    defer out.deinit();
    try writeJson(&r, al, &.{o}, &out.writer);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "made again") == null);
    try std.testing.expectEqualStrings("made again", p.cache);
    const back = try read(&r, a, a, out.written());
    const q = r.partAs(Picture, back.roots[0]).?;
    try std.testing.expectEqualSlices(u8, p.bytes, q.bytes);
    try std.testing.expect(std.math.isNan(q.scale));
    try std.testing.expectEqual(-std.math.inf(f64), q.lo);
    try std.testing.expectEqual(std.math.inf(f64), q.hi);
    try std.testing.expect(q.zero == 0 and std.math.signbit(q.zero));
    try std.testing.expectEqualStrings("", q.cache);
}
