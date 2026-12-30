//! The type table in a form that others read in place: a script, whose
//! memory cannot reach a Zig pointer, or another process. One block of bytes
//! (an `Arena`), with no pointers in it: a type is its number, `TypeId`'s,
//! and text and lists are where they are from the block's start. So it may
//! lie at another address for each reader.
//!
//! Zig writes it (`sync`) and nobody else. A type once in it stays as it is,
//! with its number. What is new is written first and counted last, so that
//! one reading meanwhile, on any thread, never sees half of it: read
//! `Head.count` with acquire order, then what is below it.
//!
//! It says what a type is. What only Zig can use (functions, default values,
//! how a type is saved) stays in the registry, by the same numbers.

const std = @import("std");
const model = @import("model.zig");
const react = @import("react.zig");
const Registry = model.Registry;
const TypeId = model.TypeId;

/// No type.
pub const none: u32 = @backingInt(TypeId.none);

/// UTF-8, from the block's start.
pub const Text = extern struct { at: u32 = 0, len: u32 = 0 };

/// At the block's start. All of it but `count` and `used` stays as it is.
pub const Head = extern struct {
    magic: u32 = magic_number,
    version: u32 = 1,
    /// How many types there are.
    count: u32 = 0,
    /// Where the entries are, and for how many there is room.
    entries: u32 = @sizeOf(Head),
    room: u32,
    /// The bytes in use. The writer's.
    used: u32,

    pub const magic_number: u32 = @bitCast(@as([4]u8, "GTI1".*));
};

/// What a type is: `model.Type`'s cases. Numbers stay as they are.
pub const Kind = enum(u32) {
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
    interface = 12,
    namespace = 13,
    @"opaque" = 14,
    @"fn" = 15,
    function = 16,
    _,
};

pub const Entry = extern struct {
    name: Text,
    /// With its scopes: `Model.Track`, a script's `main/Plate`.
    full: Text,
    kind: Kind,
    flags: Flags,
    /// The class it extends.
    parent: u32,
    /// What a ref, a pointer, an optional or an array is of; an enum's
    /// integer.
    child: u32,
    size: u32,
    alignment: u32,
    /// Its own `Field`s: a class's without those of the class above it, an
    /// enum's names, an interface's functions.
    fields: u32,
    field_count: u32,
    /// The numbers (u32) of the interfaces it has.
    interfaces: u32,
    interface_count: u32,
    /// An array's length, a number's bits.
    len: u32,
    reserved: u32 = 0,

    pub const Flags = packed struct(u32) {
        /// Its fields are in a script's memory, by their offsets there.
        script: bool = false,
        abstract: bool = false,
        signed: bool = false,
        _: u29 = 0,
    };
};

pub const Role = enum(u32) { plain = 0, state = 1, prop = 2, derived = 3, _ };

pub const Field = extern struct {
    name: Text,
    /// Its type's number; `none` for one the table lacks.
    type: u32,
    /// From the object's start; of a derived value, which has no place, 0.
    offset: u32,
    /// An enum's.
    value: i64 = 0,
    /// Its type as it is written, and its unit's symbol.
    said: Text,
    unit: Text = .{},
    role: Role = .plain,
    reserved: u32 = 0,
};

/// What the registry cannot say of a type, from who defined it.
pub const Told = struct {
    type: TypeId,
    flags: Entry.Flags = .{},
    /// Where it is another than the registry has.
    kind: ?Kind = null,
    full: []const u8 = "",
    fields: []const Told.Field,

    pub const Field = struct {
        name: []const u8,
        type: TypeId = .none,
        offset: u32 = 0,
        said: []const u8,
        unit: []const u8 = "",
        role: Role = .plain,
    };
};

// Readers have these written out.
comptime {
    std.debug.assert(@sizeOf(Head) == 24 and @sizeOf(Entry) == 64 and @sizeOf(Field) == 48);
    std.debug.assert(@offsetOf(Entry, "fields") == 40 and @offsetOf(Field, "role") == 40);
}

pub const Error = error{Full};

pub const Arena = struct {
    bytes: []align(16) u8,

    /// An empty one in `bytes`, all 0: the lists, for `room` types, first.
    pub fn init(bytes: []align(16) u8, room: u32) Error!Arena {
        const used = @sizeOf(Head) + @as(usize, room) * @sizeOf(Entry);
        if (used > bytes.len or bytes.len > std.math.maxInt(u32)) return error.Full;
        const a: Arena = .{ .bytes = bytes };
        a.head().* = .{ .room = room, .used = @intCast(used) };
        return a;
    }

    pub fn head(a: Arena) *Head {
        return @ptrCast(a.bytes.ptr);
    }
    pub fn count(a: Arena) u32 {
        return @atomicLoad(u32, &a.head().count, .acquire);
    }
    /// Below `count`.
    pub fn entry(a: Arena, t: u32) *const Entry {
        std.debug.assert(t < a.count());
        return a.slot(t);
    }
    fn slot(a: Arena, t: u32) *Entry {
        return @ptrCast(@alignCast(a.bytes.ptr + @sizeOf(Head) + @as(usize, t) * @sizeOf(Entry)));
    }
    pub fn text(a: Arena, t: Text) []const u8 {
        return a.bytes[t.at..][0..t.len];
    }
    pub fn fields(a: Arena, e: *const Entry) []const Field {
        const all: [*]const Field = @ptrCast(@alignCast(a.bytes.ptr + e.fields));
        return all[0..e.field_count];
    }
    pub fn interfaces(a: Arena, e: *const Entry) []const u32 {
        const all: [*]const u32 = @ptrCast(@alignCast(a.bytes.ptr + e.interfaces));
        return all[0..e.interface_count];
    }

    /// Adds the types that `rt`'s registry has got since: all of them, or,
    /// where there is no room, none. One thread's at a time, and not while
    /// the registry changes; readers need not wait.
    pub fn sync(a: Arena, rt: *const react.React, told: []const Told) Error!void {
        const r = rt.r;
        const first = a.count();
        const end: u32 = @intCast(r.count());
        if (end > a.head().room) return error.Full;
        var w: Writer = .{ .a = a, .rt = rt, .used = a.head().used };
        // What a full block was left with is written over.
        for (first..end) |i| {
            const t: TypeId = @fromBackingInt(@intCast(i));
            const more = for (told) |*x| {
                if (x.type == t) break x;
            } else null;
            a.slot(@intCast(i)).* = try w.entry(t, more);
        }
        a.head().used = w.used;
        @atomicStore(u32, &a.head().count, end, .release);
    }
};

const Writer = struct {
    a: Arena,
    rt: *const react.React,
    used: u32,

    fn room(w: *Writer, n: usize, alignment: u32) Error!u32 {
        const at = std.mem.alignForward(u32, w.used, alignment);
        if (n > w.a.bytes.len - at) return error.Full;
        w.used = @intCast(at + n);
        return at;
    }
    fn text(w: *Writer, s: []const u8) Error!Text {
        if (s.len == 0) return .{};
        const at = try w.room(s.len, 1);
        @memcpy(w.a.bytes[at..][0..s.len], s);
        return .{ .at = at, .len = @intCast(s.len) };
    }
    fn list(w: *Writer, comptime T: type, n: usize) Error!struct { u32, []T } {
        if (n == 0) return .{ 0, &.{} };
        const at = try w.room(n * @sizeOf(T), @alignOf(T));
        const p: [*]T = @ptrCast(@alignCast(w.a.bytes.ptr + at));
        return .{ at, p[0..n] };
    }

    fn entry(w: *Writer, t: TypeId, told: ?*const Told) Error!Entry {
        const r = w.rt.r;
        const inf = r.get(t).?;
        var buf: [512]u8 = undefined;
        const full = if (told != null and told.?.full.len > 0) told.?.full else r.qualifiedName(t, &buf);
        const name = try w.text(inf.name);
        var e: Entry = .{
            .name = name,
            .full = if (std.mem.eql(u8, full, inf.name)) name else try w.text(full),
            .kind = switch (inf.type) {
                inline else => |_, tag| @field(Kind, @tagName(tag)),
            },
            .flags = if (told) |x| x.flags else .{},
            .parent = none,
            .child = none,
            .size = inf.size,
            .alignment = @intCast(inf.alignment.toByteUnits()),
            .fields = 0,
            .field_count = 0,
            .interfaces = 0,
            .interface_count = 0,
            .len = 0,
        };
        switch (inf.type) {
            .int => |x| {
                e.len = x.bits;
                e.flags.signed = x.signedness == .signed;
            },
            .float => |x| {
                e.len = x.bits;
                e.flags.signed = true;
            },
            .@"enum" => |x| {
                e.child = @backingInt(x.tag_type);
                e.fields, const all = try w.list(Field, x.field_names.len);
                e.field_count = @intCast(all.len);
                for (all, x.field_names, x.field_values) |*f, n, v| f.* = .{ .name = try w.text(n), .type = none, .offset = 0, .value = v, .said = .{} };
            },
            .@"struct" => |x| try w.fields(&e, .none, x.fields, 0),
            .@"union" => |x| {
                e.child = @backingInt(x.tag_type);
                try w.fields(&e, .none, x.fields, x.payload_at);
            },
            .optional => |x| e.child = @backingInt(x.child),
            .array => |x| {
                e.child = @backingInt(x.child);
                e.len = @intCast(x.len);
            },
            .pointer => |x| e.child = @backingInt(x.child),
            .ref, .function => |x| e.child = @backingInt(x),
            .class => |x| {
                e.parent = @backingInt(x.parent);
                e.interfaces, const all = try w.list(u32, x.interfaces.len);
                e.interface_count = @intCast(all.len);
                for (all, x.interfaces) |*to, i| to.* = @backingInt(i.interface);
                if (told == null) if (r.get(x.part)) |part| try w.fields(&e, t, part.type.@"struct".fields, x.part_offset);
            },
            .interface => |x| {
                e.fields, const all = try w.list(Field, x.functions.len);
                e.field_count = @intCast(all.len);
                for (all, x.functions) |*f, own| f.* = .{ .name = try w.text(own.name), .type = none, .offset = 0, .said = .{} };
            },
            .void, .bool, .namespace, .@"opaque", .@"fn" => {},
        }
        if (told) |x| {
            if (x.kind) |k| e.kind = k;
            e.fields, const all = try w.list(Field, x.fields.len);
            e.field_count = @intCast(all.len);
            for (all, x.fields) |*f, own| f.* = .{
                .name = try w.text(own.name),
                .type = @backingInt(own.type),
                .offset = own.offset,
                .said = try w.text(own.said),
                .unit = try w.text(own.unit),
                .role = own.role,
            };
        }
        return e;
    }

    /// `class`: whose own they are, for what follows them.
    fn fields(w: *Writer, e: *Entry, class: TypeId, own: []const model.Field, from: u32) Error!void {
        const cells = w.rt.cells.items;
        var derived: usize = 0;
        if (class != .none) for (cells) |c| {
            derived += @intFromBool(c.class == class and c.kind == .derived);
        };
        e.fields, const all = try w.list(Field, own.len + derived);
        e.field_count = @intCast(all.len);
        for (all[0..own.len], own) |*to, f| to.* = .{
            .name = try w.text(f.name),
            .type = @backingInt(f.type),
            .offset = from + f.offset,
            .said = try w.nameOf(f.type),
            .role = if (class == .none) .plain else for (cells) |c| {
                if (c.class == class and c.kind == .state and std.mem.eql(u8, c.name, f.name)) break if (c.param != null) .prop else .state;
            } else .plain,
        };
        if (derived == 0) return;
        var n = own.len;
        for (cells) |c| if (c.class == class and c.kind == .derived) {
            all[n] = .{ .name = try w.text(c.name), .type = @backingInt(c.type), .offset = 0, .said = try w.nameOf(c.type), .role = .derived };
            n += 1;
        };
    }
    fn nameOf(w: *Writer, t: TypeId) Error!Text {
        // One already there has it.
        if (@backingInt(t) < w.a.count()) return w.a.slot(@backingInt(t)).name;
        return w.text(if (w.rt.r.get(t)) |i| i.name else "");
    }
};

test Arena {
    const testing = std.testing;
    const al = testing.allocator;
    var r: Registry = .{};
    defer r.deinit(al);
    var rt: react.React = .{ .r = &r, .al = al };
    defer rt.deinit();
    const bytes = try al.alignedAlloc(u8, .@"16", 1 << 16);
    defer al.free(bytes);
    @memset(bytes, 0);
    const a: Arena = try .init(bytes, 200);
    const number = try r.valueType(al, f64);
    const Colour = enum(u8) { red = 1, green = 5 };
    const colour = try r.valueType(al, Colour);
    const scope: model.TypeDef = .{ .name = "main", .kind = .namespace };
    const plate = try r.define(al, &.{ .name = "Plate", .scope = .{ .def = &scope }, .kind = .{ .class = .{ .fields = &.{
        .{ .name = "width", .type = .{ .id = number } },
        .{ .name = "colour", .type = .{ .id = colour } },
    } } } });
    try rt.registerClass(plate, &.{.{ .name = "width" }}, &.{});
    try a.sync(&rt, &.{});
    try testing.expectEqual(r.count(), a.count());
    const e = a.entry(@backingInt(plate));
    try testing.expectEqualStrings("main.Plate", a.text(e.full));
    try testing.expectEqual(Kind.class, e.kind);
    const all = a.fields(e);
    try testing.expectEqualStrings("width", a.text(all[0].name));
    try testing.expectEqual(Role.state, all[0].role);
    try testing.expectEqualStrings("f64", a.text(all[0].said));
    try testing.expectEqual(@backingInt(colour), all[1].type);
    const names = a.fields(a.entry(all[1].type));
    try testing.expectEqualStrings("green", a.text(names[1].name));
    try testing.expectEqual(5, names[1].value);

    // Later ones come after, and what was there is as it was.
    const before = e.*;
    const round = try r.define(al, &.{ .name = "Round", .kind = .{ .class = .{ .parent = .{ .id = plate } } } });
    try a.sync(&rt, &.{.{ .type = round, .flags = .{ .script = true }, .fields = &.{.{ .name = "r", .type = number, .offset = 8, .said = "f64<mm>", .unit = "mm" }} }});
    try testing.expectEqual(before, a.entry(@backingInt(plate)).*);
    const x = a.entry(@backingInt(round));
    try testing.expectEqual(@backingInt(plate), x.parent);
    try testing.expect(x.flags.script);
    try testing.expectEqualStrings("mm", a.text(a.fields(x)[0].unit));

    // No room: nothing is added.
    const small = try al.alignedAlloc(u8, .@"16", 4000);
    defer al.free(small);
    @memset(small, 0);
    const b: Arena = try .init(small, 45);
    try testing.expectError(error.Full, b.sync(&rt, &.{.{ .type = round, .fields = &@as([90]Told.Field, @splat(.{ .name = "a long name for one", .said = "f64" })) }}));
    try testing.expectEqual(0, b.count());
}
