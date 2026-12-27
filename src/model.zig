// SPDX-License-Identifier: MIT
// Copyright (c) 2026 the Graven authors. MIT-licensed, as Zig's runtime is (Mnemopyx, 2026-12-19): see LICENSE.

//! The Graven Object Model's type information (Mnemopyx, 2026-12-19): a
//! run-time type system for Zig, opt-in, single inheritance.
//!
//! - **One type table.** Every type the system knows has an `Info` at its
//!   `TypeId` (an index): primitives, enums, structs, unions, optionals,
//!   arrays, pointers and slices, typed references, and classes. Size and
//!   alignment are per type, never per instance.
//! - **Classes.** A class is a tagged Zig struct (its own *part*) and,
//!   optionally, the class it extends. An instance is one block: each
//!   class's part from the root down (no header: the object carries no
//!   type; whoever holds it knows it), each exactly its Zig struct as the compiler laid it out, at the
//!   offset the class records.
//! - **Opt-in from Zig.** A struct joins by declaring itself:
//!   `pub const _class = .{ .name = "Canvas", .extends = Space };` (both
//!   optional), and may add field notes:
//!   `pub const _fields = .{ .draft = .unsaved, .space = .{ .id_of = Space } };`
//!   (`.{ .index_of = T }`: an int naming a place in a list of `T`).
//!   A raw pointer or a function is `unsaved` without saying so.
//!   Everything else stays plain Zig and pays nothing.
//! - **Run-time types.** `defineClass` adds a class from a field list (an
//!   extension's), extending a Zig class or another run-time one.
//! - **References.** `Ref(C)` is a typed reference to an object of class
//!   `C` (or one extending it): a fat reference, the address and the exact
//!   type (`RefSlot`'s layout); an `Obj` is that pair. An object holds no
//!   type of its own; an `Id` field may be noted as naming one
//!   (`.id_of`). Each type knows whether it holds references
//!   (`holds_refs`), so walks skip what cannot: the pointer map.
//! - **Scoped names.** Classes and namespaces are named within a scope
//!   (`.none`: the root); `lookup(scope, name)`, `qualifiedName`.
//! - **Inspection.** `walk` visits every field of an object (or any value)
//!   by name and type; `eachRef` every reference it holds.
//!
//! Terms (Mnemopyx, 2026-12-19; correctness first, standard OO words): a
//! **type** is anything in the type table; a **class** is a type that can
//! be extended and has a run-time type ID; an **object** (or instance) is
//! a value of a class, its type known to whoever holds it; a class **extends** its **base
//! class** and is a **derived class** of it (one chain); a class's own
//! fields are its **part**. Planned: an **interface** is a named set of
//! operations a class declares it **implements**, nominally (declared in
//! its `_class` tag, never inferred from matching names).
//!
//! Depends on nothing but `std`: meant to become its own library.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Alignment = std.mem.Alignment;
const rules = @import("layout.zig");
const methods = @import("methods.zig");
const native_endian = @import("builtin").cpu.arch.endian();
const log = std.log.scoped(.gom);
pub const Layout = rules.Layout;

/// A type's index in its `Registry`.
pub const TypeId = enum(u32) {
    none = std.math.maxInt(u32),
    _,

    pub fn index(t: TypeId) usize {
        return @intFromEnum(t);
    }
};

/// The start of every instance: what it is.
/// An object: its address and its exact class. Objects carry no type
/// (Mnemopyx, 2026-12-20: "object instances should not contain their
/// type. The parent scope has to know the type to hold the reference"):
/// whoever holds one knows it, so a handle on an object is this pair, as
/// Zig's interface pointers or Rust's `dyn`. An object's bytes are its
/// parts, root class first, exactly as its class lays them out.
pub const Obj = struct {
    ptr: *anyopaque,
    type: TypeId,

    /// The same object (by address).
    pub fn eql(a: Obj, b: Obj) bool {
        return a.ptr == b.ptr;
    }

    pub fn bytes(o: Obj) [*]u8 {
        return @ptrCast(o.ptr);
    }

    /// Its address as a number (for ordering and hashing).
    pub fn addr(o: Obj) usize {
        return @intFromPtr(o.ptr);
    }

    /// Where `o` is in `list` (by address), if it is.
    pub fn indexIn(o: Obj, list: []const Obj) ?usize {
        for (list, 0..) |x, i| if (x.ptr == o.ptr) return i;
        return null;
    }
};

/// A reference as objects hold it: the address and the exact class (a
/// fat reference); a null address for none. `Ref(C)` is laid out so.
pub const RefSlot = extern struct {
    ptr: ?*anyopaque = null,
    type: TypeId = .none,

    pub fn get(s: RefSlot) ?Obj {
        return if (s.ptr) |p| .{ .ptr = p, .type = s.type } else null;
    }

    pub fn set(s: *RefSlot, o: ?Obj) void {
        s.* = if (o) |x| .{ .ptr = x.ptr, .type = x.type } else .{};
    }

    /// Whether two slots refer to the same object.
    pub fn eql(a: RefSlot, b: RefSlot) bool {
        return a.ptr == b.ptr;
    }
};

/// Whether this build checks for escapes (debug and safe builds).
pub const checks = std.debug.runtime_safety;

/// The memory segment an object lives in (Mnemopyx, 2026-12-19: objects
/// may live in `.data`, on the stack, or be managed by allocators; called
/// segment, not storage): static data, the stack, the heap (any
/// allocator), or gone (destroyed or released).
pub const Segment = enum(u8) { unknown, static, stack, heap, gone };

/// A reference that outlives what it points to: from `from` (in a field
/// of it) to a stack object that is younger, or already gone.
pub const Escape = struct {
    from: Obj,
    to: Obj,
    from_segment: Segment,
    to_segment: Segment,
};

/// Whether a reference from an object in segment `from_seg` to one in
/// `to_seg` may outlive what it points to: it is gone, or on the stack
/// while the holder is not, or in a younger frame (the stack grows down,
/// so at a lower address; a heuristic).
fn escapesBy(from: Obj, from_seg: Segment, to: Obj, to_seg: Segment) bool {
    return switch (to_seg) {
        .gone => true,
        .stack => from_seg != .stack or to.addr() < from.addr(),
        else => false,
    };
}

/// A typed reference to an object of class `C`, or of a class extending
/// it; null for none.
pub fn Ref(comptime C: type) type {
    // A fat reference: the address and the exact class (`RefSlot`'s
    // layout), so the object itself carries no type.
    return extern struct {
        const R = @This();
        ptr: ?*anyopaque = null,
        type: TypeId = .none,
        pub const gom_ref_target = C;
        /// The class it refers to.
        pub const Target = C;

        /// What it refers to (null for none).
        pub fn obj(ref: R) ?Obj {
            return if (ref.ptr) |p| .{ .ptr = p, .type = ref.type } else null;
        }

        /// A reference to `o` as it is (null: none); the caller knows `o`
        /// is a `C` (`to` checks).
        pub fn of(o: ?Obj) R {
            return if (o) |x| .{ .ptr = x.ptr, .type = x.type } else .{};
        }

        /// A reference to `o`, if `o` is a `C` (or extends it).
        pub fn to(r: *const Registry, o: Obj) ?R {
            const t = r.idOf(C) orelse return null;
            return if (r.isA(o.type, t)) of(o) else null;
        }

        /// The `C` part of what it refers to (null for none).
        pub fn get(ref: R, r: *const Registry) ?*C {
            return r.partAs(C, ref.obj() orelse return null);
        }

        /// The same reference as an untyped slot (for `Txns.setRef`).
        pub fn slot(ref: *R) *RefSlot {
            return @ptrCast(ref);
        }

        pub fn isNull(ref: R) bool {
            return ref.ptr == null;
        }

        /// Calls operation `name` (`_class.generics` of `C` or a class
        /// above it) on what it refers to, dispatching on its class
        /// (`methods.zig`): `ref.call(r, .build, .{sketch})`.
        pub fn call(ref: R, r: *const Registry, comptime name: @EnumLiteral(), args: anytype) methods.Generic(methods.declaringBase(C, @tagName(name)) orelse @compileError("no class from " ++ @typeName(C) ++ " up lists \"" ++ @tagName(name) ++ "\" in `_class.generics`"), @tagName(name)).DynRet {
            return methods.callOn(r, ref.obj() orelse return error.NotApplicable, C, name, args);
        }

        /// Whether two references name the same object.
        pub fn eql(a: R, b: R) bool {
            return a.ptr == b.ptr;
        }

        /// Written to JSON (std.json) as the ID the host gives what it
        /// refers to (`json_refs`); null for none.
        pub fn jsonStringify(ref: R, jw: anytype) !void {
            const o = ref.obj() orelse return jw.write(null);
            const h = json_refs orelse return error.WriteFailed;
            const id = h.idOf(h.ctx, o) orelse return error.WriteFailed;
            try jw.write(id);
        }

        /// Read from JSON as an ID (a number, or a string of one), found
        /// through the host (`json_refs`); null for none.
        pub fn jsonParse(a: std.mem.Allocator, src: anytype, opt: std.json.ParseOptions) std.json.ParseError(@TypeOf(src.*))!R {
            const v = try std.json.innerParse(?u128, a, src, opt);
            return fromJsonId(v);
        }

        pub fn jsonParseFromValue(a: std.mem.Allocator, src: std.json.Value, opt: std.json.ParseOptions) std.json.ParseFromValueError!R {
            const v = try std.json.innerParseFromValue(?u128, a, src, opt);
            return fromJsonId(v);
        }

        fn fromJsonId(v: ?u128) error{InvalidEnumTag}!R {
            const id = v orelse return .{};
            if (id == 0) return .{};
            const h = json_refs orelse return error.InvalidEnumTag;
            return of(h.find(h.ctx, @typeName(C), id) orelse return error.InvalidEnumTag);
        }
    };
}

pub threadlocal var json_refs: ?JsonRefs = null;

/// How references (`Ref`) are written to and read from JSON (std.json):
/// by an ID the host gives its objects (identity is a layer above the
/// object model). Set by whoever writes or parses them; none: refused.
pub const JsonRefs = struct {
    ctx: *anyopaque,
    /// `obj`'s ID; null: it has none (refused).
    idOf: *const fn (ctx: *anyopaque, obj: Obj) ?u128,
    /// The object with ID `id` of the class named `class` (`@typeName`),
    /// or of one extending it.
    find: *const fn (ctx: *anyopaque, class: []const u8, id: u128) ?Obj,
};

pub const Info = struct {
    /// Its own name (a class's or namespace's is unique in its scope; a
    /// value type's is for display only).
    name: []const u8,
    /// The namespace or class whose scope holds the name; `.none`: root.
    scope: TypeId = .none,
    size: u32,
    alignment: Alignment,
    /// Whether a value of it can hold a reference (`Ref`, or an ID noted
    /// as naming an object), directly or inside: walks skip it if not.
    holds_refs: bool = false,
    type: Type,
    /// Saved in a form of its own (`Codec`), if so.
    codec: ?*const Codec = null,
    /// Defined at run time from a file's type table (a class the reader
    /// did not have, `binary.read`): its name and an enum's names and
    /// values are the registry's to free.
    from_file: bool = false,
    /// A class's own part (`Class.part`): a pointer to one is a pointer
    /// to an object, never a value held out of line.
    is_part: bool = false,
};

pub const Type = union(enum) {
    void,
    bool,
    int: Int,
    float: u16,
    @"enum": Enum,
    @"struct": Struct,
    @"union": Union,
    optional: Optional,
    array: Array,
    pointer: Pointer,
    ref: TypeId,
    class: Class,
    /// A scope for names only (an extension's).
    namespace,
    /// Known by size alone (a function pointer, an opaque type).
    @"opaque",
    /// A function's type: its parameters, its result, whether it may
    /// fail (a Zig `fn` type; no size: values are `function`s).
    signature: Signature,
    /// A function as a value (`fns.Fn(F)`): a thunk and its context,
    /// of the signature named (two pointers).
    function: TypeId,
};

/// A function's type as the table holds it.
pub const Signature = struct {
    params: []const TypeId,
    /// The result (its payload when it may fail).
    ret: TypeId,
    /// Whether it may return an error.
    fallible: bool,
};

pub const Int = struct { signedness: std.builtin.Signedness, bits: u16 };

pub const Enum = struct {
    tag: TypeId,
    names: []const []const u8,
    values: []const i64,

    pub fn nameOf(e: Enum, v: i64) ?[]const u8 {
        for (e.values, e.names) |x, n| if (x == v) return n;
        return null;
    }
};

pub const Field = struct {
    name: []const u8,
    type: TypeId,
    /// From the start of the struct (`@offsetOf`); 0 in a union, whose
    /// payload is reached through its access functions.
    offset: u32,
    notes: Notes = .{},
    /// Its explicit alignment (`x: u8 align(4)`); 0: its type's.
    alignment: u32 = 0,
    /// Its default value (`x: T = v`), if it has one: what a value read
    /// from a file starts from for this field.
    default: ?*const anyopaque = null,
};

/// What a field's type alone cannot say.
pub const Notes = struct {
    /// Never saved (made again on reading).
    unsaved: bool = false,
    /// An ID naming an object of this class (`.none`: not a reference).
    id_of: TypeId = .none,
    /// A position in a list of values of this type (`.{ .index_of = T }`:
    /// a `u32` or other int naming `items[i]` of the nearest list of `T`
    /// its owner holds): a reference by place, for values that are not
    /// objects (a sketch's geometry, its constraints). `.none`: not one.
    /// Its value `maxInt` of the int: none.
    index_of: TypeId = .none,
    /// The name it had in older files (`.{ .was = "text" }`): read from
    /// there when a file has no field of its own name.
    was: []const u8 = "",
    /// A struct whose own fields stood beside it, in its owner, in older
    /// files (`.{ .beside = true }`): each is read from there when the
    /// owner has no field of that name now.
    beside: bool = false,
};

pub const Struct = struct {
    fields: []const Field,
    /// Its value when every field takes its default (`T{}`), if every
    /// field has one: what a value read from a file starts from.
    defaults: ?*const anyopaque = null,
    /// A growable list (`std.ArrayList`: `items` and `capacity`): saved as
    /// its items; read with its capacity its length.
    list: bool = false,
    /// What brings a value read from a file written with another shape of
    /// it up to date (`pub fn _upgrade(self: *T, old: *const
    /// gom4z.serial.Old) !void`): called after its fields are read, with
    /// the value as the file held it.
    upgrade: ?*const fn (value: *anyopaque, old: *const anyopaque) anyerror!void = null,
    /// What of a value is saved (`pub fn _saved(self: T) T`): a copy
    /// with what is made again on reading (a cache, derived geometry)
    /// left out; written in its place.
    saved: ?*const fn (value: *const anyopaque, out: *anyopaque) void = null,
    /// Fields it once had and has no longer (`pub const _gone =
    /// .{ "size" };`): a file's are dropped, not kept as a newer
    /// program's would be (`serial.ReadOptions.kept`).
    gone: []const []const u8 = &.{},
};

/// `T._gone`, as names.
fn goneOf(comptime T: type) []const []const u8 {
    if (comptime !@hasDecl(T, "_gone")) return &.{};
    return &struct {
        const names: [T._gone.len][]const u8 = T._gone;
    }.names;
}

/// `T._saved` behind pointers that do not name `T`.
fn SavedOf(comptime T: type) type {
    return struct {
        fn f(value: *const anyopaque, out: *anyopaque) void {
            const v: *const T = @ptrCast(@alignCast(value));
            const o: *T = @ptrCast(@alignCast(out));
            o.* = v._saved();
        }
    };
}

fn savedOf(comptime T: type) ?*const fn (*const anyopaque, *anyopaque) void {
    return if (comptime @hasDecl(T, "_saved")) &SavedOf(T).f else null;
}

/// `T._upgrade` behind a pointer that does not name `T`.
fn UpgradeOf(comptime T: type) type {
    return struct {
        fn f(value: *anyopaque, old: *const anyopaque) anyerror!void {
            return T._upgrade(@ptrCast(@alignCast(value)), @ptrCast(@alignCast(old)));
        }
    };
}

fn upgradeOf(comptime T: type) ?*const fn (*anyopaque, *const anyopaque) anyerror!void {
    return if (comptime @hasDecl(T, "_upgrade")) &UpgradeOf(T).f else null;
}

/// A type saved in a form of its own (`pub const File`, `toFile`,
/// `fromFile`): a hash map, an index (Mnemopyx, 2026-12-19: sheets'
/// cells). Serialization writes and reads the file form.
pub const Codec = struct {
    file: TypeId,
    /// Fills `dst` (a `File`) from `src` (a value of the type).
    to: *const fn (al: Allocator, src: *const anyopaque, dst: *anyopaque) Allocator.Error!void,
    /// Fills `dst` (a value of the type) from `src` (a `File`).
    from: *const fn (al: Allocator, src: *const anyopaque, dst: *anyopaque) anyerror!void,
    /// Fills `dst` from a bare number a file held where the type was a
    /// plain float before (`fromNumber`: a length saved before it kept its
    /// unit); null when the type takes none.
    from_number: ?*const fn (v: f64, dst: *anyopaque) void = null,
};

pub const Union = struct {
    /// The tag's type; `.none` for an untagged union (its payload unknown).
    tag: TypeId,
    fields: []const Field,
    access: ?*const UnionAccess,
    /// For one defined at run time (`access` null): where its tag and
    /// payload lie, the tag's width in bytes (0: not one), the payload's
    /// size, and each field's tag value.
    tag_at: u32 = 0,
    tag_size: u8 = 0,
    payload_at: u32 = 0,
    payload_size: u32 = 0,
    tag_values: []const i64 = &.{},

    /// Whether its active field can be reached (a tagged union).
    pub fn reachable(u: Union) bool {
        return u.access != null or u.tag_size != 0;
    }

    /// Its active field's index.
    pub fn active(u: Union, ptr: *const anyopaque) u32 {
        if (u.access) |a| return a.active(ptr);
        const b: [*]const u8 = @ptrCast(ptr);
        const v = std.mem.readVarInt(u64, b[u.tag_at..][0..u.tag_size], native_endian);
        const mask: u64 = if (u.tag_size >= 8) std.math.maxInt(u64) else (@as(u64, 1) << @as(u6, @intCast(8 * @as(u32, u.tag_size)))) - 1;
        for (u.tag_values, 0..) |x, k| {
            const w: u64 = @bitCast(x);
            if (w & mask == v) return @intCast(k);
        }
        return 0;
    }

    /// Its active field's payload.
    pub fn payload(u: Union, ptr: *anyopaque) *anyopaque {
        if (u.access) |a| return a.payload(ptr);
        const b: [*]u8 = @ptrCast(ptr);
        return b + u.payload_at;
    }

    /// Makes field `i` the active one, its payload zeroed: the payload.
    pub fn activate(u: Union, ptr: *anyopaque, i: u32) *anyopaque {
        if (u.access) |a| return a.activate(ptr, i);
        const b: [*]u8 = @ptrCast(ptr);
        @memset(b[u.payload_at..][0..u.payload_size], 0);
        const v: u64 = @bitCast(u.tag_values[i]);
        const t = b[u.tag_at..][0..u.tag_size];
        switch (u.tag_size) {
            1 => t[0] = @truncate(v),
            2 => std.mem.writeInt(u16, t[0..2], @truncate(v), native_endian),
            4 => std.mem.writeInt(u32, t[0..4], @truncate(v), native_endian),
            else => std.mem.writeInt(u64, t[0..8], v, native_endian),
        }
        return b + u.payload_at;
    }
};

/// Comptime-made functions reaching a tagged union's active field.
pub const UnionAccess = struct {
    active: *const fn (*const anyopaque) u32,
    payload: *const fn (*anyopaque) *anyopaque,
    /// Makes field `i` the active one, its payload zeroed: the payload.
    activate: *const fn (*anyopaque, u32) *anyopaque,
};

pub const Optional = struct {
    child: TypeId,
    /// The payload when there is one; null for a type defined at run time.
    some: ?*const fn (*anyopaque) ?*anyopaque,
    /// Sets it to a zeroed payload (the payload) or to null (null).
    set: ?*const fn (*anyopaque, bool) ?*anyopaque = null,
    /// Null is the payload's zero value (a pointer's, an error set's): no
    /// flag byte after it.
    zero_null: bool = false,
    /// For one defined at run time (`some` null): its payload's size, and
    /// where its flag byte is (after the payload; unused when
    /// `zero_null`, where the payload's first word is the address).
    payload_size: u32 = 0,
    flag_at: u32 = 0,

    /// The payload when there is one (through `some`, or by the layout
    /// recorded for a type defined at run time).
    pub fn get(o: Optional, ptr: *anyopaque) ?*anyopaque {
        if (o.some) |f| return f(ptr);
        const b: [*]u8 = @ptrCast(ptr);
        if (o.zero_null) {
            const w: *const usize = @ptrCast(@alignCast(ptr));
            return if (w.* != 0) ptr else null;
        }
        return if (b[o.flag_at] != 0) ptr else null;
    }

    /// Sets it to a zeroed payload (the payload) or to null (null).
    pub fn put(o: Optional, ptr: *anyopaque, present: bool) ?*anyopaque {
        if (o.set) |f| return f(ptr, present);
        const b: [*]u8 = @ptrCast(ptr);
        @memset(b[0..o.payload_size], 0);
        if (!o.zero_null) b[o.flag_at] = @intFromBool(present);
        return if (present) ptr else null;
    }
};

/// `len` elements; a sentinel's place after them when `sentinel`.
pub const Array = struct { child: TypeId, len: u32, sentinel: bool = false };

pub const Pointer = struct {
    child: TypeId,
    size: std.builtin.Type.Pointer.Size,
    is_const: bool,
};

/// Where a field of an object is, and its type (`Registry.fieldOf`).
pub const FieldAt = struct { ptr: *anyopaque, type: TypeId };

pub const Class = struct {
    /// The class it extends; `.none` for a root.
    parent: TypeId,
    /// Classes above it (0 for a root).
    depth: u16,
    /// The chain from the root to it, indexed by depth (Oberon's type
    /// descriptors): `isA(t, b)` is `ancestors[b.depth] == b`.
    ancestors: []const TypeId = &.{},
    /// Its own part's type (a struct) and where the part starts.
    part: TypeId,
    part_offset: u32,
    /// Every object of it (and of classes extending it) gets an ID from
    /// the identity layer (`_class = .{ .identified = true }`).
    identified: bool = false,
    /// The name it had in older files (`_class = .{ .was = "Panel" }`).
    was: []const u8 = "",
    /// Its part's default value (a Zig struct whose fields all have
    /// defaults), which `create` starts each instance with; null: zeroed.
    defaults: ?*const anyopaque = null,
};

/// A field of a class's own part, for `defineClass` (an offset within the
/// part).
pub const FieldDef = Field;

pub const Error = Allocator.Error || error{ NoSuchType, NotAClass, Duplicate, TooLarge, NotEmpty };

/// This thread is inside `Txns.create` or its freeing of what was
/// destroyed (`Registry.structure_guard`).
pub threadlocal var in_transaction_call: bool = false;

pub const Registry = struct {
    infos: std.ArrayList(Info) = .empty,
    /// Debug builds: every object made or bound through this registry and
    /// not yet destroyed or released, for escape checks.
    live: std.AutoHashMapUnmanaged(Obj, Segment) = .empty,
    /// Whether `create` and `bind` enter objects in `live` (debug builds).
    /// Off for a registry whose objects live in arenas freed whole (never
    /// `destroy`ed one by one), which `live` would otherwise outlast; `live`
    /// grows with the allocator given to `create`/`bind`, so keep that the
    /// one `deinit` is given when this is on.
    track: bool = true,
    /// Escapes found (debug builds); each is also logged.
    escape_count: usize = 0,
    last_escape: ?Escape = null,
    /// Zig types already in the table, by a per-type key.
    zig: std.AutoHashMapUnmanaged(usize, TypeId) = .empty,
    /// Named types (classes, namespaces) by scope and name.
    names: std.StringHashMapUnmanaged(TypeId) = .empty,
    /// Slots a static type table reserved (`Static.register`) and not yet
    /// filled.
    pending: std.AutoHashMapUnmanaged(TypeId, void) = .empty,
    /// The static type table it was made with (`Static`), 0 for none.
    static_key: usize = 0,
    /// Debug builds: objects are made and destroyed only through the
    /// transaction layer (`txn.zig`), which says it is at it on its thread
    /// (`in_transaction_call`). A rule for every object of these types,
    /// whichever document's.
    structure_guard: bool = false,
    /// Methods: each class's implementations of the operations its chain
    /// lists (`methods.zig`).
    methods: std.AutoHashMapUnmanaged(methods.Key, methods.Impl) = .empty,

    pub fn deinit(r: *Registry, al: Allocator) void {
        for (r.infos.items) |inf| {
            if (inf.codec) |c| al.destroy(c);
            if (inf.from_file) {
                al.free(inf.name);
                if (inf.type == .@"struct") for (inf.type.@"struct".fields) |f| al.free(f.name);
                if (inf.type == .@"enum") {
                    for (inf.type.@"enum".names) |n| al.free(n);
                    al.free(inf.type.@"enum".names);
                    al.free(inf.type.@"enum".values);
                }
            }
            switch (inf.type) {
                .class => |c| al.free(c.ancestors),
                .@"struct" => |s| al.free(s.fields),
                .signature => |g| al.free(g.params),
                .@"union" => |u| {
                    if (inf.from_file) {
                        for (u.fields) |f| al.free(f.name);
                        al.free(u.tag_values);
                    }
                    al.free(u.fields);
                },
                else => {},
            }
        }
        var it = r.names.keyIterator();
        while (it.next()) |k| al.free(k.*);
        r.infos.deinit(al);
        r.zig.deinit(al);
        r.live.deinit(al);
        r.names.deinit(al);
        r.pending.deinit(al);
        r.methods.deinit(al);
    }

    pub fn get(r: *const Registry, t: TypeId) ?*const Info {
        return if (t.index() < r.infos.items.len) &r.infos.items[t.index()] else null;
    }

    pub fn add(r: *Registry, al: Allocator, inf: Info) Allocator.Error!TypeId {
        try r.infos.append(al, inf);
        return @enumFromInt(r.infos.items.len - 1);
    }

    /// A function type made at run time (a function a script defines):
    /// `params` are copied.
    pub fn signature(r: *Registry, al: Allocator, params: []const TypeId, ret: TypeId, fallible: bool) Allocator.Error!TypeId {
        const ps = try al.dupe(TypeId, params);
        errdefer al.free(ps);
        return r.add(al, .{ .name = "fn", .size = 0, .alignment = .@"1", .type = .{ .signature = .{ .params = ps, .ret = ret, .fallible = fallible } } });
    }

    fn nameKey(buf: []u8, scope: TypeId, name: []const u8) []const u8 {
        return std.fmt.bufPrint(buf, "{d}\x00{s}", .{ @intFromEnum(scope), name }) catch name;
    }

    fn enterName(r: *Registry, al: Allocator, scope: TypeId, name: []const u8, t: TypeId) Error!void {
        var b: [256]u8 = undefined;
        const k = nameKey(&b, scope, name);
        if (r.names.contains(k)) return error.Duplicate;
        try r.names.put(al, try al.dupe(u8, k), t);
    }

    /// The class or namespace `name` in `scope`.
    pub fn lookup(r: *const Registry, scope: TypeId, name: []const u8) ?TypeId {
        var b: [256]u8 = undefined;
        return r.names.get(nameKey(&b, scope, name));
    }

    /// `name` looked up from `scope` outward to the root, as a compiler's
    /// scope chain.
    pub fn resolve(r: *const Registry, scope: TypeId, name: []const u8) ?TypeId {
        var at = scope;
        while (true) {
            if (r.lookup(at, name)) |t| return t;
            if (at == .none) return null;
            at = r.get(at).?.scope;
        }
    }

    /// Its name with its scopes', root first (`Ext.Bin`).
    pub fn qualifiedName(r: *const Registry, t: TypeId, buf: []u8) []const u8 {
        var parts: [16][]const u8 = undefined;
        var n: usize = 0;
        var at = t;
        while (at != .none and n < parts.len) : (n += 1) {
            const inf = r.get(at) orelse break;
            parts[n] = inf.name;
            at = inf.scope;
        }
        var w: std.Io.Writer = .fixed(buf);
        var i = n;
        while (i > 0) {
            i -= 1;
            w.writeAll(parts[i]) catch break;
            if (i > 0) w.writeByte('.') catch break;
        }
        return w.buffered();
    }

    /// A namespace for names only (an extension's), in `scope`.
    pub fn namespace(r: *Registry, al: Allocator, scope: TypeId, name: []const u8) Error!TypeId {
        const t = try r.add(al, .{ .name = name, .scope = scope, .size = 0, .alignment = .@"1", .type = .namespace });
        try r.enterName(al, scope, name, t);
        return t;
    }

    // ------------------------------------------------- Zig types, comptime

    fn zigKey(comptime T: type) usize {
        const S = struct {
            const _t = T;
            var b: u8 = 0;
        };
        return @intFromPtr(&S.b);
    }

    /// Zig type `T`'s ID, if it is in the table.
    pub fn idOf(r: *const Registry, comptime T: type) ?TypeId {
        return r.zig.get(zigKey(T));
    }

    /// The type of a value of Zig type `T` held in place (a field, an
    /// element, a pointer's target): `zigType`, but a class held by value
    /// is its part (the struct's own bytes, no header before them).
    pub fn valueType(r: *Registry, al: Allocator, comptime T: type) Error!TypeId {
        if (comptime !isClass(T)) return r.zigType(al, T);
        const t = try r.class(al, T);
        return r.get(t).?.type.class.part;
    }

    /// Zig type `T` in the table (and every type it is made of): its ID. A
    /// tagged struct comes in as a class.
    pub fn zigType(r: *Registry, al: Allocator, comptime T: type) Error!TypeId {
        return r.zigTypeAs(al, T, comptime shortName(T));
    }

    /// A field's type: an anonymous one (`kind: union(enum) { … }`, a
    /// union's `struct { … }` payloads) is named by where it is,
    /// `Owner.field` (`Geometry.kind.circle`), never by the compiler's
    /// numbered name, which moves with any edit to the source.
    fn fieldType(r: *Registry, al: Allocator, comptime F: type, comptime owner: []const u8, comptime fname: []const u8) Error!TypeId {
        if (comptime isClass(F) or !(isAnonymous(F) or holdsAnonymous(F))) return r.valueType(al, F);
        return r.zigTypeAs(al, F, owner ++ "." ++ fname);
    }

    /// What an optional, array or pointer holds: an anonymous one named
    /// `label.item` (`DrawnPath.marks.item`).
    fn innerType(r: *Registry, al: Allocator, comptime C: type, comptime label: []const u8) Error!TypeId {
        if (comptime isClass(C) or !(isAnonymous(C) or holdsAnonymous(C))) return r.valueType(al, C);
        return r.zigTypeAs(al, C, label ++ ".item");
    }

    fn zigTypeAs(r: *Registry, al: Allocator, comptime T: type, comptime label: []const u8) Error!TypeId {
        if (r.zig.get(zigKey(T))) |t| return t;
        if (comptime isClass(T)) return r.class(al, T);
        comptime rules.check(T);
        const info = @typeInfo(T);
        const size: u32 = if (comptime hasSize(T)) @sizeOf(T) else 0;
        const alignment: Alignment = if (comptime hasSize(T)) .of(T) else .@"1";
        // Its place first, so a type reached again through a pointer finds it.
        const t = try r.add(al, .{ .name = label, .size = size, .alignment = alignment, .type = .@"opaque" });
        try r.zig.put(al, zigKey(T), t);
        const ty: Type = switch (info) {
            .void => .void,
            .bool => .bool,
            .int => |i| .{ .int = .{ .signedness = i.signedness, .bits = i.bits } },
            .float => |f| .{ .float = f.bits },
            .@"enum" => |e| .{ .@"enum" = .{
                .tag = try r.zigType(al, e.tag_type),
                .names = &EnumNames(T).names,
                .values = &EnumNames(T).values,
            } },
            .@"fn" => |f| blk: {
                const params = try al.alloc(TypeId, f.param_types.len);
                inline for (f.param_types, 0..) |P, i| params[i] = try r.zigType(al, P orelse @compileError(@typeName(T) ++ ": a generic parameter has no type in the table (instantiate it: fns.at)"));
                const R = f.return_type orelse @compileError(@typeName(T) ++ ": a generic result has no type in the table");
                const fallible = @typeInfo(R) == .error_union;
                break :blk .{ .signature = .{
                    .params = params,
                    .ret = try r.zigType(al, if (fallible) @typeInfo(R).error_union.payload else R),
                    .fallible = fallible,
                } };
            },
            .@"struct" => |s| blk: {
                if (comptime @hasDecl(T, "gom_ref_target")) break :blk .{ .ref = try r.zigType(al, T.gom_ref_target) };
                if (comptime @hasDecl(T, "gom_fn")) break :blk .{ .function = try r.zigType(al, T.gom_fn) };
                const fields = try al.alloc(Field, s.field_names.len);
                const list = comptime isList(T);
                inline for (s.field_names, s.field_types, s.field_attrs, 0..) |fname, ftype, at, i| {
                    fields[i] = .{ .name = fname, .type = try r.fieldType(al, ftype, label, fname), .offset = @offsetOf(T, fname), .notes = try r.notesOf(al, T, fname, ftype), .alignment = if (at.@"align") |x| @intCast(x) else 0, .default = at.default_value_ptr };
                    if (list and comptime std.mem.eql(u8, fname, "capacity")) fields[i].notes.unsaved = true;
                }
                if (comptime hasCodec(T)) {
                    // Made first: it may add types (the infos move).
                    const cd = try r.codecOf(al, T);
                    r.infos.items[t.index()].codec = cd;
                }
                break :blk .{ .@"struct" = .{
                    .fields = fields,
                    .defaults = if (comptime allDefaults(T)) @ptrCast(&DefaultOf(T).value) else null,
                    .list = list,
                    .upgrade = upgradeOf(T),
                    .saved = savedOf(T),
                    .gone = comptime goneOf(T),
                } };
            },
            .@"union" => |u| blk: {
                const fields = try al.alloc(Field, u.field_names.len);
                inline for (u.field_names, u.field_types, 0..) |fname, ftype, i| {
                    fields[i] = .{ .name = fname, .type = try r.fieldType(al, ftype, label, fname), .offset = 0, .notes = try r.notesOf(al, T, fname, ftype) };
                }
                break :blk .{ .@"union" = .{
                    .tag = if (u.tag_type) |Tag| (if (comptime isAnonymous(Tag)) try r.zigTypeAs(al, Tag, label ++ ".tag") else try r.zigType(al, Tag)) else .none,
                    .fields = fields,
                    .access = if (u.tag_type != null) &UnionAccessOf(T).access else null,
                } };
            },
            .optional => |o| .{ .optional = .{ .child = try r.innerType(al, o.child, label), .some = &OptionalAccessOf(T).some, .set = &OptionalAccessOf(T).set, .zero_null = comptime rules.zeroNull(o.child) } },
            // An error set: its value, an error's number.
            .error_set => .{ .int = .{ .signedness = .unsigned, .bits = @bitSizeOf(anyerror) } },
            .array => |a| .{ .array = .{ .child = try r.innerType(al, a.child, label), .len = a.len, .sentinel = a.sentinel_ptr != null } },
            .pointer => |p| .{ .pointer = .{
                .child = if (comptime hasSize(p.child)) try r.innerType(al, p.child, label) else .none,
                .size = p.size,
                .is_const = p.attrs.@"const",
            } },
            else => .@"opaque",
        };
        r.infos.items[t.index()].type = ty;
        r.infos.items[t.index()].holds_refs = r.holdsRefs(ty);
        if (checks and comptime rules.knows(T)) r.expectLayout(t, .{ .size = @sizeOf(T), .alignment = @alignOf(T) });
        return t;
    }

    fn holdsRefs(r: *const Registry, ty: Type) bool {
        return switch (ty) {
            .ref => true,
            .@"struct" => |s| for (s.fields) |f| {
                if (f.notes.id_of != .none or r.get(f.type).?.holds_refs) break true;
            } else false,
            .@"union" => |u| for (u.fields) |f| {
                if (r.get(f.type).?.holds_refs) break true;
            } else false,
            .optional => |o| r.get(o.child).?.holds_refs,
            .array => |a| r.get(a.child).?.holds_refs,
            // Only slices are walked: a single pointer may point anywhere.
            .pointer => |p| (p.size == .slice or p.size == .one) and p.child != .none and r.get(p.child).?.holds_refs,
            .class => |c| r.get(c.part).?.holds_refs or (c.parent != .none and r.get(c.parent).?.holds_refs),
            else => false,
        };
    }

    fn codecOf(r: *Registry, al: Allocator, comptime T: type) Error!*const Codec {
        const F = struct {
            fn to(a: Allocator, src: *const anyopaque, dst: *anyopaque) Allocator.Error!void {
                const v: *const T = @ptrCast(@alignCast(src));
                const out: *T.File = @ptrCast(@alignCast(dst));
                out.* = try T.toFile(v.*, a);
            }
            fn from(a: Allocator, src: *const anyopaque, dst: *anyopaque) anyerror!void {
                const f: *const T.File = @ptrCast(@alignCast(src));
                const out: *T = @ptrCast(@alignCast(dst));
                out.* = try T.fromFile(f.*, a);
            }
        };
        const N = struct {
            fn num(v: f64, dst: *anyopaque) void {
                const out: *T = @ptrCast(@alignCast(dst));
                out.* = T.fromNumber(v);
            }
        };
        const c = try al.create(Codec);
        c.* = .{ .file = try r.zigType(al, T.File), .to = F.to, .from = F.from, .from_number = if (comptime @hasDecl(T, "fromNumber")) &N.num else null };
        return c;
    }

    fn notesOf(r: *Registry, al: Allocator, comptime T: type, comptime fname: []const u8, comptime F: type) Error!Notes {
        const own: Notes = .{ .unsaved = comptime neverSaved(F) };
        if (comptime !@hasDecl(T, "_fields")) return own;
        if (comptime !@hasField(@TypeOf(T._fields), fname)) return own;
        const n = @field(T._fields, fname);
        if (comptime @TypeOf(n) == @TypeOf(.enum_literal)) {
            if (comptime n == .unsaved) return .{ .unsaved = true };
            @compileError("unknown field note ." ++ @tagName(n) ++ " on " ++ @typeName(T) ++ "." ++ fname);
        }
        var out: Notes = own;
        if (comptime @hasField(@TypeOf(n), "unsaved")) out.unsaved = out.unsaved or n.unsaved;
        if (comptime @hasField(@TypeOf(n), "id_of")) out.id_of = try r.class(al, n.id_of);
        if (comptime @hasField(@TypeOf(n), "index_of")) out.index_of = try r.valueType(al, n.index_of);
        if (comptime @hasField(@TypeOf(n), "was")) out.was = n.was;
        if (comptime @hasField(@TypeOf(n), "beside")) out.beside = n.beside;
        return out;
    }

    /// A tagged Zig struct (and the classes above it) as a class.
    pub fn class(r: *Registry, al: Allocator, comptime T: type) Error!TypeId {
        comptime if (!isClass(T)) @compileError(@typeName(T) ++ " is not tagged: add `pub const _class = .{};`");
        // A slot a static table reserved is filled now; any other known
        // class is done.
        var slot: ?TypeId = null;
        if (r.zig.get(zigKey(T))) |t| {
            if (!r.pending.remove(t)) return t;
            slot = t;
        }
        const tag = T._class;
        const parent: TypeId = if (comptime @hasField(@TypeOf(tag), "extends")) try r.class(al, tag.extends) else .none;
        const name: []const u8 = if (comptime @hasField(@TypeOf(tag), "name")) tag.name else comptime shortName(T);
        // The part: T as a plain struct, described but not named.
        const part_t = try r.add(al, .{ .name = name, .size = @sizeOf(T), .alignment = .of(T), .type = .@"opaque" });
        // Its scope (`.scope = "zparades"`): a namespace from the root,
        // made if it is not there yet, so libraries' class names never
        // clash with their host's (`zparades.Dial` beside a host's `Dial`).
        const scope: TypeId = if (comptime @hasField(@TypeOf(tag), "scope")) (r.lookup(.none, tag.scope) orelse try r.namespace(al, .none, tag.scope)) else .none;
        const t = try r.placeClass(al, name, scope, parent, part_t, @sizeOf(T), .of(T), slot);
        try r.zig.put(al, zigKey(T), t);
        const s = @typeInfo(T).@"struct";
        const fields = try al.alloc(Field, s.field_names.len);
        inline for (s.field_names, s.field_types, 0..) |fname, ftype, i| {
            fields[i] = .{ .name = fname, .type = try r.fieldType(al, ftype, name, fname), .offset = @offsetOf(T, fname), .notes = try r.notesOf(al, T, fname, ftype) };
        }
        const pk: Type = .{ .@"struct" = .{ .fields = fields, .upgrade = upgradeOf(T), .saved = savedOf(T), .gone = comptime goneOf(T) } };
        r.infos.items[part_t.index()].type = pk;
        r.infos.items[part_t.index()].holds_refs = r.holdsRefs(pk);
        r.infos.items[t.index()].holds_refs = r.holdsRefs(r.infos.items[t.index()].type);
        if (comptime @hasField(@TypeOf(tag), "was")) r.infos.items[t.index()].type.class.was = tag.was;
        if (comptime @hasField(@TypeOf(tag), "identified")) r.infos.items[t.index()].type.class.identified = tag.identified;
        if (comptime allDefaults(T)) r.infos.items[t.index()].type.class.defaults = @ptrCast(&DefaultOf(T).value);
        try methods.enterOwn(r, al, T, t);
        if (checks) {
            r.expectLayout(part_t, .{ .size = @sizeOf(T), .alignment = @alignOf(T) });
            const L = comptime layoutOf(T);
            r.expectLayout(t, .{ .size = L.size, .alignment = L.alignment });
        }
        return t;
    }

    /// A class defined at run time (an extension's), extending `parent`
    /// (`.none`: a root), its own part `fields` (offsets within the part)
    /// of `part_size` bytes aligned to `part_align`, named in `scope`.
    /// The names and the fields' default values are kept as given, not
    /// copied.
    pub fn defineClass(r: *Registry, al: Allocator, name: []const u8, scope: TypeId, parent: TypeId, fields: []const FieldDef, part_size: usize, part_align: Alignment) Error!TypeId {
        if (parent != .none and (r.get(parent) orelse return error.NoSuchType).type != .class) return error.NotAClass;
        for (fields) |f| if (r.get(f.type) == null or f.offset + r.get(f.type).?.size > part_size) return error.NoSuchType;
        const owned = try al.dupe(Field, fields);
        errdefer al.free(owned);
        const pk: Type = .{ .@"struct" = .{ .fields = owned } };
        const part_t = try r.add(al, .{ .name = name, .size = std.math.cast(u32, part_size) orelse return error.TooLarge, .alignment = part_align, .type = pk });
        r.infos.items[part_t.index()].holds_refs = r.holdsRefs(pk);
        const t = try r.placeClass(al, name, scope, parent, part_t, part_size, part_align, null);
        r.infos.items[t.index()].holds_refs = r.holdsRefs(r.infos.items[t.index()].type);
        return t;
    }

    fn placeClass(r: *Registry, al: Allocator, name: []const u8, scope: TypeId, parent: TypeId, part_t: TypeId, part_size: usize, part_align: Alignment, slot: ?TypeId) Error!TypeId {
        var base_end: usize = 0;
        var alignment: Alignment = .@"1";
        var depth: u16 = 0;
        var above: []const TypeId = &.{};
        if (parent != .none) {
            const p = r.get(parent).?;
            base_end = p.size;
            alignment = p.alignment;
            depth = p.type.class.depth + 1;
            above = p.type.class.ancestors;
        }
        r.infos.items[part_t.index()].is_part = true;
        const offset = part_align.forward(base_end);
        alignment = alignment.max(part_align);
        const size = alignment.forward(offset + part_size);
        if (size > std.math.maxInt(u32)) return error.TooLarge;
        // Owned by the info once it is in the table (freed by `deinit`).
        const ancestors = try al.alloc(TypeId, @as(usize, depth) + 1);
        @memcpy(ancestors[0..depth], above);
        const inf: Info = .{
            .name = name,
            .scope = scope,
            .size = @intCast(size),
            .alignment = alignment,
            .type = .{ .class = .{ .parent = parent, .depth = depth, .ancestors = ancestors, .part = part_t, .part_offset = @intCast(offset) } },
        };
        const t = if (slot) |sl| blk: {
            r.infos.items[sl.index()] = inf;
            break :blk sl;
        } else r.add(al, inf) catch |e| {
            al.free(ancestors);
            return e;
        };
        ancestors[depth] = t;
        try r.enterName(al, scope, name, t);
        return t;
    }

    // ---------------------------------------------------------- layout

    /// Type `t`'s size and alignment worked out from the type table alone,
    /// by the rules the Zig compiler lays types out by (`layout.zig`): a
    /// run-time `@sizeOf` / `@alignOf` (Mnemopyx, 2026-12-19). For a Zig
    /// type it equals Zig's own (checked at compile time as it is taken
    /// in, and again here in debug builds); where the rules cannot say
    /// (packed, untagged in safe builds, opaque), the size it was given.
    pub fn layout(r: *const Registry, t: TypeId) ?Layout {
        const inf = r.get(t) orelse return null;
        const given: Layout = .{ .size = inf.size, .alignment = inf.alignment.toByteUnits() };
        return switch (inf.type) {
            .void => rules.zero,
            .bool => rules.bool,
            .int => |i| rules.int(i.bits),
            .float => |bits| rules.float(bits),
            .@"enum" => |e| r.layout(e.tag),
            .array => |a| rules.array(r.layout(a.child) orelse return null, a.len, a.sentinel),
            .pointer => |p| if (p.size == .slice) rules.slice else rules.pointer,
            .optional => |o| rules.optional(r.layout(o.child) orelse return null, o.zero_null or r.get(o.child).?.type == .pointer),
            .ref => rules.ref,
            .signature => rules.zero,
            .function => rules.slice,
            .@"struct" => |s| blk: {
                var at: u64 = 0;
                var a: u64 = 1;
                for (s.fields) |f| {
                    const l = r.layout(f.type) orelse return null;
                    a = @max(a, f.alignment);
                    if (l.size == 0) continue;
                    at = @max(at, f.offset + l.size);
                    a = @max(a, l.alignment);
                }
                // A packed struct's fields are bits: the size it was given.
                if (at > given.size) break :blk given;
                break :blk .{ .size = std.mem.alignForward(u64, at, a), .alignment = a };
            },
            .@"union" => |u| blk: {
                if (u.tag == .none and checks) break :blk given;
                var payload: u64 = 0;
                var pa: u64 = 1;
                for (u.fields) |f| {
                    const l = r.layout(f.type) orelse return null;
                    payload = @max(payload, l.size);
                    pa = @max(pa, l.alignment);
                }
                const one = [_]Layout{.{ .size = payload, .alignment = pa }};
                break :blk rules.unionOf(&one, if (u.tag != .none) r.layout(u.tag) orelse return null else null);
            },
            .class => |c| (rules.classOf(
                .{ .size = 0, .alignment = 1 },
                if (c.parent != .none) r.layout(c.parent) orelse return null else null,
                r.layout(c.part) orelse return null,
            )).layout,
            .namespace => null,
            .@"opaque" => given,
        };
    }

    /// Run-time `@sizeOf`: from the type table (`layout`).
    pub fn sizeOf(r: *const Registry, t: TypeId) ?u64 {
        return (r.layout(t) orelse return null).size;
    }

    /// Run-time `@alignOf`: from the type table (`layout`).
    pub fn alignOf(r: *const Registry, t: TypeId) ?u64 {
        return (r.layout(t) orelse return null).alignment;
    }

    /// Run-time `@offsetOf`: field `name` of struct `t`, or of any part of
    /// class `t` (from the object's start: the part's offset added).
    pub fn offsetOf(r: *const Registry, t: TypeId, name: []const u8) ?u64 {
        const inf = r.get(t) orelse return null;
        switch (inf.type) {
            .@"struct" => |s| {
                for (s.fields) |f| if (std.mem.eql(u8, f.name, name)) return f.offset;
                return null;
            },
            .class => |c| {
                if (r.offsetOf(c.part, name)) |o| return c.part_offset + o;
                return if (c.parent != .none) r.offsetOf(c.parent, name) else null;
            },
            else => return null,
        }
    }

    /// Field `name` of object `obj` (its own part's or any part above):
    /// where it is and its type, read through the type table, so it works
    /// on a class only a file described (a composite's parameters by name).
    pub fn fieldOf(r: *const Registry, obj: Obj, name: []const u8) ?FieldAt {
        var at = obj.type;
        while (at != .none) {
            const c = (r.get(at) orelse return null).type.class;
            for (r.get(c.part).?.type.@"struct".fields) |f| if (std.mem.eql(u8, f.name, name)) {
                return .{ .ptr = obj.bytes() + c.part_offset + f.offset, .type = f.type };
            };
            at = c.parent;
        }
        return null;
    }

    /// A number at `ptr` of type `t` (an int, float, bool or enum) as f64;
    /// null for anything else.
    pub fn number(r: *const Registry, ptr: *anyopaque, t: TypeId) ?f64 {
        const inf = r.get(t) orelse return null;
        return switch (inf.type) {
            .int => |i| @floatFromInt(readInt(ptr, i, inf.size)),
            .float => |bits| switch (bits) {
                32 => @floatCast(@as(*const f32, @ptrCast(@alignCast(ptr))).*),
                64 => @as(*const f64, @ptrCast(@alignCast(ptr))).*,
                else => null,
            },
            .bool => if (@as(*const bool, @ptrCast(ptr)).*) 1 else 0,
            .@"enum" => |e| r.number(ptr, e.tag),
            else => null,
        };
    }

    /// Sets the number at `ptr` of type `t` (an int rounded and clamped to
    /// its range, a float, a bool: not zero); false if it is no number.
    pub fn setNumber(r: *const Registry, ptr: *anyopaque, t: TypeId, v: f64) bool {
        const inf = r.get(t) orelse return false;
        switch (inf.type) {
            .int => |i| {
                const lo: f64 = if (i.signedness == .signed) -std.math.ldexp(@as(f64, 1), @as(i32, i.bits) - 1) else 0;
                const hi: f64 = std.math.ldexp(@as(f64, 1), @as(i32, i.bits) - @as(i32, if (i.signedness == .signed) 1 else 0)) - 1;
                const n: i128 = @intFromFloat(@min(@max(@round(v), lo), @min(hi, 1.7e38)));
                const b: [*]u8 = @ptrCast(ptr);
                std.mem.writeVarPackedInt(b[0..inf.size], 0, @intCast(inf.size * 8), n, @import("builtin").cpu.arch.endian());
            },
            .float => |bits| switch (bits) {
                32 => @as(*f32, @ptrCast(@alignCast(ptr))).* = @floatCast(v),
                64 => @as(*f64, @ptrCast(@alignCast(ptr))).* = v,
                else => return false,
            },
            .bool => @as(*bool, @ptrCast(ptr)).* = v != 0,
            .@"enum" => |e| return r.setNumber(ptr, e.tag, v),
            else => return false,
        }
        return true;
    }

    /// A new object of `obj`'s class, its bytes copied (a shallow copy:
    /// for classes holding only values, as composites' parameters do).
    pub fn clone(r: *Registry, al: Allocator, obj: Obj) Error!Obj {
        const o = try r.create(al, obj.type);
        const n = @max(1, r.get(obj.type).?.size);
        @memcpy(o.bytes()[0..n], obj.bytes()[0..n]);
        return o;
    }

    /// Every type whose worked-out layout differs from the size and
    /// alignment it was given (Zig's, for a Zig type), each logged: 0 when
    /// the table and the compiler agree.
    pub fn checkLayouts(r: *const Registry) usize {
        var n: usize = 0;
        for (r.infos.items, 0..) |inf, i| {
            if (inf.type == .namespace) continue;
            const l = r.layout(@enumFromInt(i)) orelse continue;
            if (l.size != inf.size or l.alignment != inf.alignment.toByteUnits()) {
                log.warn("layout of {s}: {d} bytes aligned {d} from the table, given {d} aligned {d}", .{ inf.name, l.size, l.alignment, inf.size, inf.alignment.toByteUnits() });
                n += 1;
            }
        }
        return n;
    }

    fn expectLayout(r: *const Registry, t: TypeId, want: Layout) void {
        const got = r.layout(t) orelse return;
        if (!got.eql(want)) std.debug.panic("gom4z: layout of {s} from the table is {d} bytes aligned {d}; Zig's is {d} aligned {d}", .{ r.get(t).?.name, got.size, got.alignment, want.size, want.alignment });
    }

    // ---------------------------------------------------------- objects

    /// Whether `t` is `ancestor` or extends it.
    pub fn isA(r: *const Registry, t: TypeId, ancestor: TypeId) bool {
        const want = switch ((r.get(ancestor) orelse return false).type) {
            .class => |c| c.depth,
            else => return false,
        };
        const c = switch ((r.get(t) orelse return false).type) {
            .class => |c| c,
            else => return false,
        };
        return c.depth >= want and c.ancestors[want] == ancestor;
    }

    /// A new instance of class `t`, each part its class's
    /// defaults (a Zig class whose fields all have defaults; a run-time
    /// class's field by field), else zeroed.
    pub fn create(r: *Registry, al: Allocator, t: TypeId) Error!Obj {
        const inf = r.get(t) orelse return error.NoSuchType;
        if (inf.type != .class) return error.NotAClass;
        if (checks and r.structure_guard and !in_transaction_call) @panic("gom4z: object created outside a transaction (use Txns.create)");
        // At least one byte: every object has an address of its own.
        const size = @max(1, inf.size);
        const p = al.rawAlloc(size, inf.alignment, @returnAddress()) orelse return error.OutOfMemory;
        @memset(p[0..size], 0);
        var at = t;
        while (at != .none) {
            const c = r.get(at).?.type.class;
            if (c.defaults) |d| {
                const n = r.get(c.part).?.size;
                const src: [*]const u8 = @ptrCast(d);
                @memcpy(p[c.part_offset..][0..n], src[0..n]);
            } else for (r.get(c.part).?.type.@"struct".fields) |f| if (f.default) |d| {
                const src: [*]const u8 = @ptrCast(d);
                @memcpy(p[c.part_offset + f.offset ..][0..r.get(f.type).?.size], src);
            };
            at = c.parent;
        }
        const o: Obj = .{ .ptr = p, .type = t };
        if (checks and r.track) try r.live.put(al, o, .heap);
        return o;
    }

    /// Frees an instance: its size and alignment from its type.
    pub fn destroy(r: *Registry, al: Allocator, obj: Obj) void {
        const inf = r.get(obj.type).?;
        if (checks and r.structure_guard and !in_transaction_call) @panic("gom4z: object destroyed outside a transaction (use Txns.destroy)");
        if (checks) r.leaving(obj);
        al.rawFree(obj.bytes()[0..@max(1, inf.size)], inf.alignment, @returnAddress());
    }

    /// Class `level`'s part of `obj` as bytes, if `obj` is one.
    pub fn part(r: *const Registry, obj: Obj, level: TypeId) ?[]u8 {
        if (!r.isA(obj.type, level)) return null;
        const c = r.get(level).?.type.class;
        return obj.bytes()[c.part_offset..][0..r.get(c.part).?.size];
    }

    /// Class `T`'s part of `obj` (a `*T`), if `obj` is one.
    pub fn partAs(r: *const Registry, comptime T: type, obj: Obj) ?*T {
        const t = r.idOf(T) orelse return null;
        const b = r.part(obj, t) orelse return null;
        return @ptrCast(@alignCast(b.ptr));
    }

    /// The chain from the root to class `t`, into `out` (root first).
    pub fn chain(r: *const Registry, t: TypeId, out: []TypeId) []TypeId {
        const c = switch ((r.get(t) orelse return out[0..0]).type) {
            .class => |c| c,
            else => return out[0..0],
        };
        const n = @min(@as(usize, c.depth) + 1, out.len);
        var at = t;
        var i: usize = c.depth + 1;
        while (i > 0) {
            i -= 1;
            if (i < n) out[i] = at;
            at = r.get(at).?.type.class.parent;
        }
        return out[0..n];
    }

    // ------------------------------------------------------------ walks

    /// One field (or element) a walk reaches.
    pub const Visit = struct {
        /// Its name (an element: its parent's), its type, its bytes.
        name: []const u8,
        type: TypeId,
        ptr: *anyopaque,
        depth: u16,
        notes: Notes = .{},
        /// The element's index in an array or slice; null for a field.
        index: ?usize = null,
    };

    /// Visits `obj`'s parts, root first, and each field within them,
    /// depth-first (through structs, arrays, slices, optionals and tagged
    /// unions' active fields). `f(ctx, visit)` returns false to skip what
    /// is inside the value visited. References are visited, not followed.
    pub fn walk(r: *const Registry, obj: Obj, ctx: anytype, comptime f: fn (@TypeOf(ctx), Visit) bool) void {
        var buf: [32]TypeId = undefined;
        for (r.chain(obj.type, &buf)) |lv| {
            const c = r.get(lv).?.type.class;
            const p = obj.bytes();
            const v: Visit = .{ .name = r.get(lv).?.name, .type = c.part, .ptr = @ptrCast(p + c.part_offset), .depth = 0 };
            if (f(ctx, v)) r.walkInside(v, ctx, f);
        }
    }

    /// Visits what is inside value `v` (of a struct, array, …).
    pub fn walkInside(r: *const Registry, v: Visit, ctx: anytype, comptime f: fn (@TypeOf(ctx), Visit) bool) void {
        const inf = r.get(v.type) orelse return;
        const base: [*]u8 = @ptrCast(v.ptr);
        const d = v.depth + 1;
        switch (inf.type) {
            .@"struct" => |s| for (s.fields) |fd| {
                const x: Visit = .{ .name = fd.name, .type = fd.type, .ptr = @ptrCast(base + fd.offset), .depth = d, .notes = fd.notes };
                if (f(ctx, x)) r.walkInside(x, ctx, f);
            },
            .array => |a| {
                const sz = r.get(a.child).?.size;
                for (0..a.len) |i| {
                    const x: Visit = .{ .name = v.name, .type = a.child, .ptr = @ptrCast(base + i * sz), .depth = d, .index = i };
                    if (f(ctx, x)) r.walkInside(x, ctx, f);
                }
            },
            .pointer => |p| if (p.size == .one and p.child != .none) {
                const one: *const *anyopaque = @ptrCast(@alignCast(v.ptr));
                const x: Visit = .{ .name = v.name, .type = p.child, .ptr = one.*, .depth = d };
                if (f(ctx, x)) r.walkInside(x, ctx, f);
            } else if (p.size == .slice and p.child != .none) {
                const sl: *const []u8 = @ptrCast(@alignCast(v.ptr));
                const sz = r.get(p.child).?.size;
                if (sz == 0) return;
                for (0..sl.len) |i| {
                    const x: Visit = .{ .name = v.name, .type = p.child, .ptr = @ptrCast(sl.ptr + i * sz), .depth = d, .index = i };
                    if (f(ctx, x)) r.walkInside(x, ctx, f);
                }
            },
            .optional => |o| if (o.get(v.ptr)) |pp| {
                const x: Visit = .{ .name = v.name, .type = o.child, .ptr = pp, .depth = d };
                if (f(ctx, x)) r.walkInside(x, ctx, f);
            },
            .@"union" => |u| if (u.reachable()) {
                const i = u.active(v.ptr);
                const fd = u.fields[i];
                const x: Visit = .{ .name = fd.name, .type = fd.type, .ptr = u.payload(v.ptr), .depth = d };
                if (f(ctx, x)) r.walkInside(x, ctx, f);
            },
            else => {},
        }
    }

    /// Each object `obj` refers to through a `Ref` (its parts, inside
    /// whatever they hold): `f(ctx, target)`. Skips values that cannot
    /// hold one.
    pub fn eachRef(r: *const Registry, obj: Obj, ctx: anytype, comptime f: fn (@TypeOf(ctx), Obj) void) void {
        const Ctx = struct {
            r: *const Registry,
            inner: @TypeOf(ctx),
            fn visit(c: *const @This(), v: Visit) bool {
                const inf = c.r.get(v.type).?;
                if (inf.type == .ref) {
                    const p: *const RefSlot = @ptrCast(@alignCast(v.ptr));
                    if (p.get()) |t| f(c.inner, t);
                    return false;
                }
                return inf.holds_refs;
            }
        };
        const c: Ctx = .{ .r = r, .inner = ctx };
        r.walk(obj, &c, Ctx.visit);
    }

    /// As `eachRef`, leaving out fields noted `unsaved` (what a file
    /// holds: serialization writes the objects these reach).
    pub fn eachSavedRef(r: *const Registry, obj: Obj, ctx: anytype, comptime f: fn (@TypeOf(ctx), Obj) void) void {
        const Ctx = struct {
            r: *const Registry,
            inner: @TypeOf(ctx),
            fn visit(c: *const @This(), v: Visit) bool {
                if (v.notes.unsaved) return false;
                const inf = c.r.get(v.type).?;
                if (inf.codec != null) return false;
                if (inf.type == .ref) {
                    const p: *const RefSlot = @ptrCast(@alignCast(v.ptr));
                    if (p.get()) |t| f(c.inner, t);
                    return false;
                }
                return inf.holds_refs;
            }
        };
        const c: Ctx = .{ .r = r, .inner = ctx };
        r.walk(obj, &c, Ctx.visit);
    }

    /// Each reference `obj` holds, as the slot holding it (inside `obj`,
    /// or in a slice it holds): `f(ctx, slot)`. A slot may be null, or be
    /// rewritten (to move what it refers to).
    pub fn eachRefSlot(r: *const Registry, obj: Obj, ctx: anytype, comptime f: fn (@TypeOf(ctx), *RefSlot) void) void {
        const Ctx = struct {
            r: *const Registry,
            inner: @TypeOf(ctx),
            fn visit(c: *const @This(), v: Visit) bool {
                const inf = c.r.get(v.type).?;
                if (inf.type == .ref) {
                    f(c.inner, @ptrCast(@alignCast(v.ptr)));
                    return false;
                }
                return inf.holds_refs;
            }
        };
        const c: Ctx = .{ .r = r, .inner = ctx };
        r.walk(obj, &c, Ctx.visit);
    }

    fn report(r: *Registry, e: Escape) void {
        r.escape_count += 1;
        r.last_escape = e;
        var b1: [128]u8 = undefined;
        var b2: [128]u8 = undefined;
        std.log.scoped(.gom).warn("escape: a {s} ({s}) refers to a {s} ({s}) that may not outlive it", .{
            r.qualifiedName(e.from.type, &b1), @tagName(e.from_segment), r.qualifiedName(e.to.type, &b2), @tagName(e.to_segment),
        });
    }

    /// Debug builds: reports each reference `obj` holds that escapes
    /// (`escapes`); returns how many.
    pub fn checkRefs(r: *Registry, obj: Obj) usize {
        if (!checks) return 0;
        const C = struct {
            r: *Registry,
            from: Obj,
            n: usize = 0,
            fn f(c: *@This(), to: Obj) void {
                const fs = c.r.segmentOf(c.from);
                const ts = c.r.segmentOf(to);
                if (!escapesBy(c.from, fs, to, ts)) return;
                c.n += 1;
                c.r.report(.{ .from = c.from, .to = to, .from_segment = fs, .to_segment = ts });
            }
        };
        var c: C = .{ .r = r, .from = obj };
        r.eachRef(obj, &c, C.f);
        return c.n;
    }

    /// The segment object `o` lives in (debug builds, objects entered in
    /// `live`; `.unknown` otherwise).
    pub fn segmentOf(r: *const Registry, o: Obj) Segment {
        if (!checks) return .unknown;
        return r.live.get(o) orelse .unknown;
    }

    /// Debug builds, at a safepoint: every live object's references
    /// checked; returns the escapes found.
    pub fn verify(r: *Registry) usize {
        if (!checks) return 0;
        var n: usize = 0;
        var it = r.live.keyIterator();
        while (it.next()) |h| n += r.checkRefs(h.*);
        return n;
    }

    /// `obj` is about to stop existing (destroyed, or its stack frame or
    /// scope ending): every live object still referring to it is an
    /// escape, reported now. Debug builds only.
    fn leaving(r: *Registry, obj: Obj) void {
        _ = r.live.remove(obj);
        var it = r.live.keyIterator();
        while (it.next()) |h| _ = r.checkRefsTo(h.*, obj);
    }

    fn checkRefsTo(r: *Registry, from: Obj, gone: Obj) usize {
        const C = struct {
            r: *Registry,
            from: Obj,
            gone: Obj,
            n: usize = 0,
            fn f(c: *@This(), to: Obj) void {
                if (!to.eql(c.gone)) return;
                c.n += 1;
                c.r.report(.{ .from = c.from, .to = to, .from_segment = c.r.segmentOf(c.from), .to_segment = .gone });
            }
        };
        var c: C = .{ .r = r, .from = from, .gone = gone };
        r.eachRef(from, &c, C.f);
        return c.n;
    }

    /// `v`'s value as text, for what is shown by name (primitives, enums,
    /// references, slices of bytes); null for what has fields.
    pub fn format(r: *const Registry, v: Visit, w: *std.Io.Writer) std.Io.Writer.Error!bool {
        const inf = r.get(v.type) orelse return false;
        switch (inf.type) {
            .void => try w.writeAll("{}"),
            .bool => try w.print("{}", .{@as(*const bool, @ptrCast(v.ptr)).*}),
            .int => |i| {
                const n = readInt(v.ptr, i, inf.size);
                if (v.notes.id_of != .none) {
                    try w.print("#{x}", .{@as(u128, @bitCast(n))});
                } else if (v.notes.index_of != .none) {
                    if (n < 0 or n == std.math.maxInt(u32) or (inf.size == 8 and n == std.math.maxInt(u64))) try w.writeAll("@none") else try w.print("@{d}", .{n});
                } else try w.print("{d}", .{n});
            },
            .float => |bits| switch (bits) {
                32 => try w.print("{d}", .{@as(*const f32, @ptrCast(@alignCast(v.ptr))).*}),
                64 => try w.print("{d}", .{@as(*const f64, @ptrCast(@alignCast(v.ptr))).*}),
                else => try w.writeAll("(float)"),
            },
            .@"enum" => |e| {
                const tag = r.get(e.tag).?;
                const n: i64 = @truncate(readInt(v.ptr, tag.type.int, tag.size));
                if (e.nameOf(n)) |name| try w.print(".{s}", .{name}) else try w.print("@{d}", .{n});
            },
            .ref => |c| {
                const p: *const RefSlot = @ptrCast(@alignCast(v.ptr));
                var b: [128]u8 = undefined;
                if (p.get()) |t| try w.print("-> {s}", .{r.qualifiedName(t.type, &b)}) else try w.print("-> null ({s})", .{r.qualifiedName(c, &b)});
            },
            .pointer => |p| {
                if (p.size == .slice and p.child != .none and r.get(p.child).?.type == .int and r.get(p.child).?.size == 1) {
                    const sl: *const []const u8 = @ptrCast(@alignCast(v.ptr));
                    try w.print("\"{s}\"", .{sl.*});
                } else if (p.size == .slice) {
                    const sl: *const []const u8 = @ptrCast(@alignCast(v.ptr));
                    try w.print("[{d}]", .{sl.len});
                } else return false;
            },
            .optional => |o| {
                if (o.get(v.ptr) == null) {
                    try w.writeAll("null");
                    return true;
                }
                return false;
            },
            .@"opaque" => try w.writeAll("(opaque)"),
            else => return false,
        }
        return true;
    }
};

fn readInt(p: *anyopaque, i: Int, size: u32) i128 {
    // In the host's byte order, its whole size.
    const src: [*]const u8 = @ptrCast(p);
    const u = std.mem.readVarInt(u128, src[0..@min(size, 16)], @import("builtin").cpu.arch.endian());
    if (i.signedness == .unsigned or i.bits == 0 or i.bits >= 128) return @bitCast(u);
    const shift: u7 = @intCast(128 - @as(u8, @intCast(i.bits)));
    return @as(i128, @bitCast(u << shift)) >> shift;
}

/// Class `C`'s instance layout, worked out at compile time by the same
/// rule `Registry` uses (each part from the root down, each at
/// its own alignment): the chain of part types, their offsets, the size.
pub fn layoutOf(comptime C: type) struct { chain: []const type, offsets: []const usize, size: usize, alignment: usize } {
    comptime {
        var types: []const type = &.{};
        var T = C;
        while (true) {
            types = &[_]type{T} ++ types;
            if (!@hasField(@TypeOf(T._class), "extends")) break;
            T = T._class.extends;
        }
        var offsets: [types.len]usize = undefined;
        var end: usize = 0;
        var al: usize = 1;
        for (types, 0..) |P, i| {
            offsets[i] = std.mem.alignForward(usize, end, @alignOf(P));
            end = offsets[i] + @sizeOf(P);
            al = @max(al, @alignOf(P));
        }
        const final = offsets;
        return .{ .chain = types, .offsets = &final, .size = std.mem.alignForward(usize, end, al), .alignment = al };
    }
}

/// An instance of class `C` as a plain Zig value (Mnemopyx, 2026-12-19:
/// objects are essentially structs, not forced into a collected heap):
/// it may live in `.data`, on the stack, inside another struct, or wherever
/// an allocator puts it. Its bytes are laid out exactly as `Registry.create`
/// lays out an instance of `C`, so `obj(r)` is a full object to the
/// registry (which knows `C`); `part(P)` reaches a part at an
/// offset known at compile time, with no lookup.
pub fn Instance(comptime C: type) type {
    const L = comptime layoutOf(C);
    return struct {
        const I = @This();
        /// The class it is an instance of (for reflection: `reflect.zig`).
        pub const gom_instance_of = C;
        bytes: [L.size]u8 align(L.alignment) = @splat(0),

        /// An instance holding `parts` (one value per class, root first).
        /// A static one is zeroed at start and set at run time: Zig lays
        /// parts out itself, so their bytes can't be fixed at compile time
        /// unless every part is an `extern struct`.
        pub fn init(parts: anytype) I {
            var i: I = .{};
            inline for (L.chain, 0..) |P, k| i.part(P).* = parts[k];
            return i;
        }

        /// It as an object of `r` (which knows `C`): its address and type.
        pub fn obj(i: *I, r: *const Registry) Obj {
            return .{ .ptr = @ptrCast(&i.bytes), .type = r.idOf(C).? };
        }

        /// Debug builds: enters it in `r`'s live objects, living in
        /// `segment` (`.stack` or `.static`). A stack one is `release`d
        /// before its scope ends (`defer i.release(r)`). The object itself
        /// holds no type: whoever refers to it holds that.
        pub fn bind(i: *I, r: *Registry, al: Allocator, segment: Segment) Allocator.Error!void {
            if (checks and r.track) try r.live.put(al, i.obj(r), segment);
        }

        /// Its scope is ending: debug builds report every live object still
        /// referring to it (a stack escape caught as it happens).
        pub fn release(i: *I, r: *Registry) void {
            if (checks) r.leaving(i.obj(r));
        }

        /// Class `P`'s part (`C` or a class above it).
        pub fn part(i: *I, comptime P: type) *P {
            inline for (L.chain, L.offsets) |Q, off| {
                if (Q == P) return @ptrCast(@alignCast(&i.bytes[off]));
            }
            @compileError(@typeName(P) ++ " is not " ++ @typeName(C) ++ " or above it");
        }
    };
}

/// Whether `T` declares itself an object of the model.
/// A static type table (Mnemopyx, 2026-12-19: step 1 toward Graven's
/// move): the tagged classes a program knows at compile time, and every
/// class they extend, each given a `TypeId` fixed at compile time (0, 1,
/// … in `types` order: base classes first). `register` puts them in an
/// empty registry in that order; then `id(T)` is a constant and
/// `partAs(T, obj)` reaches a part at a compile-time offset after one
/// `isA` (a walk up the chain by index, no hashing). Classes defined at
/// run time and other Zig types still come later, with IDs after these.
pub fn Static(comptime classes: anytype) type {
    const list = comptime closure(classes);
    return struct {
        /// Every class in the table, base classes first: `types[i]` has ID i.
        pub const types = list;

        fn key() usize {
            return @intFromPtr(&anchor);
        }
        var anchor: u8 = 0;

        /// Class `T`'s ID, at compile time.
        pub fn id(comptime T: type) TypeId {
            return comptime idIn(list, T);
        }

        /// Puts the table's classes into `r`, which must be empty, at
        /// their fixed IDs.
        pub fn register(r: *Registry, al: Allocator) Error!void {
            if (r.infos.items.len != 0) return error.NotEmpty;
            inline for (list) |C| {
                const t = try r.add(al, .{ .name = "", .size = 0, .alignment = .@"1", .type = .@"opaque" });
                try r.zig.put(al, Registry.zigKey(C), t);
                try r.pending.put(al, t, {});
            }
            inline for (list, 0..) |C, i| {
                const t = try r.class(al, C);
                std.debug.assert(t == @as(TypeId, @enumFromInt(i)));
            }
            r.static_key = key();
        }

        /// Whether `obj` is a `T` (or extends it).
        pub fn isA(r: *const Registry, obj: Obj, comptime T: type) bool {
            if (obj.type == comptime id(T)) return true;
            return r.isA(obj.type, comptime id(T));
        }

        /// Class `T`'s part of `obj`, if `obj` is one: at its compile-time
        /// offset (the same in every class extending `T`).
        pub fn partAs(r: *const Registry, comptime T: type, obj: Obj) ?*T {
            if (checks) std.debug.assert(r.static_key == key());
            if (!isA(r, obj, T)) return null;
            const L = comptime layoutOf(T);
            return @ptrCast(@alignCast(obj.bytes() + L.offsets[L.offsets.len - 1]));
        }

        /// The part a typed reference refers to, at its compile-time offset.
        pub fn deref(r: *const Registry, ref: anytype) ?*@TypeOf(ref).Target {
            return partAs(r, @TypeOf(ref).Target, ref.obj() orelse return null);
        }

        /// A new `T` made by `al`, every part its defaults (else zeroed).
        pub fn create(r: *Registry, al: Allocator, comptime T: type) Error!Obj {
            return r.create(al, comptime id(T));
        }
    };
}

fn idIn(comptime list: []const type, comptime T: type) TypeId {
    @setEvalBranchQuota(100_000);
    for (list, 0..) |C, i| if (C == T) return @enumFromInt(i);
    @compileError(@typeName(T) ++ " is not in this static type table");
}

/// `classes` and every class they extend, each once, base classes first.
fn closure(comptime classes: anytype) []const type {
    comptime {
        @setEvalBranchQuota(100_000);
        var out: []const type = &.{};
        for (classes) |C| {
            if (!isClass(C)) @compileError(@typeName(C) ++ " is not tagged: add `pub const _class = .{};`");
            var chain_: []const type = &.{};
            var T = C;
            while (true) {
                chain_ = &[_]type{T} ++ chain_;
                if (!@hasField(@TypeOf(T._class), "extends")) break;
                T = T._class.extends;
            }
            for (chain_) |X| {
                for (out) |Y| {
                    if (X == Y) break;
                } else out = out ++ &[_]type{X};
            }
        }
        const final = out[0..out.len].*;
        return &final;
    }
}

pub fn isClass(comptime T: type) bool {
    return @typeInfo(T) == .@"struct" and @hasDecl(T, "_class") and !@hasDecl(T, "gom_ref_target");
}

/// Whether a field of type `T` is noted `unsaved` without being told so: a
/// pointer that may point anywhere, or a function. A file can hold neither.
/// Slices, `Ref(C)` and a pointer to one constant value are not among
/// them: what they lead to can be saved.
pub fn neverSaved(comptime T: type) bool {
    return switch (@typeInfo(T)) {
        .@"fn", .@"opaque" => true,
        .optional => |o| neverSaved(o.child),
        .array => |a| neverSaved(a.child),
        .pointer => |p| switch (p.size) {
            .slice => false,
            .many, .c => true,
            .one => !p.attrs.@"const" or isClass(p.child) or neverSaved(p.child),
        },
        .@"struct" => @hasDecl(T, "gom_fn"),
        else => false,
    };
}

/// A `std.ArrayList` (or one like it: `items` a slice, `capacity`, a
/// `Slice` declaration).
fn isList(comptime T: type) bool {
    return @hasField(T, "items") and @hasField(T, "capacity") and @hasDecl(T, "Slice") and
        @typeInfo(@FieldType(T, "items")) == .pointer and @typeInfo(@FieldType(T, "items")).pointer.size == .slice;
}

/// Saved in a form of its own: `File`, `toFile(v, al) !File`,
/// `fromFile(f, al) !T`.
fn hasCodec(comptime T: type) bool {
    return @hasDecl(T, "File") and @TypeOf(T.File) == type and @hasDecl(T, "toFile") and @hasDecl(T, "fromFile");
}

fn allDefaults(comptime T: type) bool {
    const s = @typeInfo(T).@"struct";
    for (s.field_attrs) |fa| if (fa.default_value_ptr == null) return false;
    return true;
}

fn DefaultOf(comptime T: type) type {
    return struct {
        const value: T = .{};
    };
}

fn hasSize(comptime T: type) bool {
    return switch (@typeInfo(T)) {
        .@"opaque", .@"fn", .type, .comptime_int, .comptime_float, .enum_literal, .noreturn, .undefined, .null => false,
        else => true,
    };
}

/// A struct, union, enum or opaque type the source never named: the
/// compiler calls it `Owner__union_7415`, a number any edit moves.
fn isAnonymous(comptime T: type) bool {
    switch (@typeInfo(T)) {
        .@"struct", .@"union", .@"enum", .@"opaque" => {},
        else => return false,
    }
    @setEvalBranchQuota(100_000);
    const n = @typeName(T);
    inline for (.{ "__struct_", "__union_", "__enum_", "__opaque_" }) |k| {
        if (comptime std.mem.indexOf(u8, n, k) != null) return true;
    }
    return false;
}

/// An optional, array or pointer of an anonymous type (at any depth).
fn holdsAnonymous(comptime T: type) bool {
    const C = switch (@typeInfo(T)) {
        .optional => |o| o.child,
        .array => |a| a.child,
        .pointer => |p| p.child,
        else => return false,
    };
    return isAnonymous(C) or holdsAnonymous(C);
}

pub fn shortName(comptime T: type) []const u8 {
    const full = @typeName(T);
    // The last part outside brackets: `space_list.Canvas` -> `Canvas`.
    comptime var depth = 0;
    comptime var start = 0;
    inline for (full, 0..) |ch, i| {
        switch (ch) {
            '(', '[', '{' => depth += 1,
            ')', ']', '}' => depth -= 1,
            '.' => if (depth == 0) {
                start = i + 1;
            },
            else => {},
        }
    }
    return full[start..];
}

fn EnumNames(comptime T: type) type {
    const e = @typeInfo(T).@"enum";
    return struct {
        const names: [e.field_names.len][]const u8 = blk: {
            var a: [e.field_names.len][]const u8 = undefined;
            for (e.field_names, 0..) |n, i| a[i] = n;
            break :blk a;
        };
        const values: [e.field_values.len]i64 = blk: {
            var a: [e.field_values.len]i64 = undefined;
            // The low 64 bits, as values are read (`enum(u64)` maxInt among them).
            for (e.field_values, 0..) |v, i| a[i] = if (v < 0) v else @bitCast(@as(u64, v & std.math.maxInt(u64)));
            break :blk a;
        };
    };
}

fn UnionAccessOf(comptime U: type) type {
    const u = @typeInfo(U).@"union";
    return struct {
        fn active(p: *const anyopaque) u32 {
            @setEvalBranchQuota(100_000);
            const x: *const U = @ptrCast(@alignCast(p));
            const tag = std.meta.activeTag(x.*);
            inline for (u.field_names, 0..) |n, i| {
                if (tag == @field(u.tag_type.?, n)) return i;
            }
            unreachable;
        }
        fn payload(p: *anyopaque) *anyopaque {
            @setEvalBranchQuota(100_000);
            const x: *U = @ptrCast(@alignCast(p));
            switch (x.*) {
                inline else => |*pl| return @ptrCast(pl),
            }
        }
        fn activate(p: *anyopaque, i: u32) *anyopaque {
            @setEvalBranchQuota(100_000);
            const x: *U = @ptrCast(@alignCast(p));
            switch (i) {
                inline 0...u.field_names.len - 1 => |k| {
                    x.* = @unionInit(U, u.field_names[k], undefined);
                    const pl = &@field(x.*, u.field_names[k]);
                    @memset(std.mem.asBytes(pl), 0);
                    return @ptrCast(pl);
                },
                else => unreachable,
            }
        }
        const access: UnionAccess = .{ .active = active, .payload = payload, .activate = activate };
    };
}

fn OptionalAccessOf(comptime O: type) type {
    return struct {
        fn some(p: *anyopaque) ?*anyopaque {
            const x: *O = @ptrCast(@alignCast(p));
            if (x.*) |*v| return @ptrCast(v);
            return null;
        }
        fn set(p: *anyopaque, on: bool) ?*anyopaque {
            const x: *O = @ptrCast(@alignCast(p));
            if (!on) {
                x.* = null;
                return null;
            }
            const C = @typeInfo(O).optional.child;
            // A pointer's or slice's: null is the zero address, the
            // payload the optional itself (set by whoever fills it).
            if (comptime rules.zeroNull(C)) {
                @memset(std.mem.asBytes(x), 0);
                return p;
            }
            x.* = @as(C, undefined);
            const v = &x.*.?;
            @memset(std.mem.asBytes(v), 0);
            return @ptrCast(v);
        }
    };
}

// ----------------------------------------------------------------- tests

const Shape = union(enum) { circle: f64, rect: struct { w: f64, h: f64 } };

const Space = struct {
    pub const _class = .{};
    pub const _fields = .{ .cache = .unsaved };
    id: u128 = 0,
    name: []const u8 = "",
    cache: u32 = 0,
};

const Canvas = struct {
    pub const _class = .{ .extends = Space };
    units: enum { mm, in } = .mm,
    bound: ?[4]f64 = null,
    shape: Shape = .{ .circle = 1 },
};

const Frame = struct {
    pub const _class = .{ .name = "WorkArea", .extends = Canvas };
    pub const _fields = .{ .home = .{ .id_of = Space } };
    margin: u8 = 0,
    home: u128 = 0,
    shown_in: Ref(Space) = .{},
    insets: []const Ref(Space) = &.{},
};

const Sketch = struct {
    pub const _class = .{ .extends = Space };
    version: u32 = 0,
};

test "tagged Zig structs become classes; parts follow one another" {
    const al = std.testing.allocator;
    var r: Registry = .{};
    defer r.deinit(al);
    const frame = try r.class(al, Frame);
    const space = r.idOf(Space).?;
    const canvas = r.idOf(Canvas).?;
    const sketch = try r.class(al, Sketch);
    try std.testing.expect(r.isA(frame, space) and r.isA(frame, canvas));
    try std.testing.expect(!r.isA(sketch, canvas));
    try std.testing.expectEqual(frame, r.lookup(.none, "WorkArea").?);
    try std.testing.expectEqual(canvas, r.lookup(.none, "Canvas").?);
    // Size and offsets per type, from Zig's own layout.
    const fc = r.get(frame).?.type.class;
    const cc = r.get(canvas).?.type.class;
    try std.testing.expect(fc.part_offset >= cc.part_offset + @sizeOf(Canvas));
    try std.testing.expectEqual(@as(u32, @sizeOf(Frame)), r.get(fc.part).?.size);
    const fields = r.get(fc.part).?.type.@"struct".fields;
    try std.testing.expectEqualStrings("home", fields[1].name);
    try std.testing.expectEqual(@as(u32, @offsetOf(Frame, "home")), fields[1].offset);
    try std.testing.expectEqual(space, fields[1].notes.id_of);
    try std.testing.expect(r.get(r.idOf(Space).?).?.type.class.part != .none);
    try std.testing.expect(r.get(frame).?.holds_refs and !r.get(sketch).?.holds_refs);

    const a = try r.create(al, frame);
    defer r.destroy(al, a);
    const b = try r.create(al, sketch);
    defer r.destroy(al, b);
    r.partAs(Space, a).?.* = .{ .id = 7, .name = "Frame1" };
    r.partAs(Canvas, a).?.* = .{ .bound = .{ 0, 0, 120, 150 }, .shape = .{ .rect = .{ .w = 2, .h = 3 } } };
    const refs = [_]Ref(Space){ .of(b), .{} };
    r.partAs(Frame, a).?.* = .{ .margin = 3, .home = 9, .shown_in = .of(b), .insets = &refs };
    r.partAs(Space, b).?.* = .{ .id = 8, .name = "Sketch1" };
    try std.testing.expect(r.partAs(Canvas, b) == null);
    try std.testing.expectEqualStrings("Frame1", r.partAs(Space, a).?.name);

    // Every reference it holds, through its slice too.
    var n: usize = 0;
    r.eachRef(a, &n, struct {
        fn f(c: *usize, t: Obj) void {
            _ = t;
            c.* += 1;
        }
    }.f);
    try std.testing.expectEqual(@as(usize, 2), n);
    // Let go before `b` is destroyed (else an escape, rightly).
    r.partAs(Frame, a).?.shown_in = .{};
    r.partAs(Frame, a).?.insets = &.{};
}

test "references in std.json: by the host's IDs" {
    const al = std.testing.allocator;
    var r: Registry = .{};
    defer r.deinit(al);
    const sketch = try r.class(al, Sketch);
    const b = try r.create(al, sketch);
    defer r.destroy(al, b);
    r.partAs(Space, b).?.* = .{ .id = 8, .name = "Sketch1" };
    const Host = struct {
        r: *Registry,
        obj: Obj,
        fn idOf(ctx: *anyopaque, obj: Obj) ?u128 {
            const h: *@This() = @ptrCast(@alignCast(ctx));
            return h.r.partAs(Space, obj).?.id;
        }
        fn find(ctx: *anyopaque, class: []const u8, id: u128) ?Obj {
            const h: *@This() = @ptrCast(@alignCast(ctx));
            if (!std.mem.eql(u8, class, @typeName(Space))) return null;
            return if (h.r.partAs(Space, h.obj).?.id == id) h.obj else null;
        }
    };
    const V = struct { to: Ref(Space) = .{}, none: Ref(Space) = .{} };
    var out: std.Io.Writer.Allocating = .init(al);
    defer out.deinit();
    // Refused without a host.
    try std.testing.expectError(error.WriteFailed, std.json.Stringify.value(V{ .to = .of(b) }, .{}, &out.writer));
    out.clearRetainingCapacity();
    var host: Host = .{ .r = &r, .obj = b };
    json_refs = .{ .ctx = &host, .idOf = Host.idOf, .find = Host.find };
    defer json_refs = null;
    try std.json.Stringify.value(V{ .to = .of(b) }, .{}, &out.writer);
    try std.testing.expectEqualStrings("{\"to\":8,\"none\":null}", out.written());
    const back = try std.json.parseFromSlice(V, al, out.written(), .{});
    defer back.deinit();
    try std.testing.expect(back.value.to.obj().?.eql(b) and back.value.none.obj() == null);
    try std.testing.expectError(error.InvalidEnumTag, std.json.parseFromSlice(V, al, "{\"to\":9}", .{}));
}

test "the whole object inspected by name and type" {
    const al = std.testing.allocator;
    var r: Registry = .{};
    defer r.deinit(al);
    const frame = try r.class(al, Frame);
    const a = try r.create(al, frame);
    defer r.destroy(al, a);
    r.partAs(Space, a).?.* = .{ .id = 7, .name = "Frame1" };
    r.partAs(Canvas, a).?.* = .{ .units = .in, .bound = .{ 0, 0, 120, 150 }, .shape = .{ .rect = .{ .w = 2, .h = 3 } } };
    r.partAs(Frame, a).?.* = .{ .margin = 3, .shown_in = .of(a) };
    var out: std.Io.Writer.Allocating = .init(al);
    defer out.deinit();
    const Dump = struct {
        r: *const Registry,
        w: *std.Io.Writer,
        fn visit(d: *const @This(), v: Registry.Visit) bool {
            d.w.splatByteAll(' ', v.depth * 2) catch {};
            if (v.index) |i| d.w.print("[{d}]", .{i}) catch {} else d.w.writeAll(v.name) catch {};
            d.w.writeAll(if (v.notes.unsaved) " (unsaved)" else "") catch {};
            d.w.writeAll(": ") catch {};
            const shown = d.r.format(v, d.w) catch false;
            d.w.writeByte('\n') catch {};
            return !shown;
        }
    };
    r.walk(a, &Dump{ .r = &r, .w = &out.writer }, Dump.visit);
    const text = out.written();
    try std.testing.expect(std.mem.indexOf(u8, text, "name: \"Frame1\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "cache (unsaved): 0") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "units: .in") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "w: 2") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "[3]: 150") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "shown_in: -> WorkArea") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "home: #") != null);
}

test "a class defined at run time extends a Zig one, named in its namespace" {
    const al = std.testing.allocator;
    var r: Registry = .{};
    defer r.deinit(al);
    const space = try r.class(al, Space);
    const ext = try r.namespace(al, .none, "gridfinity");
    const f64_t = try r.zigType(al, f64);
    const ref_t = try r.zigType(al, Ref(Space));
    const bin = try r.defineClass(al, "Bin", ext, space, &.{
        .{ .name = "height", .type = f64_t, .offset = 0 },
        .{ .name = "base", .type = ref_t, .offset = 8 },
    }, 24, .@"8");
    try std.testing.expect(r.isA(bin, space));
    try std.testing.expectEqual(bin, r.lookup(ext, "Bin").?);
    try std.testing.expect(r.lookup(.none, "Bin") == null);
    try std.testing.expectEqual(space, r.resolve(ext, "Space").?);
    var b: [64]u8 = undefined;
    try std.testing.expectEqualStrings("gridfinity.Bin", r.qualifiedName(bin, &b));
    try std.testing.expect(r.get(bin).?.holds_refs);
    // Two extensions may each have a Bin.
    const other = try r.namespace(al, .none, "other");
    _ = try r.defineClass(al, "Bin", other, space, &.{}, 0, .@"1");
    try std.testing.expectError(error.Duplicate, r.defineClass(al, "Bin", ext, space, &.{}, 0, .@"1"));
    const o = try r.create(al, bin);
    defer r.destroy(al, o);
    @as(*f64, @ptrCast(@alignCast(r.part(o, bin).?.ptr))).* = 42;
    try std.testing.expectEqual(bin, o.type);
}

var global_frame: Instance(Frame) = .{};

test "objects are structs: static, on the stack, by an allocator" {
    const al = std.testing.allocator;
    var r: Registry = .{};
    defer r.deinit(al);
    const frame = try r.class(al, Frame);
    // The same layout as the registry's.
    const L = comptime layoutOf(Frame);
    try std.testing.expectEqual(@as(usize, r.get(frame).?.size), L.size);
    try std.testing.expectEqual(@as(usize, r.get(frame).?.type.class.part_offset), L.offsets[2]);
    // On the stack.
    var local: Instance(Frame) = .init(.{ Space{ .id = 1, .name = "OnStack" }, Canvas{ .units = .in }, Frame{} });
    try local.bind(&r, al, .stack);
    defer local.release(&r);
    try std.testing.expectEqualStrings("OnStack", r.partAs(Space, local.obj(&r)).?.name);
    try std.testing.expect(r.isA(local.obj(&r).type, r.idOf(Canvas).?));
    // In static memory (zeroed at start, its parts set at run time).
    global_frame = .init(.{ Space{ .id = 3, .name = "InData" }, Canvas{}, Frame{ .margin = 5 } });
    try global_frame.bind(&r, al, .static);
    defer global_frame.release(&r);
    try std.testing.expectEqual(@as(u8, 5), r.partAs(Frame, global_frame.obj(&r)).?.margin);
    try std.testing.expectEqual(@as(u8, 5), global_frame.part(Frame).margin);
    // One refers to another wherever each lives.
    local.part(Frame).shown_in = .of(global_frame.obj(&r));
    var n: usize = 0;
    r.eachRef(local.obj(&r), &n, struct {
        fn f(c: *usize, t: Obj) void {
            _ = t;
            c.* += 1;
        }
    }.f);
    try std.testing.expectEqual(@as(usize, 1), n);
    local.part(Frame).shown_in = .{};
}

fn leaky(r: *Registry, al: Allocator, keeper: Obj) !void {
    var local: Instance(Sketch) = .init(.{ Space{ .id = 11, .name = "Temp" }, Sketch{} });
    try local.bind(r, al, .stack);
    defer local.release(r);
    // A heap object keeps a reference to this frame's object: an escape.
    r.partAs(Frame, keeper).?.shown_in = .of(local.obj(r));
}

test "debug builds catch stack escapes, at a safepoint and as the scope ends" {
    if (!checks) return error.SkipZigTest;
    const al = std.testing.allocator;
    var r: Registry = .{};
    defer r.deinit(al);
    const frame = try r.class(al, Frame);
    _ = try r.class(al, Sketch);
    const keeper = try r.create(al, frame);
    defer r.destroy(al, keeper);
    // A stack object referred to from the heap, still in scope: the
    // safepoint verifier flags it.
    var local: Instance(Sketch) = .init(.{ Space{ .id = 10, .name = "Local" }, Sketch{} });
    try local.bind(&r, al, .stack);
    r.partAs(Frame, keeper).?.shown_in = .of(local.obj(&r));
    try std.testing.expectEqual(@as(usize, 1), r.verify());
    try std.testing.expectEqual(Segment.heap, r.last_escape.?.from_segment);
    // Released (its scope ends) while still referred to: flagged then.
    local.release(&r);
    try std.testing.expectEqual(@as(usize, 2), r.escape_count);
    r.partAs(Frame, keeper).?.shown_in = .{};
    // A function returning after its local was kept.
    try leaky(&r, al, keeper);
    try std.testing.expectEqual(Segment.gone, r.last_escape.?.to_segment);
    try std.testing.expectEqual(@as(usize, 3), r.escape_count);
    r.partAs(Frame, keeper).?.shown_in = .{};
    // Stack to an older frame's object is fine; heap to static is fine.
    try std.testing.expectEqual(@as(usize, 0), r.verify());
}

test "run-time sizeOf, alignOf and offsetOf agree with Zig's builtins" {
    const al = std.testing.allocator;
    var r: Registry = .{};
    defer r.deinit(al);
    const Mixed = struct { a: u8, b: ?u64, c: [3:0]u16, d: Shape, e: ?*Space, f: []const i24, g: f80, h: enum(u2) { x, y }, i: Ref(Space) };
    // A field aligned explicitly (as std's array hash map's IndexHeader).
    const Aligned = struct { a: u8 align(4) };
    const native = .{ u0, bool, u24, i65, f16, f128, ?u8, ?[]u8, [2]Shape, Shape, Mixed, Aligned };
    inline for (native) |T| {
        const t = try r.zigType(al, T);
        try std.testing.expectEqual(@as(?u64, @sizeOf(T)), r.sizeOf(t));
        try std.testing.expectEqual(@as(?u64, @alignOf(T)), r.alignOf(t));
    }
    const m = r.idOf(Mixed).?;
    inline for (@typeInfo(Mixed).@"struct".field_names) |n|
        try std.testing.expectEqual(@as(?u64, @offsetOf(Mixed, n)), r.offsetOf(m, n));

    // Classes: the table's layout is the one `layoutOf` works out at
    // compile time (and `Instance` uses); a field's offset counts its part's.
    const frame = try r.class(al, Frame);
    const L = comptime layoutOf(Frame);
    try std.testing.expectEqual(@as(?u64, L.size), r.sizeOf(frame));
    try std.testing.expectEqual(@as(?u64, L.alignment), r.alignOf(frame));
    try std.testing.expectEqual(@as(?u64, L.offsets[0] + @offsetOf(Space, "name")), r.offsetOf(frame, "name"));
    try std.testing.expectEqual(@as(?u64, L.offsets[2] + @offsetOf(Frame, "home")), r.offsetOf(frame, "home"));

    // A class defined at run time gets the same rules.
    const f64_t = try r.zigType(al, f64);
    const ext = try r.defineClass(al, "Ext", .none, frame, &.{.{ .name = "w", .type = f64_t, .offset = 0 }}, 8, .of(f64));
    try std.testing.expectEqual(@as(?u64, std.mem.alignForward(u64, std.mem.alignForward(u64, L.size, 8) + 8, L.alignment)), r.sizeOf(ext));
    try std.testing.expectEqual(@as(?u64, std.mem.alignForward(u64, L.size, 8)), r.offsetOf(ext, "w"));

    try std.testing.expectEqual(@as(usize, 0), r.checkLayouts());
}

test "a static type table: IDs fixed at compile time, parts at compile-time offsets" {
    const al = std.testing.allocator;
    const S = Static(.{ Frame, Sketch });
    // Base classes first, each once.
    try std.testing.expectEqual(4, S.types.len);
    try std.testing.expect(S.types[0] == Space and S.types[1] == Canvas);
    const frame_id = comptime S.id(Frame);
    try std.testing.expectEqual(@as(TypeId, @enumFromInt(2)), frame_id);

    var r: Registry = .{};
    defer r.deinit(al);
    try S.register(&r, al);
    try std.testing.expectEqual(frame_id, r.idOf(Frame).?);
    try std.testing.expectEqual(S.id(Space), r.lookup(.none, "Space").?);
    try std.testing.expectEqual(S.id(Canvas), r.get(frame_id).?.type.class.parent);
    try std.testing.expectEqual(@as(usize, 0), r.checkLayouts());

    const a = try S.create(&r, al, Frame);
    defer r.destroy(al, a);
    S.partAs(&r, Space, a).?.name = "Frame1";
    S.partAs(&r, Frame, a).?.margin = 4;
    try std.testing.expectEqualStrings("Frame1", r.partAs(Space, a).?.name);
    try std.testing.expectEqual(@as(u8, 4), r.partAs(Frame, a).?.margin);
    try std.testing.expect(S.partAs(&r, Sketch, a) == null);

    // A class defined at run time extending a static one: reached the same way.
    const ext = try r.defineClass(al, "Ext", .none, frame_id, &.{}, 0, .@"1");
    const b = try r.create(al, ext);
    defer r.destroy(al, b);
    S.partAs(&r, Frame, b).?.margin = 9;
    try std.testing.expectEqual(@as(u8, 9), r.partAs(Frame, b).?.margin);

    var other: Registry = .{};
    defer other.deinit(al);
    _ = try other.zigType(al, u8);
    try std.testing.expectError(error.NotEmpty, S.register(&other, al));
}

const IndexedPoint = struct { x: f64 = 0, y: f64 = 0 };
const IndexedSegment = struct {
    pub const _fields = .{ .a = .{ .index_of = IndexedPoint }, .b = .{ .index_of = IndexedPoint } };
    a: u32,
    b: u32,
};

test "an int may name a place in a list of values (index_of)" {
    const al = std.testing.allocator;
    var r: Registry = .{};
    defer r.deinit(al);
    const seg = try r.zigType(al, IndexedSegment);
    const pt = try r.zigType(al, IndexedPoint);
    const fields = r.get(seg).?.type.@"struct".fields;
    try std.testing.expectEqual(pt, fields[0].notes.index_of);
    var s: IndexedSegment = .{ .a = 3, .b = std.math.maxInt(u32) };
    var buf: [32]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    _ = try r.format(.{ .name = "a", .depth = 0, .ptr = &s.a, .type = fields[0].type, .notes = fields[0].notes }, &w);
    _ = try r.format(.{ .name = "b", .depth = 0, .ptr = &s.b, .type = fields[1].type, .notes = fields[1].notes }, &w);
    try std.testing.expectEqualStrings("@3@none", w.buffered());
}

const Shape2 = struct {
    kind: union(enum) {
        dot: struct { r: f64 },
        bar: struct { w: f64, h: f64 },
    },
};

test "anonymous types are named by where they are" {
    const al = std.testing.allocator;
    var r: Registry = .{};
    defer r.deinit(al);
    const t = try r.zigType(al, Shape2);
    const kind = r.get(t).?.type.@"struct".fields[0].type;
    try std.testing.expectEqualStrings("Shape2.kind", r.get(kind).?.name);
    const u = r.get(kind).?.type.@"union";
    try std.testing.expectEqualStrings("Shape2.kind.bar", r.get(u.fields[1].type).?.name);
    try std.testing.expectEqualStrings("Shape2.kind.tag", r.get(u.tag).?.name);
}

const Marks = struct {
    marks: []const struct { x: f64 } = &.{},
};

test "an anonymous type inside a slice is named by its field" {
    const al = std.testing.allocator;
    var r: Registry = .{};
    defer r.deinit(al);
    const t = try r.zigType(al, Marks);
    const sl = r.get(t).?.type.@"struct".fields[0].type;
    try std.testing.expectEqualStrings("Marks.marks.item", r.get(r.get(sl).?.type.pointer.child).?.name);
}

const Poly = struct {
    pub const _class = .{ .extends = Shape3 };
    sides: u32 = 5,
    clockwise: bool = false,
};
const Shape3 = struct {
    pub const _class = .{};
    construction: bool = false,
    turn: f64 = 0,
};

test "fields by name read and set as numbers; clone copies" {
    const al = std.testing.allocator;
    var r: Registry = .{};
    defer r.deinit(al);
    const t = try r.class(al, Poly);
    const o = try r.create(al, t);
    defer r.destroy(al, o);
    const sides = r.fieldOf(o, "sides").?;
    try std.testing.expectEqual(@as(?f64, 5), r.number(sides.ptr, sides.type));
    try std.testing.expect(r.setNumber(sides.ptr, sides.type, 6.4));
    try std.testing.expectEqual(@as(u32, 6), r.partAs(Poly, o).?.sides);
    const turn = r.fieldOf(o, "turn").?;
    try std.testing.expect(r.setNumber(turn.ptr, turn.type, 0.5));
    try std.testing.expect(r.fieldOf(o, "nothing") == null);
    try std.testing.expect(r.setNumber(sides.ptr, sides.type, -3));
    try std.testing.expectEqual(@as(u32, 0), r.partAs(Poly, o).?.sides);
    const c = try r.clone(al, o);
    defer r.destroy(al, c);
    try std.testing.expectEqual(@as(f64, 0.5), r.partAs(Shape3, c).?.turn);
}

const LibDial = struct {
    pub const _class = .{ .name = "Dial", .scope = "somelib" };
    n: u32 = 0,
};
const HostDial = struct {
    pub const _class = .{ .name = "Dial" };
};

test "a class may name its scope, so a library's names never clash with its host's" {
    const al = std.testing.allocator;
    var r: Registry = .{};
    defer r.deinit(al);
    const h = try r.class(al, HostDial);
    const l = try r.class(al, LibDial);
    try std.testing.expect(h != l);
    var b: [64]u8 = undefined;
    try std.testing.expectEqualStrings("somelib.Dial", r.qualifiedName(l, &b));
}

test "pointers and functions are noted unsaved without a tag" {
    const al = std.testing.allocator;
    var r: Registry = .{};
    defer r.deinit(al);
    const Held = struct {
        pub const _fields = .{ .n = .{ .was = "count" }, .cache = .unsaved, .old = .{ .was = "older" } };
        n: u32 = 0,
        cache: u32 = 0,
        old: ?*u32 = null,
        any: ?*anyopaque = null,
        many: ?[*]u8 = null,
        call: ?*const fn (u32) u32 = null,
        calls: [2]?*const fn () void = .{ null, null },
        object: ?*const Space = null,
        name: []const u8 = "",
        one: ?*const u32 = null,
        ref: Ref(Space) = .{},
        list: std.ArrayList(u32) = .empty,
    };
    const t = try r.zigType(al, Held);
    for (r.get(t).?.type.@"struct".fields) |f| {
        const saved = for ([_][]const u8{ "n", "name", "one", "ref", "list" }) |s| {
            if (std.mem.eql(u8, s, f.name)) break true;
        } else false;
        try std.testing.expectEqual(saved, !f.notes.unsaved);
        if (std.mem.eql(u8, f.name, "old")) try std.testing.expectEqualStrings("older", f.notes.was);
    }
}
