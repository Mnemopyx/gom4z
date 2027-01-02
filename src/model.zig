// SPDX-License-Identifier: MIT
// Copyright (c) 2026 the Graven authors. MIT-licensed, as Zig's runtime is (Mnemopyx, 2026-12-19): see LICENSE.

//! The Graven Object Model's type information (Mnemopyx, 2026-12-19): a
//! run-time type system for Zig, opt-in, single inheritance.
//!
//! - **One type table.** Every type the system knows has an `Info` at its
//!   `TypeId` (an index): primitives, enums, structs, unions, optionals,
//!   arrays, pointers and slices, typed references, and classes. Size and
//!   alignment are per type, never per instance.
//!   What a program knows when it is compiled is a constant (`Static`),
//!   read in place; a `Registry` adds what comes at run time after it.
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
//! - **Definitions.** A type is put together from a `TypeDef`, plain data:
//!   a Zig type's (`TypeDef.of(T)`), or one written out or made by an
//!   extension, whose classes may extend Zig ones. `Static` makes a constant
//!   of them; `Registry.define` takes one in while running.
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
const fns = @import("fns.zig");
const copy = @import("copy.zig");
const native_endian = @import("builtin").cpu.arch.endian();
const log = std.log.scoped(.gom);
pub const Layout = rules.Layout;
const Group = @import("builder.zig").Group;

/// A type's index in its `Registry`.
pub const TypeId = enum(u32) {
    none = std.math.maxInt(u32),
    _,

    pub fn index(t: TypeId) usize {
        return @backingInt(t);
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
    /// A class's own part (`Class.part`): a pointer to one is a pointer
    /// to an object, never a value held out of line.
    is_part: bool = false,
};

pub const Type = union(enum) {
    void,
    bool,
    int: Int,
    float: Float,
    @"enum": Enum,
    @"struct": Struct,
    @"union": Union,
    optional: Optional,
    array: Array,
    pointer: Pointer,
    ref: TypeId,
    class: Class,
    /// What a class may promise to do (`Class.interfaces`): no values.
    interface: Interface,
    /// A scope for names only (an extension's).
    namespace,
    /// Known by size alone (a function pointer, an opaque type).
    @"opaque",
    /// A function's type: its parameters, its result, whether it may
    /// fail (a Zig `fn` type; no size: values are `function`s).
    @"fn": Signature,
    /// A function as a value (`fns.Fn(F)`): a thunk and its context,
    /// of the signature named (two pointers).
    function: TypeId,
};

/// Operations that classes with nothing else in common may each have, and
/// say they do (`_class = .{ .implements = .{ I } }`; a definition's
/// `implements`). Having functions of the same names says nothing.
pub const Interface = struct {
    functions: []const Function,

    /// (Its parameters are those after the object.)
    pub const Function = struct { name: []const u8, signature: Signature };

    pub fn indexOf(i: Interface, name: []const u8) ?usize {
        for (i.functions, 0..) |f, k| if (std.mem.eql(u8, f.name, name)) return k;
        return null;
    }
};

/// How a class does what an interface asks: a function for each of the
/// interface's, in its order, each taking the object (an `Obj`) first.
/// Checked when the class came into the table, so a call checks nothing.
pub const Implementation = struct {
    interface: TypeId,
    functions: []const Slot,

    /// `ctx`: a function's own, made at run time (a script's closure).
    pub const Slot = struct { thunk: fns.Thunk, ctx: ?*anyopaque = null };
};

/// A function's type as the table holds it.
pub const Signature = struct {
    param_types: []const TypeId,
    /// The result (its payload when it may fail).
    return_type: TypeId,
    /// Whether it may return an error.
    fallible: bool,
};

pub const Float = struct { bits: u16 };

pub const Int = struct { signedness: std.builtin.Signedness, bits: u16 };

pub const Enum = struct {
    tag_type: TypeId,
    field_names: []const []const u8,
    field_values: []const i64,

    pub fn nameOf(e: Enum, v: i64) ?[]const u8 {
        for (e.field_values, e.field_names) |x, n| if (x == v) return n;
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
    @"align": u32 = 0,
    /// In a packed struct: its lowest bit, counted from the struct's.
    bit: u16 = 0,
    /// Its default value (`x: T = v`), if it has one: what a value read
    /// from a file starts from for this field.
    default_value_ptr: ?*const anyopaque = null,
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
    layout: std.builtin.Type.ContainerLayout = .auto,
    /// A packed struct's integer, whose bits its fields are.
    backing_integer: TypeId = .none,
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
    tag_type: TypeId,
    fields: []const Field,
    layout: std.builtin.Type.ContainerLayout = .auto,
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
pub const Array = struct { child: TypeId, len: u32, has_sentinel: bool = false };

pub const Pointer = struct {
    child: TypeId,
    size: std.builtin.Type.Pointer.Size,
    attrs: Attributes = .{},

    pub const Attributes = struct { @"const": bool = false };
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
    /// The interfaces it has, those of the classes above it among them.
    interfaces: []const Implementation = &.{},
    /// What its objects are stored as, if not as they are.
    stored: ?*const Stored = null,
    /// Gives back what its own part holds (`pub fn _deinit(self: *C, al)`)
    /// when an object of it is destroyed, to the object's allocator.
    deinit: ?*const fn (part: *anyopaque, al: Allocator) void = null,
};

/// The class an object is stored as, where the one that is convenient to
/// work with is another (`_class = .{ .stored = WireStored }`; Mnemopyx,
/// 2027-01-02: "the canonical storage representation is still a type in
/// gom4z"). The functions fill in a class's own part of an object of the
/// other form; `copy.Copier` calls them.
pub const Stored = struct {
    class: TypeId,
    store: *const fn (part: *const anyopaque, to: *copy.Storing, out: *anyopaque) anyerror!void,
    load: *const fn (part: *const anyopaque, from: *copy.Loading, out: *anyopaque) anyerror!void,
};

/// The class a `C` is stored as: `C` itself, unless it says another.
pub fn StoredOf(comptime C: type) type {
    return if (@hasField(@TypeOf(C._class), "stored")) C._class.stored else C;
}

/// What a type's definition can be refused with (`Registry.define`; for a
/// constant table, a compile error naming it).
pub const Error = Allocator.Error || error{
    NoSuchType,
    NotAClass,
    /// Its name is taken in its scope, or two of its fields share one.
    Duplicate,
    TooLarge,
    NotEmpty,
    /// It cannot be laid out as it says: it holds itself by value, a field
    /// is past its end or out of line, a union's tag does not name it.
    BadDefinition,
    /// A class lacks a function of an interface it says it has.
    MissingFunction,
    /// Its function takes or gives something else than the interface's.
    SignatureMismatch,
};

/// What a definition was refused for, and where.
pub const Problem = struct {
    err: Error = error.BadDefinition,
    /// The type's name.
    type: []const u8 = "",
    /// The field's, if it was one.
    field: []const u8 = "",

    pub fn formatText(comptime p: Problem) []const u8 {
        return (if (p.type.len > 0) p.type else "a type") ++ (if (p.field.len > 0) "." ++ p.field else "") ++ " refused: " ++ @errorName(p.err);
    }
};

/// Where `Intern` is: the type and field, for `Problem`, and the
/// definitions that type is one of.
const At = struct {
    type: []const u8 = "",
    field: []const u8 = "",
    group: []const TypeDef = &.{},
};

/// This thread is inside `Txns.create` or its freeing of what was
/// destroyed (`Registry.structure_guard`).
pub threadlocal var in_transaction_call: bool = false;

pub const Registry = struct {
    /// The types known when the program was compiled (`Static`): a
    /// constant, read where the compiler put it. Their IDs come first.
    base: *const Table = &Table.none,
    /// The types added since (a script's or an extension's classes, a
    /// file's, a Zig type `base` does not hold), their IDs after `base`'s.
    added: std.ArrayList(Info) = .empty,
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
    /// Zig types among `added`, by the address of their `TypeKey`.
    zig: std.AutoHashMapUnmanaged(*const TypeKey, TypeId) = .empty,
    /// Named types (classes, namespaces) among `added`, by scope and name.
    names: std.StringHashMapUnmanaged(TypeId) = .empty,
    /// Debug builds: objects are made and destroyed only through the
    /// transaction layer (`txn.zig`), which says it is at it on its thread
    /// (`in_transaction_call`). A rule for every object of these types,
    /// whichever document's.
    structure_guard: bool = false,
    /// Methods given at run time, and those of the classes in `added`:
    /// implementations of the operations a class's chain lists
    /// (`methods.zig`).
    methods: std.AutoHashMapUnmanaged(methods.Key, methods.Impl) = .empty,
    /// What `added` refers to (names, fields, …), freed whole.
    arena: std.heap.ArenaAllocator.State = .init,

    pub fn deinit(r: *Registry, al: Allocator) void {
        var arena = r.arena.promote(al);
        arena.deinit();
        r.added.deinit(al);
        r.zig.deinit(al);
        r.live.deinit(al);
        r.names.deinit(al);
        r.methods.deinit(al);
    }

    pub fn get(r: *const Registry, t: TypeId) ?*const Info {
        const i = t.index();
        const n = r.base.infos.len;
        if (i < n) return &r.base.infos[i];
        return if (i - n < r.added.items.len) &r.added.items[i - n] else null;
    }

    /// Whether a value of type `t` can hold a reference.
    fn holds(r: *const Registry, t: TypeId) bool {
        return if (r.get(t)) |inf| inf.holds_refs else false;
    }

    /// Class `k.type`'s own implementation of an operation.
    pub fn method(r: *const Registry, k: methods.Key) ?methods.Impl {
        return r.methods.get(k) orelse r.base.method(k);
    }

    /// How class `t` has interface `i`; null: it does not.
    pub fn getImplementation(r: *const Registry, t: TypeId, i: TypeId) ?*const Implementation {
        const inf = r.get(t) orelse return null;
        if (inf.type != .class) return null;
        for (inf.type.class.interfaces) |*m| if (m.interface == i) return m;
        return null;
    }

    /// Whether class `t`, or one above it, says it has interface `i`.
    pub fn implements(r: *const Registry, t: TypeId, i: TypeId) bool {
        return r.getImplementation(t, i) != null;
    }

    /// How many types it holds: their IDs are the numbers below this.
    pub fn count(r: *const Registry) usize {
        return r.base.infos.len + r.added.items.len;
    }

    fn addedInfo(r: *Registry, t: TypeId) *Info {
        return &r.added.items[t.index() - r.base.infos.len];
    }

    /// The type `d` defines, and every type it is made of, added to the
    /// table: its ID. The definition may go when this returns: what it
    /// says is copied (a Zig type's is a constant, kept in place). Refused,
    /// it leaves the table as it was.
    pub fn define(r: *Registry, al: Allocator, d: *const TypeDef) Error!TypeId {
        var out: [1]TypeId = undefined;
        try r.defineAll(al, &.{d}, &out);
        return out[0];
    }

    /// Several definitions together, which may name each other: all of
    /// them, or none. Their IDs in `out`.
    pub fn defineAll(r: *Registry, al: Allocator, defs: []const *const TypeDef, out: []TypeId) Error!void {
        var at: At = .{};
        return r.takeAll(al, defs, out, &at);
    }

    /// `types`, which name each other by their places (`TypeDef.Use.in`),
    /// together: all of them, or none, and then `problem` says where. Their
    /// IDs in `out`. (A `Builder` does this.)
    pub fn defineGroup(r: *Registry, al: Allocator, types: []const TypeDef, out: []TypeId, problem: *Problem) Error!void {
        var at: At = .{ .group = types };
        const defs = try al.alloc(*const TypeDef, types.len);
        defer al.free(defs);
        for (types, defs) |*d, *o| o.* = d;
        r.takeAll(al, defs, out, &at) catch |e| {
            problem.* = .{ .err = e, .type = at.type, .field = at.field };
            return e;
        };
    }

    fn takeAll(r: *Registry, al: Allocator, defs: []const *const TypeDef, out: []TypeId, at: *At) Error!void {
        const first = r.count();
        errdefer r.forget(first);
        var open: std.ArrayList(Open) = .empty;
        defer open.deinit(al);
        const to: Taking = .{ .r = r, .al = al, .open = &open, .at = at };
        for (defs, out) |d, *o| o.* = try Intern(Taking).take(to, d);
        try Intern(Taking).rest(to);
        try Intern(Taking).implementAll(to, first);
        markRefs(r, first);
        // (One given a size of its own may be larger than its fields need.)
        const zig_only = for (open.items) |o| {
            if (o.def.zig == null) break false;
        } else true;
        if (checks and zig_only) for (first..r.count()) |i| r.checkLayout(@fromBackingInt(@intCast(i)));
    }

    /// Takes back the types from `first` on (a definition refused).
    fn forget(r: *Registry, first: usize) void {
        r.added.shrinkRetainingCapacity(first - r.base.infos.len);
        inline for (.{ &r.zig, &r.names }) |m| {
            var it = m.iterator();
            while (it.next()) |e| if (e.value_ptr.index() >= first) m.removeByPtr(e.key_ptr);
        }
        var it = r.methods.iterator();
        while (it.next()) |e| if (e.key_ptr.type.index() >= first) r.methods.removeByPtr(e.key_ptr);
    }

    /// `n` of `T` that live as long as the table.
    fn own(r: *Registry, al: Allocator, comptime T: type, n: usize) Allocator.Error![]T {
        var arena = r.arena.promote(al);
        defer r.arena = arena.state;
        return arena.allocator().alloc(T, n);
    }

    fn ownCopy(r: *Registry, al: Allocator, comptime T: type, from: []const T) Allocator.Error![]const T {
        const to = try r.own(al, T, from.len);
        @memcpy(to, from);
        return to;
    }

    fn nameKey(buf: []u8, scope: TypeId, name: []const u8) []const u8 {
        return std.fmt.bufPrint(buf, "{d}\x00{s}", .{ @backingInt(scope), name }) catch name;
    }

    fn enterName(r: *Registry, al: Allocator, scope: TypeId, name: []const u8, t: TypeId) Error!void {
        var b: [256]u8 = undefined;
        if (r.lookup(scope, name) != null) return error.Duplicate;
        try r.names.put(al, try r.ownCopy(al, u8, nameKey(&b, scope, name)), t);
    }

    /// The class or namespace `name` in `scope`.
    pub fn lookup(r: *const Registry, scope: TypeId, name: []const u8) ?TypeId {
        if (r.base.named(scope, name)) |t| return t;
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

    // ------------------------------------------------- Zig types, comptime

    /// Zig type `T`'s ID, if it is in the table.
    pub fn idOf(r: *const Registry, comptime T: type) ?TypeId {
        return r.idOfKey(KeyOf(T).ptr);
    }

    /// Not a copy for every type: one lookup, given the type's key.
    fn idOfKey(r: *const Registry, key: *const TypeKey) ?TypeId {
        return r.base.keyed(key) orelse r.zig.get(key);
    }

    /// The type of a value of Zig type `T` held in place (a field, an
    /// element, a pointer's target): `zigType`, but a class held by value
    /// is its part (the struct's own bytes, no header before them).
    pub fn valueType(r: *Registry, al: Allocator, comptime T: type) Error!TypeId {
        const t = try r.zigType(al, T);
        return if (comptime isClass(T)) r.get(t).?.type.class.part else t;
    }

    /// Zig type `T` in the table (and every type it is made of): its ID. A
    /// tagged struct comes in as a class. One `base` lacks is added now,
    /// from its definition (`TypeDef.of`); a program that names it in its
    /// `Static` table carries no definition of it.
    pub fn zigType(r: *Registry, al: Allocator, comptime T: type) Error!TypeId {
        return r.idOf(T) orelse r.define(al, comptime .of(T));
    }

    /// A tagged Zig struct (and the classes above it) as a class.
    pub fn class(r: *Registry, al: Allocator, comptime T: type) Error!TypeId {
        comptime if (!isClass(T)) @compileError(@typeName(T) ++ " is not tagged: add `pub const _class = .{};`");
        return r.zigType(al, T);
    }

    /// Where `Intern` puts what it takes in at run time: `added`.
    const Taking = struct {
        r: *Registry,
        al: Allocator,
        open: *std.ArrayList(Open),
        at: *At,

        fn find(to: Taking, d: *const TypeDef) ?TypeId {
            return to.r.idOfKey(d.zig.?.key);
        }
        fn know(to: Taking, d: *const TypeDef, t: TypeId) Error!void {
            try to.r.zig.put(to.al, d.zig.?.key, t);
        }
        fn opened(to: Taking) []Open {
            return to.open.items;
        }
        fn enter(to: Taking, o: Open) Error!void {
            try to.open.append(to.al, o);
        }
        fn get(to: Taking, t: TypeId) *const Info {
            return to.r.get(t).?;
        }
        fn count(to: Taking) usize {
            return to.r.count();
        }
        fn info(to: Taking, t: TypeId) *Info {
            return to.r.addedInfo(t);
        }
        fn add(to: Taking, inf: Info) Error!TypeId {
            try to.r.added.append(to.al, inf);
            return @fromBackingInt(@intCast(to.r.count() - 1));
        }
        fn list(to: Taking, comptime T: type, n: usize) Error![]T {
            return to.r.own(to.al, T, n);
        }
        /// Copies of what a definition not a constant refers to.
        fn text(to: Taking, x: []const u8) Error![]const u8 {
            return to.r.ownCopy(to.al, u8, x);
        }
        fn texts(to: Taking, xs: []const []const u8) Error![]const []const u8 {
            const out = try to.list([]const u8, xs.len);
            for (xs, out) |x, *o| o.* = try to.text(x);
            return out;
        }
        fn numbers(to: Taking, xs: []const i64) Error![]const i64 {
            return to.r.ownCopy(to.al, i64, xs);
        }
        fn value(to: Taking, ptr: ?*const anyopaque, inf: *const Info) Error!?*const anyopaque {
            const p: [*]const u8 = @ptrCast(ptr orelse return null);
            var arena = to.r.arena.promote(to.al);
            defer to.r.arena = arena.state;
            const out = arena.allocator().rawAlloc(@max(inf.size, 1), inf.alignment, @returnAddress()) orelse return error.OutOfMemory;
            @memcpy(out[0..inf.size], p[0..inf.size]);
            return out;
        }
        fn pooled(_: Taking, _: TypeId) Error!void {}
        fn codec(to: Taking, c: Codec) Error!*const Codec {
            const p = try to.list(Codec, 1);
            p[0] = c;
            return &p[0];
        }
        fn lookup(to: Taking, scope: TypeId, name: []const u8) ?TypeId {
            return to.r.lookup(scope, name);
        }
        fn enterName(to: Taking, scope: TypeId, name: []const u8, t: TypeId) Error!void {
            return to.r.enterName(to.al, scope, name, t);
        }
        fn method(to: Taking, k: methods.Key, f: methods.Impl) Error!void {
            try to.r.methods.put(to.al, k, f);
        }
    };

    // ---------------------------------------------------------- layout

    /// Type `t`'s size and alignment worked out from the type table alone,
    /// by the rules the Zig compiler lays types out by (`layout.zig`): a
    /// run-time `@sizeOf` / `@alignOf` (Mnemopyx, 2026-12-19). For a Zig
    /// type it equals Zig's own (checked at compile time as it is taken
    /// in, and again here in debug builds); where the rules cannot say
    /// (packed, untagged in safe builds, opaque), the size it was given.
    pub fn layout(r: *const Registry, t: TypeId) ?Layout {
        const Of = struct {
            r: *const Registry,
            fn at(o: @This(), x: TypeId) *const Info {
                return o.r.get(x).?;
            }
            fn layout(o: @This(), x: TypeId) ?Layout {
                return o.r.layout(x);
            }
        };
        return workOutLayout(Of{ .r = r }, r.get(t) orelse return null);
    }

    /// Run-time `@bitSizeOf` of a type a packed struct may hold.
    fn bitSizeOf(r: *const Registry, t: TypeId) u16 {
        const Of = struct {
            r: *const Registry,
            fn at(o: @This(), x: TypeId) *const Info {
                return o.r.get(x).?;
            }
        };
        return countBits(Of{ .r = r }, r.get(t).?) orelse 0;
    }

    /// A field of a packed struct as a value of its own: its bits lie
    /// among others', so it has no address (`Field.offset` is but the byte
    /// it begins in).
    pub const Loose = struct {
        /// (As long as the longest integer.)
        bytes: [8192]u8 align(16),

        /// Field `f` of packed struct `s` at `from`.
        pub fn take(l: *Loose, r: *const Registry, s: Struct, f: Field, from: [*]const u8) *anyopaque {
            const bits = r.bitSizeOf(f.type);
            const to = l.bytes[0..r.get(f.type).?.size];
            @memset(to, 0);
            copyBits(to, 0, from[0..r.get(s.backing_integer).?.size], f.bit, bits);
            // A negative one fills the bytes it is held in.
            const signed = switch (r.get(f.type).?.type) {
                .int => |i| i.signedness == .signed,
                .@"enum" => |e| r.get(e.tag_type).?.type.int.signedness == .signed,
                else => false,
            };
            if (signed and bits > 0 and getBit(to, bits - 1)) for (bits..to.len * 8) |k| setBit(to, k, true);
            return &l.bytes;
        }

        /// Writes it back as field `f` of the one at `to`.
        pub fn put(l: *const Loose, r: *const Registry, s: Struct, f: Field, to: [*]u8) void {
            copyBits(to[0..r.get(s.backing_integer).?.size], f.bit, l.bytes[0..r.get(f.type).?.size], 0, r.bitSizeOf(f.type));
        }

        fn copyBits(to: []u8, to_bit: usize, from: []const u8, from_bit: usize, n: usize) void {
            for (0..n) |k| setBit(to, to_bit + k, getBit(from, from_bit + k));
        }
        /// Bit `k`, from the lowest, of the integer `b` holds.
        fn getBit(b: []const u8, k: usize) bool {
            return b[byteOf(b.len, k)] >> @intCast(k % 8) & 1 != 0;
        }
        fn setBit(b: []u8, k: usize, on: bool) void {
            const at = &b[byteOf(b.len, k)];
            const mask = @as(u8, 1) << @intCast(k % 8);
            at.* = if (on) at.* | mask else at.* & ~mask;
        }
        fn byteOf(len: usize, k: usize) usize {
            return if (native_endian == .little) k / 8 else len - 1 - k / 8;
        }
    };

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
            .float => |x| switch (x.bits) {
                32 => @floatCast(@as(*const f32, @ptrCast(@alignCast(ptr))).*),
                64 => @as(*const f64, @ptrCast(@alignCast(ptr))).*,
                else => null,
            },
            .bool => if (@as(*const bool, @ptrCast(ptr)).*) 1 else 0,
            .@"enum" => |e| r.number(ptr, e.tag_type),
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
            .float => |x| switch (x.bits) {
                32 => @as(*f32, @ptrCast(@alignCast(ptr))).* = @floatCast(v),
                64 => @as(*f64, @ptrCast(@alignCast(ptr))).* = v,
                else => return false,
            },
            .bool => @as(*bool, @ptrCast(ptr)).* = v != 0,
            .@"enum" => |e| return r.setNumber(ptr, e.tag_type, v),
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
        for (0..r.count()) |i| {
            const inf = r.get(@fromBackingInt(@intCast(i))).?;
            if (inf.type == .namespace or inf.type == .interface) continue;
            const l = r.layout(@fromBackingInt(@intCast(i))) orelse continue;
            if (l.size != inf.size or l.alignment != inf.alignment.toByteUnits()) {
                log.warn("layout of {s}: {d} bytes aligned {d} from the table, given {d} aligned {d}", .{ inf.name, l.size, l.alignment, inf.size, inf.alignment.toByteUnits() });
                n += 1;
            }
        }
        return n;
    }

    /// Debug builds: type `t`, just added from Zig, is as big as Zig made it.
    fn checkLayout(r: *const Registry, t: TypeId) void {
        const inf = r.get(t).?;
        if (inf.type == .namespace or inf.type == .interface) return;
        const got = r.layout(t) orelse return;
        if (got.size != inf.size or got.alignment != inf.alignment.toByteUnits()) std.debug.panic("gom4z: layout of {s} from the table is {d} bytes aligned {d}; Zig's is {d} aligned {d}", .{ inf.name, got.size, got.alignment, inf.size, inf.alignment.toByteUnits() });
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
        if (checks and r.structure_guard and !in_transaction_call) @panic("gom4z: object created outside a transaction (use Txns.create)");
        if (checks and r.track) try r.live.ensureUnusedCapacity(al, 1);
        const o = try r.createApart(al, t);
        if (checks and r.track) r.live.putAssumeCapacity(o, .heap);
        return o;
    }

    /// `create` of an object that is not one of the program's own, but made
    /// of them for a time (a copy to work on, or to save): in any memory,
    /// by any thread, inside a transaction or not. `free` frees it.
    pub fn createApart(r: *const Registry, al: Allocator, t: TypeId) Error!Obj {
        const inf = r.get(t) orelse return error.NoSuchType;
        if (inf.type != .class) return error.NotAClass;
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
            } else for (r.get(c.part).?.type.@"struct".fields) |f| if (f.default_value_ptr) |d| {
                const src: [*]const u8 = @ptrCast(d);
                @memcpy(p[c.part_offset + f.offset ..][0..r.get(f.type).?.size], src);
            };
            at = c.parent;
        }
        return .{ .ptr = p, .type = t };
    }

    /// Frees an instance: its size and alignment from its type. What it
    /// holds outside itself is given back first, by the classes that say how
    /// (`_deinit`).
    pub fn destroy(r: *Registry, al: Allocator, obj: Obj) void {
        const inf = r.get(obj.type).?;
        if (checks and r.structure_guard and !in_transaction_call) @panic("gom4z: object destroyed outside a transaction (use Txns.destroy)");
        if (checks) r.leaving(obj);
        var at = obj.type;
        while (r.get(at)) |x| : (at = x.type.class.parent) {
            if (x.type.class.deinit) |f| f(obj.bytes() + x.type.class.part_offset, al);
        }
        al.rawFree(obj.bytes()[0..@max(1, inf.size)], inf.alignment, @returnAddress());
    }

    /// `destroy` without giving back what the object holds: that is
    /// another's, or freed whole.
    pub fn free(r: *Registry, al: Allocator, obj: Obj) void {
        if (checks) r.leaving(obj);
        const inf = r.get(obj.type).?;
        al.rawFree(obj.bytes()[0..@max(1, inf.size)], inf.alignment, @returnAddress());
    }

    /// The class objects of class `t` are stored as: mostly `t`.
    pub fn storedOf(r: *const Registry, t: TypeId) TypeId {
        return switch (r.get(t).?.type) {
            .class => |c| if (c.stored) |s| s.class else t,
            else => t,
        };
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
            .float => |x| switch (x.bits) {
                32 => try w.print("{d}", .{@as(*const f32, @ptrCast(@alignCast(v.ptr))).*}),
                64 => try w.print("{d}", .{@as(*const f64, @ptrCast(@alignCast(v.ptr))).*}),
                else => try w.writeAll("(float)"),
            },
            .@"enum" => |e| {
                const tag = r.get(e.tag_type).?;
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
/// … in `types` order: base classes first). `register` gives them to an
/// empty registry; then `id(T)` is a constant and `partAs(T, obj)`
/// reaches a part at a compile-time offset after one `isA` (a walk up the
/// chain by index, no hashing). Classes defined at run time and other Zig
/// types still come later, with IDs after these.
///
/// The table itself is made at compile time and read in place (Mnemopyx,
/// 2026-12-28: "The code generated at comptime should be used to generate
/// data queried at runtime. Then the comptime code becomes unreferenced
/// and discarded"): what makes it is not in the program.
pub fn Static(comptime classes: anytype) type {
    return StaticWith(classes, .{});
}

/// `Static`, with other Zig types the program describes at run time
/// (`more`: values it saves, a whole document's struct), and every type
/// they are made of, in the constant table after the classes. Either list
/// may hold definitions too (`&bin`, a `TypeDef`; a `Builder`'s `makeGroup()`),
/// which come after the Zig classes.
pub fn StaticWith(comptime classes: anytype, comptime more: anytype) type {
    const list = comptime closure(classes);
    return struct {
        /// Every class in `classes`, base classes first: `types[i]` has ID i.
        pub const types = list;

        /// Every type, described: a constant.
        pub const table: Table = made.table;
        const made = tableOf(list, classes, more);

        /// The ID of class `T`, or of what a definition given to this
        /// table defines (`id(&bin)`), at compile time.
        pub fn id(comptime T: anytype) TypeId {
            if (@TypeOf(T) == type) return comptime idIn(list, T);
            return comptime find(T) orelse @compileError(T.name ++ " is not in this static type table");
        }

        /// Any type in the table (null: not in it), at compile time.
        pub fn find(comptime T: anytype) ?TypeId {
            return comptime blk: {
                @setEvalBranchQuota(1_000_000);
                if (@TypeOf(T) != type) {
                    const d: *const TypeDef = T;
                    for (made.open) |o| if (o.def == d) break :blk o.id;
                    break :blk null;
                }
                var i: usize = KeyOf(T).hash;
                while (true) : (i += 1) {
                    const at = table.zig[i & (table.zig.len - 1)];
                    if (at.key == KeyOf(T).ptr) break :blk at.id;
                    if (at.key == null) break :blk null;
                }
            };
        }

        /// A registry of the table's types, which needs nothing made.
        pub fn registry() Registry {
            return .{ .base = &table };
        }

        /// Gives the table's types to `r`, which must be empty, at their
        /// fixed IDs.
        pub fn register(r: *Registry) error{NotEmpty}!void {
            if (r.count() != 0) return error.NotEmpty;
            r.base = &table;
        }

        /// Whether `obj` is a `T` (or extends it).
        pub fn isA(r: *const Registry, obj: Obj, comptime T: type) bool {
            if (obj.type == comptime id(T)) return true;
            return r.isA(obj.type, comptime id(T));
        }

        /// Class `T`'s part of `obj`, if `obj` is one: at its compile-time
        /// offset (the same in every class extending `T`).
        pub fn partAs(r: *const Registry, comptime T: type, obj: Obj) ?*T {
            if (checks) std.debug.assert(r.base.zig.ptr == table.zig.ptr);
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
    for (list, 0..) |C, i| if (C == T) return @fromBackingInt(@intCast(i));
    @compileError(@typeName(T) ++ " is not in this static type table");
}

/// `classes` and every class they extend, each once, base classes first.
fn closure(comptime classes: anytype) []const type {
    comptime {
        @setEvalBranchQuota(100_000);
        var out: []const type = &.{};
        for (classes) |C| {
            if (@TypeOf(C) != type) continue;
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

/// A struct of `fn` types tagged `pub const _interface = .{};` (`.name`,
/// `.scope`: as a class's).
pub fn isInterface(comptime T: type) bool {
    return @typeInfo(T) == .@"struct" and @hasDecl(T, "_interface");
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

// --------------------------------------------- types as constant data

/// What a Zig type is known by at run time: its key's address. The key
/// holds a hash of the type's name, to look it up by.
pub const TypeKey = struct { hash: u32 };

fn KeyOf(comptime T: type) type {
    return struct {
        const hash = hashName(0, @typeName(T));
        /// A variable, so that no other type's key shares its address.
        var key: TypeKey = .{ .hash = hash };
        const ptr: *const TypeKey = &key;
    };
}

/// A name's hash with a scope's number: FNV-1a.
fn hashName(scope: u32, name: []const u8) u32 {
    if (@inComptime()) @setEvalBranchQuota(1_000_000_000);
    var h: u32 = 0x811c9dc5 ^ scope;
    for (name) |c| h = (h ^ c) *% 0x01000193;
    return h ^ (h >> 15);
}

/// A type's definition: plain data, the one way a type gets into a table
/// (Mnemopyx, 2026-12-28: "formalize the type definition API such that it
/// may be used to create both constant and runtime type information"; "The
/// comptime reflection API pulls types apart. We need a single API to put
/// types together"). It is `@typeInfo`'s opposite: a kind for each thing
/// that takes apart, each made of the ones before it: primitives, what is
/// made of one type, enums, structs, packed structs, unions, tagged unions;
/// then classes, which add inheritance, and the interfaces they have.
///
/// `TypeDef.of(T)` is Zig type `T`'s, made at compile time. Any other is
/// written out, or put together step by step (`Builder`), as a program runs
/// (an extension's class, a script's, a file's) or as it is compiled:
///
/// ```zig
/// const gridfinity: TypeDef = .{ .name = "gridfinity", .kind = .namespace };
/// const bin: TypeDef = .{ .name = "Bin", .scope = .{ .def = &gridfinity }, .kind = .{ .class = .{
///     .parent = .of(Solid),
///     .fields = &.{ .{ .name = "width", .type = .of(f64) }, .{ .name = "next", .type = .{ .def = &to_bin } } },
/// } } };
/// const to_bin: TypeDef = .{ .kind = .{ .ref = .{ .def = &bin } } };
///
/// const fit: TypeDef = .{ .name = "Fit", .kind = .{ .@"enum" = .{ .field_names = &.{ "loose", "tight" } } } };
///
/// const S = Static(.{ Solid, &bin });  // in a constant table: S.id(&bin)
/// const t = try r.define(al, &bin);    // the same type, while running
/// ```
///
/// One reader (`Intern`) takes either in, by the same rules. A definition
/// used only for a constant table is not in the program.
pub const TypeDef = struct {
    /// A class's and a namespace's is unique in its scope; any other's is
    /// for display only.
    name: []const u8 = "",
    /// The namespace or class whose scope holds the name; `.none`: root.
    scope: Use = .none,
    /// Its size and alignment (a class's: its own part's). Null: worked
    /// out from what it is made of, as Zig lays types out (`layout.zig`).
    layout: ?Layout = null,
    /// The Zig type it is of, if it is one's (`of`): what it is found by.
    zig: ?Zig = null,
    kind: Kind,

    pub const Zig = struct {
        key: *const TypeKey,
        /// The key's hash (a key is a variable: not read at compile time).
        hash: u32,
    };

    /// Zig type `T`'s definition, a constant.
    pub inline fn of(comptime T: type) *const TypeDef {
        return comptime defOf(T);
    }

    /// A type named by a definition: by its own definition, which may in
    /// turn name this one, or by the ID of one the table already has.
    pub const Use = union(enum) {
        none,
        id: TypeId,
        def: *const TypeDef,
        /// One defined together with it (`Registry.defineGroup`, a
        /// `Builder`'s): its place among them.
        in: u32,

        pub inline fn of(comptime T: type) Use {
            return .{ .def = comptime defOf(T) };
        }
    };

    pub const Kind = union(enum) {
        void,
        bool,
        int: Int,
        float: Float,
        @"enum": TypeDef.Enum,
        @"struct": TypeDef.Struct,
        @"union": TypeDef.Union,
        optional: TypeDef.Optional,
        array: struct { child: Use, len: u32, has_sentinel: bool = false },
        /// `child` `.none`: to something not described.
        pointer: struct { child: Use, size: std.builtin.Type.Pointer.Size = .one, attrs: Pointer.Attributes = .{ .@"const" = true } },
        /// A reference to an object of a class; `.none`: of any.
        ref: Use,
        class: TypeDef.Class,
        /// Its functions. (Named in its scope, as a class is.)
        interface: []const TypeDef.Function,
        namespace,
        /// Known by its layout alone.
        @"opaque",
        @"fn": struct { param_types: []const Use, return_type: Use, fallible: bool = false },
        function: Use,
    };

    /// A field of a struct, a union or a class's own part. One whose type
    /// is a class holds the class's own part in place.
    pub const Field = struct {
        name: []const u8,
        type: Use,
        /// Null: after the field before it, at its alignment. (A packed
        /// struct's fields follow each other: not given.)
        offset: ?u32 = null,
        notes: TypeDef.Notes = .{},
        /// Its explicit alignment; 0: its type's.
        @"align": u32 = 0,
        /// In a Zig packed struct: its lowest bit (`@bitOffsetOf`).
        bit: u16 = 0,
        /// A value of its type, which it starts as.
        default_value_ptr: ?*const anyopaque = null,
    };

    /// `model.Notes`, its types not yet in a table.
    pub const Notes = struct {
        unsaved: bool = false,
        id_of: Use = .none,
        index_of: Use = .none,
        was: []const u8 = "",
        beside: bool = false,
    };

    pub const Enum = struct {
        field_names: []const []const u8,
        /// None: 0, 1, …
        field_values: []const i64 = &.{},
        /// An integer; `.none`: the smallest unsigned one that holds them.
        tag_type: Use = .none,
    };

    /// See `model.Struct`.
    pub const Struct = struct {
        fields: []const TypeDef.Field = &.{},
        /// `.@"packed"`: its fields are bits, one after another from the
        /// lowest, in `backing_integer`.
        layout: std.builtin.Type.ContainerLayout = .auto,
        /// A packed struct's integer; `.none`: the unsigned one as wide as
        /// its fields.
        backing_integer: Use = .none,
        defaults: ?*const anyopaque = null,
        list: bool = false,
        upgrade: ?*const fn (*anyopaque, *const anyopaque) anyerror!void = null,
        saved: ?*const fn (*const anyopaque, *anyopaque) void = null,
        gone: []const []const u8 = &.{},
        codec: ?TypeDef.Codec = null,
    };

    /// See `model.Codec`.
    pub const Codec = struct {
        file: Use,
        to: *const fn (Allocator, *const anyopaque, *anyopaque) Allocator.Error!void,
        from: *const fn (Allocator, *const anyopaque, *anyopaque) anyerror!void,
        from_number: ?*const fn (f64, *anyopaque) void = null,
    };

    pub const Union = struct {
        fields: []const TypeDef.Field,
        tag_type: Tag = .none,
        layout: std.builtin.Type.ContainerLayout = .auto,
        /// What reaches its active field; null: found by its layout.
        access: ?*const UnionAccess = null,

        pub const Tag = union(enum) {
            /// Untagged: which field is active is not known.
            none,
            /// An enum of the fields' names, as `union(enum)`.
            auto,
            /// An enum with a value named as each field.
            type: Use,
        };
    };

    pub const Optional = struct {
        child: Use,
        /// What reaches its payload; null: found by its layout.
        some: ?*const fn (*anyopaque) ?*anyopaque = null,
        set: ?*const fn (*anyopaque, bool) ?*anyopaque = null,
        /// Its null is the payload's zero value; null: if a pointer's.
        zero_null: ?bool = null,
    };

    /// See `model.Class`.
    pub const Class = struct {
        parent: Use = .none,
        /// Its own part's.
        fields: []const TypeDef.Field = &.{},
        upgrade: ?*const fn (*anyopaque, *const anyopaque) anyerror!void = null,
        saved: ?*const fn (*const anyopaque, *anyopaque) void = null,
        gone: []const []const u8 = &.{},
        was: []const u8 = "",
        identified: bool = false,
        /// Its own part's value to start as; null: each field's default.
        defaults: ?*const anyopaque = null,
        /// Its implementations of operations (`methods.newMethod`).
        methods: []const Method = &.{},
        /// The interfaces it says it has.
        implements: []const TypeDef.Implementation = &.{},
        /// What its objects are stored as. A class that extends one with a
        /// stored class has one too, which extends that.
        stored: ?TypeDef.Stored = null,
        deinit: ?*const fn (part: *anyopaque, al: Allocator) void = null,
    };

    /// See `model.Stored`.
    pub const Stored = struct {
        class: Use,
        store: *const fn (part: *const anyopaque, to: *copy.Storing, out: *anyopaque) anyerror!void,
        load: *const fn (part: *const anyopaque, from: *copy.Loading, out: *anyopaque) anyerror!void,
    };

    /// A function of an interface: what it takes after the object.
    pub const Function = struct {
        name: []const u8,
        param_types: []const Use = &.{},
        return_type: Use,
        fallible: bool = false,
    };

    /// How a class has an interface: a function for each of its, by name.
    /// One not given is the parent's, if that has the interface.
    pub const Implementation = struct {
        interface: Use,
        functions: []const Given = &.{},

        pub const Given = struct {
            name: []const u8,
            /// Its type, the object (`Obj`) first. A Zig class's: `.none`,
            /// checked by the compiler.
            signature: Use = .none,
            thunk: fns.Thunk,
            ctx: ?*anyopaque = null,
        };
    };

    /// `base`: the class that lists the operation.
    pub const Method = struct { base: Use, name: u64, impl: methods.Impl };
};

/// A definition that is not a Zig type's while it is being taken in, with
/// any it names: `Intern` knows it by where it is.
const Open = struct {
    def: *const TypeDef,
    /// Those it is defined together with (`TypeDef.Use.in`).
    group: []const TypeDef,
    id: TypeId,
    state: enum { kept, filling, done } = .kept,
};

fn defOf(comptime T: type) *const TypeDef {
    return &DefOf(T, shortName(T)).def;
}
/// A field's type: an anonymous one is named by where it is, `Owner.field`.
fn fieldDefOf(comptime F: type, comptime label: []const u8) *const TypeDef {
    if (isClass(F) or !(isAnonymous(F) or holdsAnonymous(F))) return defOf(F);
    return &DefOf(F, label).def;
}
fn DefOf(comptime T: type, comptime label: []const u8) type {
    return struct {
        const def: TypeDef = make();
        fn make() TypeDef {
            @setEvalBranchQuota(1_000_000_000);
            const class_ = isClass(T);
            if (!class_) rules.check(T);
            const tag = if (class_) T._class else if (isInterface(T)) T._interface else .{};
            return .{
                .name = if (@hasField(@TypeOf(tag), "name")) tag.name else label,
                .scope = if (@hasField(@TypeOf(tag), "scope")) .{ .def = &NamespaceOf(tag.scope).def } else .none,
                .layout = if (hasSize(T)) .{ .size = @sizeOf(T), .alignment = @alignOf(T) } else rules.zero,
                .zig = .{ .key = KeyOf(T).ptr, .hash = KeyOf(T).hash },
                .kind = if (class_) .{ .class = classDef(T, if (@hasField(@TypeOf(T._class), "name")) T._class.name else label) } else kindDef(T, label),
            };
        }
    };
}

/// The namespace a class's `_class.scope` names, from the root.
fn NamespaceOf(comptime name: []const u8) type {
    return struct {
        const def: TypeDef = .{ .name = name, .kind = .namespace };
    };
}

fn kindDef(comptime T: type, comptime label: []const u8) TypeDef.Kind {
    return switch (@typeInfo(T)) {
        .void => .void,
        .bool => .bool,
        .int => |i| .{ .int = .{ .signedness = i.signedness, .bits = i.bits } },
        .float => |f| .{ .float = .{ .bits = f.bits } },
        .@"enum" => |e| .{ .@"enum" = .{ .tag_type = .of(e.tag_type), .field_names = &EnumNames(T).names, .field_values = &EnumNames(T).values } },
        .@"fn" => |f| blk: {
            var ps: [f.param_types.len]TypeDef.Use = undefined;
            for (f.param_types, 0..) |P, i| ps[i] = .of(P orelse @compileError(@typeName(T) ++ ": a generic parameter has no type in the table (instantiate it: fns.at)"));
            const final = ps;
            const R = f.return_type orelse @compileError(@typeName(T) ++ ": a generic result has no type in the table");
            const fallible = @typeInfo(R) == .error_union;
            break :blk .{ .@"fn" = .{ .param_types = &final, .return_type = .of(if (fallible) @typeInfo(R).error_union.payload else R), .fallible = fallible } };
        },
        .@"struct" => blk: {
            if (@hasDecl(T, "gom_ref_target")) break :blk .{ .ref = .of(T.gom_ref_target) };
            if (@hasDecl(T, "gom_fn")) break :blk .{ .function = .of(T.gom_fn) };
            if (isInterface(T)) break :blk .{ .interface = fns.functionsOf(T) };
            break :blk .{ .@"struct" = .{
                .fields = fieldDefs(T, label, true),
                .layout = @typeInfo(T).@"struct".layout,
                .backing_integer = if (@typeInfo(T).@"struct".layout == .@"packed") .of(@typeInfo(T).@"struct".backing_integer.?) else .none,
                .defaults = if (allDefaults(T)) @ptrCast(&DefaultOf(T).value) else null,
                .list = isList(T),
                .upgrade = upgradeOf(T),
                .saved = savedOf(T),
                .gone = goneOf(T),
                .codec = if (hasCodec(T)) codecDef(T) else null,
            } };
        },
        .@"union" => |u| .{ .@"union" = .{
            .layout = u.layout,
            .tag_type = if (u.tag_type) |Tag| .{ .type = .{ .def = if (isAnonymous(Tag)) &DefOf(Tag, label ++ ".tag").def else defOf(Tag) } } else .none,
            .fields = blk: {
                var fs: [u.field_names.len]TypeDef.Field = undefined;
                for (u.field_names, u.field_types, 0..) |n, F, i| fs[i] = .{ .name = n, .type = .{ .def = fieldDefOf(F, label ++ "." ++ n) }, .offset = 0, .notes = notesDef(T, n, F) };
                const final = fs;
                break :blk &final;
            },
            .access = if (u.tag_type != null) &UnionAccessOf(T).access else null,
        } },
        .optional => |o| .{ .optional = .{ .child = .{ .def = fieldDefOf(o.child, label ++ ".item") }, .some = &OptionalAccessOf(T).some, .set = &OptionalAccessOf(T).set, .zero_null = rules.zeroNull(o.child) } },
        // An error set: its value, an error's number.
        .error_set => .{ .int = .{ .signedness = .unsigned, .bits = @bitSizeOf(anyerror) } },
        .array => |a| .{ .array = .{ .child = .{ .def = fieldDefOf(a.child, label ++ ".item") }, .len = a.len, .has_sentinel = a.sentinel_ptr != null } },
        .pointer => |p| .{ .pointer = .{ .child = if (hasSize(p.child)) .{ .def = fieldDefOf(p.child, label ++ ".item") } else .none, .size = p.size, .attrs = .{ .@"const" = p.attrs.@"const" } } },
        else => .@"opaque",
    };
}

fn fieldDefs(comptime T: type, comptime label: []const u8, comptime full: bool) []const TypeDef.Field {
    const s = @typeInfo(T).@"struct";
    var fs: [s.field_names.len]TypeDef.Field = undefined;
    for (s.field_names, s.field_types, s.field_attrs, 0..) |n, F, at, i| {
        fs[i] = .{ .name = n, .type = .{ .def = fieldDefOf(F, label ++ "." ++ n) }, .offset = @offsetOf(T, n), .notes = notesDef(T, n, F) };
        if (full) {
            if (s.layout == .@"packed") fs[i].bit = @bitOffsetOf(T, n);
            fs[i].@"align" = if (at.@"align") |x| @intCast(x) else 0;
            fs[i].default_value_ptr = at.default_value_ptr;
            if (isList(T) and std.mem.eql(u8, n, "capacity")) fs[i].notes.unsaved = true;
        }
    }
    const final = fs;
    return &final;
}

fn notesDef(comptime T: type, comptime fname: []const u8, comptime F: type) TypeDef.Notes {
    var out: TypeDef.Notes = .{ .unsaved = neverSaved(F) };
    if (!@hasDecl(T, "_fields")) return out;
    if (!@hasField(@TypeOf(T._fields), fname)) return out;
    const n = @field(T._fields, fname);
    if (@TypeOf(n) == @TypeOf(.enum_literal)) {
        if (n == .unsaved) return .{ .unsaved = true };
        @compileError("unknown field note ." ++ @tagName(n) ++ " on " ++ @typeName(T) ++ "." ++ fname);
    }
    if (@hasField(@TypeOf(n), "unsaved")) out.unsaved = out.unsaved or n.unsaved;
    if (@hasField(@TypeOf(n), "id_of")) out.id_of = .of(n.id_of);
    if (@hasField(@TypeOf(n), "index_of")) out.index_of = .of(n.index_of);
    if (@hasField(@TypeOf(n), "was")) out.was = n.was;
    if (@hasField(@TypeOf(n), "beside")) out.beside = n.beside;
    return out;
}

fn codecDef(comptime T: type) TypeDef.Codec {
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
    return .{ .file = .of(T.File), .to = &F.to, .from = &F.from, .from_number = if (@hasDecl(T, "fromNumber")) &N.num else null };
}

fn classDef(comptime T: type, comptime label: []const u8) TypeDef.Class {
    const tag = T._class;
    const Tag = @TypeOf(tag);
    return .{
        .parent = if (@hasField(Tag, "extends")) .of(tag.extends) else .none,
        .fields = fieldDefs(T, label, false),
        .upgrade = upgradeOf(T),
        .saved = savedOf(T),
        .gone = goneOf(T),
        .was = if (@hasField(Tag, "was")) tag.was else "",
        .identified = if (@hasField(Tag, "identified")) tag.identified else false,
        .defaults = if (allDefaults(T)) @ptrCast(&DefaultOf(T).value) else null,
        .methods = methods.ownOf(T),
        .implements = fns.implementationsOf(T),
        .stored = storedDef(T),
        .deinit = if (@hasDecl(T, "_deinit")) &DeinitOf(T).f else null,
    };
}

fn DeinitOf(comptime T: type) type {
    return struct {
        fn f(part: *anyopaque, al: Allocator) void {
            T._deinit(@as(*T, @ptrCast(@alignCast(part))), al);
        }
    };
}

fn storedDef(comptime T: type) ?TypeDef.Stored {
    const S = StoredOf(T);
    const above = struct {
        fn of(comptime C: type) ?type {
            return if (@hasField(@TypeOf(C._class), "extends")) C._class.extends else null;
        }
    }.of;
    const P = above(T);
    if (S == T) {
        if (P) |A| if (StoredOf(A) != A) @compileError(@typeName(T) ++ " extends " ++ @typeName(A) ++ ", which is stored as another class: it needs `.stored` too, a class that extends " ++ @typeName(StoredOf(A)));
        return null;
    }
    if (StoredOf(S) != S) @compileError(@typeName(S) ++ " is what " ++ @typeName(T) ++ " is stored as, so it is stored as itself");
    if (above(S) != if (P) |A| StoredOf(A) else null) @compileError(@typeName(S) ++ " is to extend what the class above " ++ @typeName(T) ++ " is stored as");
    const F = struct {
        fn store(part: *const anyopaque, to: *copy.Storing, out: *anyopaque) anyerror!void {
            @as(*S, @ptrCast(@alignCast(out))).* = try T.stored(@as(*const T, @ptrCast(@alignCast(part))), to);
        }
        fn load(part: *const anyopaque, from: *copy.Loading, out: *anyopaque) anyerror!void {
            @as(*T, @ptrCast(@alignCast(out))).* = try T.fromStored(@as(*const S, @ptrCast(@alignCast(part))), from);
        }
    };
    return .{ .class = .of(S), .store = &F.store, .load = &F.load };
}

/// Whether a value of type `ty` can hold a reference, going by the marks
/// of the types it is made of in `in` (a `Registry`, or a table being made).
fn holdsRefs(in: anytype, ty: Type) bool {
    return switch (ty) {
        .ref => true,
        .@"struct" => |s| for (s.fields) |f| {
            if (f.notes.id_of != .none or in.holds(f.type)) break true;
        } else false,
        .@"union" => |u| for (u.fields) |f| {
            if (in.holds(f.type)) break true;
        } else false,
        .optional => |o| in.holds(o.child),
        .array => |a| in.holds(a.child),
        // A slice, or a pointer to one value: what walks go through.
        .pointer => |p| (p.size == .slice or p.size == .one) and in.holds(p.child),
        .class => |c| in.holds(c.part) or in.holds(c.parent),
        else => false,
    };
}

/// Marks each type from `first` on that can hold a reference, once all of
/// them are in: a type that contains itself (a node with a list of nodes)
/// is reached before what it is made of is known.
fn markRefs(in: anytype, first: usize) void {
    var again = true;
    while (again) {
        again = false;
        // What a type is made of mostly comes after it.
        var i = in.count();
        while (i > first) {
            i -= 1;
            const inf = in.addedInfo(@fromBackingInt(@intCast(i)));
            if (inf.holds_refs or !holdsRefs(in, inf.type)) continue;
            inf.holds_refs = true;
            again = true;
        }
    }
}

/// A type's size and alignment by the rules (`layout.zig`), from the
/// layouts `in` gives for what it is made of. Null: the rules cannot say.
fn workOutLayout(in: anytype, inf: *const Info) ?Layout {
    const given: Layout = .{ .size = inf.size, .alignment = inf.alignment.toByteUnits() };
    return switch (inf.type) {
        .void => rules.zero,
        .bool => rules.bool,
        .int => |i| rules.int(i.bits),
        .float => |x| rules.float(x.bits),
        .@"enum" => |e| in.layout(e.tag_type),
        .array => |a| rules.array(in.layout(a.child) orelse return null, a.len, a.has_sentinel),
        .pointer => |p| if (p.size == .slice) rules.slice else rules.pointer,
        .optional => |o| rules.optional(in.layout(o.child) orelse return null, o.zero_null),
        .ref => rules.ref,
        .@"fn", .interface => rules.zero,
        .function => rules.slice,
        .@"struct" => |s| blk: {
            if (s.layout == .@"packed") break :blk in.layout(s.backing_integer);
            var at: u64 = 0;
            var a: u64 = 1;
            for (s.fields) |f| {
                const l = in.layout(f.type) orelse return null;
                a = @max(a, f.@"align");
                if (l.size == 0) continue;
                at = @max(at, f.offset + l.size);
                a = @max(a, l.alignment);
            }
            break :blk .{ .size = std.mem.alignForward(u64, at, a), .alignment = a };
        },
        .@"union" => |u| blk: {
            if (u.layout == .@"packed") break :blk rules.int(countBits(in, inf) orelse return null);
            var payload: u64 = 0;
            var pa: u64 = 1;
            for (u.fields) |f| {
                const l = in.layout(f.type) orelse return null;
                payload = @max(payload, l.size);
                pa = @max(pa, l.alignment);
            }
            const one = [_]Layout{.{ .size = payload, .alignment = pa }};
            break :blk rules.unionOf(&one, if (u.tag_type != .none) in.layout(u.tag_type) orelse return null else if (u.layout == .auto) rules.getHiddenTag(u.fields.len) else null);
        },
        .class => |c| (rules.classOf(
            .{ .size = 0, .alignment = 1 },
            if (c.parent != .none) in.layout(c.parent) orelse return null else null,
            in.layout(c.part) orelse return null,
        )).layout,
        .namespace => null,
        .@"opaque" => given,
    };
}

/// How many bits a value takes in a packed struct. Null: it can't be in one.
fn countBits(in: anytype, inf: *const Info) ?u16 {
    return switch (inf.type) {
        .void => 0,
        .bool => 1,
        .int => |i| i.bits,
        .float => |x| x.bits,
        .@"enum" => |e| countBits(in, in.at(e.tag_type)),
        .pointer => |p| if (p.size == .slice) null else @bitSizeOf(usize),
        .@"struct" => |s| if (s.layout == .@"packed") countBits(in, in.at(s.backing_integer)) else null,
        .@"union" => |u| blk: {
            if (u.layout != .@"packed") return null;
            var most: u16 = 0;
            for (u.fields) |f| most = @max(most, countBits(in, in.at(f.type)) orelse return null);
            break :blk most;
        },
        else => null,
    };
}

/// The unsigned integers' names, which definitions leave to be found.
const uint_names: [129][]const u8 = blk: {
    @setEvalBranchQuota(100_000);
    var out: [129][]const u8 = undefined;
    for (&out, 0..) |*n, i| n.* = std.fmt.comptimePrint("u{d}", .{i});
    break :blk out;
};

/// Takes definitions (`TypeDef`) into a type table: `To` is where they
/// go, a registry at run time or, at compile time, a table being made.
///
/// A Zig type is found by its key and has its layout from the start, so it
/// is taken in as it is met. Any other definition is first given a place
/// (`keep`), which is all a reference or pointer to it needs, and filled in
/// when its layout is needed or at the end (`rest`): so definitions may
/// name each other in a circle, and only one that holds itself by value is
/// refused.
fn Intern(comptime To: type) type {
    return struct {
        /// The type `d` defines, whole. What it only refers to may still
        /// have but a place until `rest`.
        fn take(to: To, d: *const TypeDef) Error!TypeId {
            return if (d.zig != null) intern(to, d) else fill(to, d, to.at.group);
        }

        /// Fills in every definition that has but a place.
        fn rest(to: To) Error!void {
            var i: usize = 0;
            while (i < to.opened().len) : (i += 1) {
                const o = to.opened()[i];
                if (o.state == .kept) _ = try fill(to, o.def, o.group);
            }
        }

        // -------------------------------------------- types named by others

        /// The definition `u` names, if it names one.
        fn findDef(to: To, u: TypeDef.Use) Error!?*const TypeDef {
            return switch (u) {
                .none, .id => null,
                .def => |d| d,
                .in => |i| if (i < to.at.group.len) &to.at.group[i] else error.NoSuchType,
            };
        }

        /// The definitions `u`'s is one of.
        fn findGroup(to: To, u: TypeDef.Use) []const TypeDef {
            return if (u == .in) to.at.group else &.{};
        }

        fn checkId(to: To, t: TypeId) Error!TypeId {
            return if (t != .none and t.index() < to.count()) t else error.NoSuchType;
        }

        /// The place of a type only referred to.
        fn place(to: To, u: TypeDef.Use) Error!TypeId {
            if (u == .none) return .none;
            if (u == .id) return checkId(to, u.id);
            const d = (try findDef(to, u)).?;
            return if (d.zig != null) intern(to, d) else keep(to, d, findGroup(to, u));
        }

        /// A class needed whole now (its part's place, its layout), even
        /// if only its place was kept.
        fn takeWhole(to: To, u: TypeDef.Use) Error!TypeId {
            if (u == .none) return error.NoSuchType;
            if (u == .id) return checkId(to, u.id);
            const d = (try findDef(to, u)).?;
            if (d.zig == null) return fill(to, d, findGroup(to, u));
            const t = to.find(d) orelse return intern(to, d);
            return if (d.kind != .class or to.get(t).type == .class) t else takeClass(to, d, t);
        }

        /// The type of a value held in place, its layout known: a class's
        /// part.
        fn takeValue(to: To, u: TypeDef.Use) Error!TypeId {
            const t = try takeWhole(to, u);
            return switch (to.get(t).type) {
                .class => |c| c.part,
                .namespace, .interface => error.BadDefinition,
                else => t,
            };
        }

        /// What a pointer leads to: a value, its layout not needed yet.
        fn takePointee(to: To, u: TypeDef.Use) Error!TypeId {
            if (u == .none) return .none;
            const d = try findDef(to, u) orelse return takeValue(to, u);
            if (d.zig != null) return takeValue(to, u);
            const t = try keep(to, d, findGroup(to, u));
            return if (to.get(t).type == .class) to.get(t).type.class.part else t;
        }

        // ---------------------------------------------------- a Zig type's

        fn intern(to: To, d: *const TypeDef) Error!TypeId {
            // (A class whose place is kept is filled in its turn.)
            if (to.find(d)) |t| return t;
            if (d.kind == .class) return takeClass(to, d, null);
            // Its place first, so a type reached again through a pointer finds it.
            const t = try to.add(makePlaceholder(d));
            try to.know(d, t);
            if (d.kind == .interface) {
                const scope = try place(to, d.scope);
                to.info(t).scope = scope;
                try to.enterName(scope, d.name, t);
            }
            const ty = try takeKind(to, d, t);
            to.info(t).type = ty;
            return t;
        }

        fn makePlaceholder(d: *const TypeDef) Info {
            const l = d.layout orelse rules.zero;
            return .{ .name = d.name, .size = @intCast(l.size), .alignment = .fromByteUnits(@intCast(l.alignment)), .type = if (d.zig != null) .@"opaque" else .void };
        }

        /// Zig class `d`, in the place kept for it (`slot`) or a new one.
        fn takeClass(to: To, d: *const TypeDef, slot: ?TypeId) Error!TypeId {
            const c = &d.kind.class;
            const parent: TypeId = if (c.parent == .none) .none else try takeWhole(to, c.parent);
            // The part: T as a plain struct, described but not named.
            const part = try to.add(makePlaceholder(d));
            to.info(part).is_part = true;
            // Its scope (`.scope = "zparades"`): a namespace from the root,
            // made if it is not there yet, so libraries' class names never
            // clash with their host's (`zparades.Dial` beside a host's `Dial`).
            const scope = try place(to, d.scope);
            const t = slot orelse blk: {
                const t = try to.add(makePlaceholder(d));
                try to.know(d, t);
                break :blk t;
            };
            try setClass(to, d, t, d.name, scope, parent, part);
            try to.enterName(scope, d.name, t);
            const ty = try takePart(to, d);
            to.info(part).type = ty;
            try addMethods(to, d, t);
            if (c.implements.len > 0 or c.stored != null) {
                try to.enter(.{ .def = d, .id = t, .group = &.{}, .state = .done });
                try placeInterfaces(to, d);
            }
            return t;
        }

        // ---------------------------------------------- any other definition

        fn findOpen(to: To, d: *const TypeDef) ?usize {
            for (to.opened(), 0..) |o, i| if (o.def == d) return i;
            return null;
        }

        /// The place of definition `d`, kept for it now if it has none.
        fn keep(to: To, d: *const TypeDef, group: []const TypeDef) Error!TypeId {
            if (findOpen(to, d)) |i| return to.opened()[i].id;
            const before = to.at.*;
            to.at.* = .{ .type = d.name, .group = group };
            const named = d.kind == .class or d.kind == .interface or d.kind == .namespace;
            const scope = if (named) try place(to, d.scope) else .none;
            // The same namespace, by whoever defines it.
            if (d.kind == .namespace) if (to.lookup(scope, d.name)) |t| {
                if (to.get(t).type != .namespace) return error.Duplicate;
                to.at.* = before;
                return t;
            };
            var inf = makePlaceholder(d);
            inf.name = try to.text(d.name);
            inf.scope = scope;
            if (d.kind == .namespace) inf.type = .namespace;
            if (d.kind == .interface) inf.type = .{ .interface = .{ .functions = &.{} } };
            if (d.kind == .class) {
                var part = inf;
                part.scope = .none;
                part.is_part = true;
                inf.type = .{ .class = .{ .parent = .none, .depth = 0, .part = try to.add(part), .part_offset = 0 } };
            }
            const t = try to.add(inf);
            if (named) try to.enterName(scope, inf.name, t);
            if (d.kind != .namespace) try to.enter(.{ .def = d, .id = t, .group = group });
            to.at.* = before;
            return t;
        }

        /// Definition `d` whole: laid out, and checked against the layout
        /// it gives itself.
        fn fill(to: To, d: *const TypeDef, group: []const TypeDef) Error!TypeId {
            const t = try keep(to, d, group);
            const at = findOpen(to, d) orelse return t;
            switch (to.opened()[at].state) {
                .done => return t,
                // Reached again by value: it would hold itself.
                .filling => return error.BadDefinition,
                .kept => to.opened()[at].state = .filling,
            }
            const before = to.at.*;
            to.at.* = .{ .type = d.name, .group = group };
            if (d.kind == .class) {
                const c = &d.kind.class;
                const parent: TypeId = if (c.parent == .none) .none else try takeWhole(to, c.parent);
                if (parent != .none and to.get(parent).type != .class) return error.NotAClass;
                const part = to.get(t).type.class.part;
                const ty = try takePart(to, d);
                to.info(part).type = ty;
                try settle(to, d, part);
                try setClass(to, d, t, to.get(t).name, to.get(t).scope, parent, part);
                try addMethods(to, d, t);
                try placeInterfaces(to, d);
            } else {
                const ty = try takeKind(to, d, t);
                to.info(t).type = ty;
                try settle(to, d, t);
            }
            to.opened()[at].state = .done;
            to.at.* = before;
            return t;
        }

        /// The layouts of types done, for `workOutLayout`.
        const Done = struct {
            to: To,
            fn at(g: Done, t: TypeId) *const Info {
                return g.to.get(t);
            }
            fn layout(g: Done, t: TypeId) ?Layout {
                const inf = g.to.get(t);
                return .{ .size = inf.size, .alignment = inf.alignment.toByteUnits() };
            }
        };

        /// Gives `t` its layout: worked out, or the one `d` says, which may
        /// be larger than it needs but not smaller. Then what depends on it.
        fn settle(to: To, d: *const TypeDef, t: TypeId) Error!void {
            const done: Done = .{ .to = to };
            to.info(t).size = 0;
            const need = if (d.kind == .@"opaque") d.layout orelse return error.BadDefinition else workOutLayout(done, to.get(t)) orelse return error.BadDefinition;
            const l = d.layout orelse need;
            if (l.size < need.size or l.alignment < need.alignment or !std.math.isPowerOfTwo(l.alignment) or l.size % l.alignment != 0) return error.BadDefinition;
            const inf = to.info(t);
            inf.size = std.math.cast(u32, l.size) orelse return error.TooLarge;
            inf.alignment = .fromByteUnits(@intCast(l.alignment));
            switch (inf.type) {
                .@"struct" => |*s| {
                    // (A class's is on the class: `setClass`.)
                    s.defaults = try to.value(s.defaults, inf);
                    if (s.layout != .@"packed") for (s.fields) |f| if (f.offset + to.get(f.type).size > l.size) return error.BadDefinition;
                },
                .optional => |*o| if (o.some == null) {
                    const child = done.layout(o.child).?;
                    o.payload_size = @intCast(child.size);
                    o.flag_at = @intCast(child.size);
                },
                .@"union" => |*u| if (u.access == null and u.tag_type != .none) try reachUnion(to, u),
                else => {},
            }
        }

        /// Where a union's tag and payload lie, and each field's tag value.
        fn reachUnion(to: To, u: *Union) Error!void {
            const names = to.get(u.tag_type).type;
            if (names != .@"enum") return error.BadDefinition;
            const values = try to.list(i64, u.fields.len);
            var size: u64 = 0;
            var alignment: u64 = 1;
            for (u.fields, values) |f, *v| {
                v.* = for (names.@"enum".field_names, names.@"enum".field_values) |n, x| {
                    if (std.mem.eql(u8, n, f.name)) break x;
                } else return error.BadDefinition;
                size = @max(size, to.get(f.type).size);
                alignment = @max(alignment, to.get(f.type).alignment.toByteUnits());
            }
            size = std.mem.alignForward(u64, size, alignment);
            const tag = to.get(u.tag_type);
            const tag_align = tag.alignment.toByteUnits();
            u.tag_size = @intCast(tag.size);
            u.payload_size = @intCast(size);
            u.tag_values = values;
            if (tag_align >= alignment) {
                u.payload_at = @intCast(std.mem.alignForward(u64, tag.size, alignment));
            } else u.tag_at = @intCast(std.mem.alignForward(u64, size, tag_align));
        }

        // -------------------------------------------------------- either's

        /// What `d`, not a class, is, for its place `t`.
        fn takeKind(to: To, d: *const TypeDef, t: TypeId) Error!Type {
            const constant = d.zig != null;
            return switch (d.kind) {
                .void => .void,
                .bool => .bool,
                .int => |i| .{ .int = i },
                .float => |f| .{ .float = f },
                .@"opaque" => .@"opaque",
                .@"enum" => |e| blk: {
                    if (constant) break :blk .{ .@"enum" = .{ .tag_type = try takeWhole(to, e.tag_type), .field_names = e.field_names, .field_values = e.field_values } };
                    if (e.field_values.len == 0) {
                        const made = try countEnum(to, e.field_names.len, e.tag_type);
                        for (e.field_names, made.names) |n, *o| o.* = try to.text(n);
                        try to.pooled(t);
                        break :blk try checkEnum(to, made.tag, made.names, made.values);
                    }
                    if (e.field_names.len != e.field_values.len) return error.BadDefinition;
                    break :blk try checkEnum(to, try chooseEnumTag(to, e.tag_type, std.mem.max(i64, e.field_values)), try to.texts(e.field_names), try to.numbers(e.field_values));
                },
                .@"fn" => |g| .{ .@"fn" = try takeSignature(to, g.param_types, g.return_type, g.fallible) },
                .interface => |given| blk: {
                    const out = try to.list(Interface.Function, given.len);
                    for (given, out, 0..) |f, *o, i| {
                        to.at.field = f.name;
                        for (given[0..i]) |b| if (std.mem.eql(u8, b.name, f.name)) return error.Duplicate;
                        o.* = .{ .name = if (constant) f.name else try to.text(f.name), .signature = try takeSignature(to, f.param_types, f.return_type, f.fallible) };
                    }
                    to.at.field = "";
                    break :blk .{ .interface = .{ .functions = out } };
                },
                .ref => |c| .{ .ref = try place(to, c) },
                .function => |c| .{ .function = try takeWhole(to, c) },
                .@"struct" => |s| blk: {
                    const fs = try takeFields(to, d, s.fields, true);
                    const backing: TypeId = if (s.layout != .@"packed") .none else if (constant) try takeWhole(to, s.backing_integer) else try packBits(to, fs, s.backing_integer);
                    if (s.codec) |k| {
                        const c = try to.codec(.{ .file = try takeWhole(to, k.file), .to = k.to, .from = k.from, .from_number = k.from_number });
                        to.info(t).codec = c;
                    }
                    break :blk .{ .@"struct" = .{ .fields = fs, .layout = s.layout, .backing_integer = backing, .defaults = s.defaults, .list = s.list, .upgrade = s.upgrade, .saved = s.saved, .gone = if (constant) s.gone else try to.texts(s.gone) } };
                },
                .@"union" => |u| blk: {
                    const fs = try takeFields(to, d, u.fields, false);
                    const tag: TypeId = switch (u.tag_type) {
                        .none => .none,
                        .type => |x| try takeWhole(to, x),
                        .auto => try makeTag(to, fs),
                    };
                    break :blk .{ .@"union" = .{ .tag_type = tag, .fields = fs, .layout = u.layout, .access = u.access } };
                },
                .optional => |o| blk: {
                    const child = try takeValue(to, o.child);
                    break :blk .{ .optional = .{ .child = child, .some = o.some, .set = o.set, .zero_null = o.zero_null orelse (to.get(child).type == .pointer) } };
                },
                .array => |a| .{ .array = .{ .child = try takeValue(to, a.child), .len = a.len, .has_sentinel = a.has_sentinel } },
                .pointer => |p| .{ .pointer = .{ .child = try takePointee(to, p.child), .size = p.size, .attrs = .{ .@"const" = p.attrs.@"const" } } },
                .class, .namespace => unreachable,
            };
        }

        fn takeSignature(to: To, params: []const TypeDef.Use, ret: TypeDef.Use, fallible: bool) Error!Signature {
            const out = try to.list(TypeId, params.len);
            for (params, out) |x, *o| {
                o.* = try place(to, x);
                if (o.* == .none) return error.NoSuchType;
            }
            const given = try place(to, ret);
            return if (given == .none) error.NoSuchType else .{ .param_types = out, .return_type = given, .fallible = fallible };
        }

        /// The unsigned integer of `bits`: the table's, or one added.
        fn findUint(to: To, bits: u16) Error!TypeId {
            for (0..to.count()) |i| switch (to.get(@fromBackingInt(@intCast(i))).type) {
                .int => |x| if (x.bits == bits and x.signedness == .unsigned) return @fromBackingInt(@intCast(i)),
                else => {},
            };
            if (bits >= uint_names.len) return error.TooLarge;
            const l = rules.int(bits);
            return to.add(.{ .name = uint_names[bits], .size = @intCast(l.size), .alignment = .fromByteUnits(@intCast(l.alignment)), .type = .{ .int = .{ .signedness = .unsigned, .bits = bits } } });
        }

        /// An enum's tag type: the one given, or the smallest that holds
        /// up to `most`.
        fn chooseEnumTag(to: To, given: TypeDef.Use, most: i64) Error!TypeId {
            if (given != .none) return takeWhole(to, given);
            return findUint(to, if (most > 0) 64 - @as(u16, @clz(@as(u64, @intCast(most)))) else 0);
        }

        /// Room for an enum of `n` names whose values are 0, 1, ….
        fn countEnum(to: To, n: usize, tag: TypeDef.Use) Error!struct { tag: TypeId, names: [][]const u8, values: []const i64 } {
            const values = try to.list(i64, n);
            for (values, 0..) |*v, i| v.* = @intCast(i);
            return .{ .tag = try chooseEnumTag(to, tag, @as(i64, @intCast(n)) - 1), .names = try to.list([]const u8, n), .values = values };
        }

        fn checkEnum(to: To, tag: TypeId, names: []const []const u8, values: []const i64) Error!Type {
            const int = switch (to.get(tag).type) {
                .int => |i| i,
                else => return error.BadDefinition,
            };
            const unsigned = int.signedness == .unsigned;
            const bits = int.bits - @intFromBool(!unsigned and int.bits > 0);
            for (names, values, 0..) |n, v, i| {
                // (A signed one below 0 takes as many as its complement; an
                // unsigned one past an `i64` is held as its bits.)
                const used: u16 = 64 - @as(u16, @clz(@as(u64, @bitCast(if (v < 0 and !unsigned) ~v else v))));
                if (used > bits) return error.BadDefinition;
                for (names[0..i], values[0..i]) |a, b| if (b == v or std.mem.eql(u8, a, n)) return error.Duplicate;
            }
            return .{ .@"enum" = .{ .tag_type = tag, .field_names = names, .field_values = values } };
        }

        /// The tag of a union given none of its own: an enum of its fields.
        fn makeTag(to: To, fs: []const Field) Error!TypeId {
            const made = try countEnum(to, fs.len, .none);
            for (fs, made.names) |f, *n| n.* = f.name;
            const int = to.get(made.tag);
            const t = try to.add(.{ .name = "tag", .size = int.size, .alignment = int.alignment, .type = .{ .@"enum" = .{ .tag_type = made.tag, .field_names = made.names, .field_values = made.values } } });
            try to.pooled(t);
            return t;
        }

        /// Places a packed struct's fields bit by bit: its integer.
        fn packBits(to: To, fs: []Field, given: TypeDef.Use) Error!TypeId {
            var at: u16 = 0;
            for (fs) |*f| {
                f.bit = at;
                f.offset = at / 8;
                at = std.math.add(u16, at, countBits(Done{ .to = to }, to.get(f.type)) orelse return error.BadDefinition) catch return error.TooLarge;
            }
            if (given == .none) return findUint(to, at);
            const t = try takeWhole(to, given);
            if (to.get(t).type != .int or to.get(t).type.int.bits != at) return error.BadDefinition;
            return t;
        }

        /// Class `d`'s own part.
        fn takePart(to: To, d: *const TypeDef) Error!Type {
            const c = &d.kind.class;
            return .{ .@"struct" = .{ .fields = try takeFields(to, d, c.fields, true), .upgrade = c.upgrade, .saved = c.saved, .gone = if (d.zig != null) c.gone else try to.texts(c.gone) } };
        }

        /// `in_turn`: each after the one before it (a union's all start at 0).
        fn takeFields(to: To, d: *const TypeDef, ds: []const TypeDef.Field, in_turn: bool) Error![]Field {
            const constant = d.zig != null;
            const fs = try to.list(Field, ds.len);
            var end: u64 = 0;
            for (ds, fs, 0..) |*f, *o, i| {
                if (!constant) to.at.field = f.name;
                const t = try takeValue(to, f.type);
                const n = &f.notes;
                o.* = .{
                    .name = if (constant) f.name else try to.text(f.name),
                    .type = t,
                    .offset = f.offset orelse 0,
                    .notes = .{
                        .unsaved = n.unsaved or (!constant and isNeverSaved(to, t)),
                        .id_of = if (n.id_of == .none) .none else if (constant) try takeWhole(to, n.id_of) else try place(to, n.id_of),
                        .index_of = if (n.index_of == .none) .none else try takeValue(to, n.index_of),
                        .was = if (constant) n.was else try to.text(n.was),
                        .beside = n.beside,
                    },
                    .@"align" = f.@"align",
                    .bit = f.bit,
                    .default_value_ptr = if (constant) f.default_value_ptr else try to.value(f.default_value_ptr, to.get(t)),
                };
                if (constant) continue;
                for (ds[0..i]) |b| if (std.mem.eql(u8, b.name, f.name)) return error.Duplicate;
                if (f.@"align" != 0 and !std.math.isPowerOfTwo(f.@"align")) return error.BadDefinition;
                if (!in_turn) continue;
                const inf = to.get(t);
                const alignment = @max(inf.alignment.toByteUnits(), f.@"align");
                const at = f.offset orelse std.mem.alignForward(u64, end, alignment);
                if (at % alignment != 0) return error.BadDefinition;
                end = at + inf.size;
                o.offset = std.math.cast(u32, at) orelse return error.TooLarge;
            }
            if (!constant) to.at.field = "";
            return fs;
        }

        /// `neverSaved`, from the table.
        fn isNeverSaved(to: To, t: TypeId) bool {
            return switch (to.get(t).type) {
                .@"opaque", .@"fn", .function => true,
                .optional => |o| isNeverSaved(to, o.child),
                .array => |a| isNeverSaved(to, a.child),
                .pointer => |p| switch (p.size) {
                    .slice => false,
                    .many, .c => true,
                    .one => !p.attrs.@"const" or p.child == .none or to.get(p.child).is_part or isNeverSaved(to, p.child),
                },
                else => false,
            };
        }

        /// Makes `t` a class laid out after its `parent`, with the part
        /// `part`, whose layout is known.
        fn setClass(to: To, d: *const TypeDef, t: TypeId, name: []const u8, scope: TypeId, parent: TypeId, part: TypeId) Error!void {
            const c = &d.kind.class;
            const done: Done = .{ .to = to };
            const lay = rules.classOf(rules.zero, if (parent != .none) done.layout(parent) else null, done.layout(part).?);
            const above: []const TypeId = if (parent != .none) to.get(parent).type.class.ancestors else &.{};
            const ancestors = try to.list(TypeId, above.len + 1);
            @memcpy(ancestors[0..above.len], above);
            ancestors[above.len] = t;
            const constant = d.zig != null;
            to.info(t).* = .{
                .name = name,
                .scope = scope,
                .size = std.math.cast(u32, lay.layout.size) orelse return error.TooLarge,
                .alignment = .fromByteUnits(@intCast(lay.layout.alignment)),
                .type = .{ .class = .{
                    .parent = parent,
                    .depth = @intCast(above.len),
                    .ancestors = ancestors,
                    .part = part,
                    .part_offset = @intCast(lay.part_offset),
                    .was = if (constant) c.was else try to.text(c.was),
                    .identified = c.identified,
                    .deinit = c.deinit,
                    .defaults = if (constant) c.defaults else try to.value(c.defaults, to.get(part)),
                } },
            };
        }

        // ------------------------------------------------------ interfaces

        /// Sees that the interfaces class `d` says it has, and the types
        /// of its functions for them, are in the table, and the class it is
        /// stored as.
        fn placeInterfaces(to: To, d: *const TypeDef) Error!void {
            if (d.kind.class.stored) |s| _ = try place(to, s.class);
            for (d.kind.class.implements) |m| {
                if (m.interface == .none) return error.NoSuchType;
                _ = try place(to, m.interface);
                for (m.functions) |f| _ = try place(to, f.signature);
            }
        }

        /// Gives the classes from `first` on their interfaces, once every
        /// type is in: those of the class above, and their own, checked.
        fn implementAll(to: To, first: usize) Error!void {
            try storeAll(to, first);
            var depth: usize = 0;
            var deepest: usize = 0;
            // A class after the one it extends.
            while (depth <= deepest) : (depth += 1) for (first..to.count()) |i| switch (to.get(@fromBackingInt(@intCast(i))).type) {
                .class => |c| {
                    deepest = @max(deepest, c.depth);
                    if (c.depth == depth) try implement(to, @fromBackingInt(@intCast(i)), c.parent);
                },
                else => {},
            };
        }

        /// Gives the classes their stored ones, and sees that those extend
        /// each other as they do.
        fn storeAll(to: To, first: usize) Error!void {
            for (to.opened()) |o| {
                if (o.def.kind != .class) continue;
                const s = o.def.kind.class.stored orelse continue;
                const its = try to.list(Stored, 1);
                its[0] = .{ .class = try place(to, s.class), .store = s.store, .load = s.load };
                to.info(o.id).type.class.stored = &its[0];
            }
            for (first..to.count()) |i| {
                const t: TypeId = @fromBackingInt(@intCast(i));
                if (to.get(t).type != .class) continue;
                const c = to.get(t).type.class;
                const above = if (c.parent == .none) null else to.get(c.parent).type.class.stored;
                to.at.* = .{ .type = to.get(t).name, .group = to.at.group };
                const s = c.stored orelse if (above != null) return error.BadDefinition else continue;
                if (s.class == .none or to.get(s.class).type != .class) return error.NotAClass;
                // One class for each, or loading could not tell which.
                for (0..i) |k| switch (to.get(@fromBackingInt(@intCast(k))).type) {
                    .class => |x| if (x.stored) |b| if (b.class == s.class) return error.Duplicate,
                    else => {},
                };
                const sc = to.get(s.class).type.class;
                if (sc.stored != null or sc.parent != if (above) |a| a.class else c.parent) return error.BadDefinition;
            }
        }

        fn implement(to: To, t: TypeId, parent: TypeId) Error!void {
            const above: []const Implementation = if (parent != .none) to.get(parent).type.class.interfaces else &.{};
            const o = for (to.opened()) |o| {
                if (o.id == t) break o;
            } else {
                to.info(t).type.class.interfaces = above;
                return;
            };
            const own = o.def.kind.class.implements;
            if (own.len == 0) {
                to.info(t).type.class.interfaces = above;
                return;
            }
            const before = to.at.*;
            to.at.* = .{ .type = o.def.name, .group = o.group };
            var n = above.len;
            for (own, 0..) |m, i| {
                const id = try place(to, m.interface);
                for (own[0..i]) |b| if (try place(to, b.interface) == id) return error.Duplicate;
                n += @intFromBool(findIn(above, id) == null);
            }
            const out = try to.list(Implementation, n);
            @memcpy(out[0..above.len], above);
            var at = above.len;
            for (own) |m| {
                const id = try place(to, m.interface);
                const have = findIn(above, id);
                const made: Implementation = .{ .interface = id, .functions = try fillSlots(to, o.def, m, id, if (have) |k| above[k].functions else null) };
                out[have orelse at] = made;
                if (have == null) at += 1;
            }
            to.info(t).type.class.interfaces = out;
            to.at.* = before;
        }

        fn findIn(list: []const Implementation, id: TypeId) ?usize {
            for (list, 0..) |x, k| if (x.interface == id) return k;
            return null;
        }

        /// `m`'s functions in the order of interface `id`'s; one it lacks is
        /// the class above's.
        fn fillSlots(to: To, d: *const TypeDef, m: TypeDef.Implementation, id: TypeId, above: ?[]const Implementation.Slot) Error![]const Implementation.Slot {
            if (to.get(id).type != .interface) return error.BadDefinition;
            const want = to.get(id).type.interface;
            for (m.functions, 0..) |f, i| {
                to.at.field = f.name;
                if (want.indexOf(f.name) == null) return error.BadDefinition;
                for (m.functions[0..i]) |b| if (std.mem.eql(u8, b.name, f.name)) return error.Duplicate;
            }
            const out = try to.list(Implementation.Slot, want.functions.len);
            for (want.functions, out, 0..) |w, *o, i| {
                to.at.field = w.name;
                const f = for (m.functions) |f| {
                    if (std.mem.eql(u8, f.name, w.name)) break f;
                } else {
                    o.* = (above orelse return error.MissingFunction)[i];
                    continue;
                };
                if (d.zig == null) {
                    const s = try place(to, f.signature);
                    if (s == .none or to.get(s).type != .@"fn") return error.SignatureMismatch;
                    const g = to.get(s).type.@"fn";
                    if (g.param_types.len != w.signature.param_types.len + 1 or g.param_types[0] != to.find(TypeDef.of(Obj)) or !isSame(to, g.return_type, w.signature.return_type, 0)) return error.SignatureMismatch;
                    for (g.param_types[1..], w.signature.param_types) |a, b| if (!isSame(to, a, b, 0)) return error.SignatureMismatch;
                }
                o.* = .{ .thunk = f.thunk, .ctx = f.ctx };
            }
            to.at.field = "";
            return out;
        }

        /// Whether two entries are of one type: a type with a name only
        /// itself, any other by what it is made of. (Not whether a function
        /// may fail: any call through a thunk may.)
        fn isSame(to: To, a: TypeId, b: TypeId, deep: u8) bool {
            if (a == b) return true;
            if (a == .none or b == .none or deep == 32) return false;
            const x = &to.get(a).type;
            const y = &to.get(b).type;
            if (std.meta.activeTag(x.*) != std.meta.activeTag(y.*)) return false;
            return switch (x.*) {
                .void, .bool => true,
                .int => |i| i.bits == y.int.bits and i.signedness == y.int.signedness,
                .float => |f| f.bits == y.float.bits,
                .optional => |o| isSame(to, o.child, y.optional.child, deep + 1),
                .array => |l| l.len == y.array.len and l.has_sentinel == y.array.has_sentinel and isSame(to, l.child, y.array.child, deep + 1),
                .pointer => |p| p.size == y.pointer.size and p.attrs.@"const" == y.pointer.attrs.@"const" and isSame(to, p.child, y.pointer.child, deep + 1),
                .ref => |c| isSame(to, c, y.ref, deep + 1),
                .function => |f| isSame(to, f, y.function, deep + 1),
                .@"fn" => |g| g.param_types.len == y.@"fn".param_types.len and isSame(to, g.return_type, y.@"fn".return_type, deep + 1) and for (g.param_types, y.@"fn".param_types) |p, q| {
                    if (!isSame(to, p, q, deep + 1)) break false;
                } else true,
                else => false,
            };
        }

        fn addMethods(to: To, d: *const TypeDef, t: TypeId) Error!void {
            for (d.kind.class.methods) |m| {
                const base = try place(to, m.base);
                if (std.mem.indexOfScalar(TypeId, to.get(t).type.class.ancestors, base) == null) return error.NotAClass;
                try to.method(.{ .type = t, .op = .{ .base = base, .name = m.name } }, m.impl);
            }
        }
    };
}

/// A type table made at compile time (`Static`): every type's `Info`, and
/// what finds one by Zig type, by name, and a method by class and
/// operation. All of it constant, read in place.
pub const Table = struct {
    infos: []const Info,
    /// Each Zig type's ID by its key: open addressing by the key's hash.
    zig: []const Keyed,
    /// Each class and namespace by scope and name, addressed so too.
    names: []const TypeId,
    methods: []const Method,

    const Keyed = struct { key: ?*const TypeKey = null, id: TypeId = .none, hash: u32 = 0 };
    const Method = struct { key: ?methods.Key = null, impl: methods.Impl = undefined };

    /// No types at all.
    pub const none: Table = .{ .infos = &.{}, .zig = &.{.{}}, .names = &.{.none}, .methods = &.{.{}} };

    fn keyed(t: *const Table, key: *const TypeKey) ?TypeId {
        var i: usize = key.hash;
        while (true) : (i += 1) {
            const at = t.zig[i & (t.zig.len - 1)];
            if (at.key == key) return at.id;
            if (at.key == null) return null;
        }
    }

    fn named(t: *const Table, scope: TypeId, name: []const u8) ?TypeId {
        var i: usize = hashName(@backingInt(scope), name);
        while (true) : (i += 1) {
            const id = t.names[i & (t.names.len - 1)];
            if (id == .none) return null;
            const inf = &t.infos[id.index()];
            if (inf.scope == scope and std.mem.eql(u8, inf.name, name)) return id;
        }
    }

    fn hashOp(k: methods.Key) usize {
        const n: u32 = @truncate(k.op.name ^ (k.op.name >> 32));
        return n +% @backingInt(k.type) *% 31 +% @backingInt(k.op.base) *% 1021;
    }

    fn method(t: *const Table, k: methods.Key) ?methods.Impl {
        var i = hashOp(k);
        while (true) : (i += 1) {
            const at = &t.methods[i & (t.methods.len - 1)];
            const have = at.key orelse return null;
            if (have.type == k.type and have.op.base == k.op.base and have.op.name == k.op.name) return at.impl;
        }
    }
};

/// Where `Intern` puts types at compile time. Its lists are as long as
/// they may get; `tableOf` keeps what was used.
const Making = struct {
    infos: []Info,
    n: *usize,
    field_pool: []Field,
    fields_n: *usize,
    id_pool: []TypeId,
    ids_n: *usize,
    number_pool: []i64,
    numbers_n: *usize,
    name_pool: [][]const u8,
    names_n: *usize,
    pooled_enums: []TypeId,
    pooled_n: *usize,
    open: []Open,
    open_n: *usize,
    at: *At,
    codecs: []Codec,
    codecs_n: *usize,
    zig: []Table.Keyed,
    zig_n: *usize,
    names: []TypeId,
    methods: []Table.Method,
    function_pool: []Interface.Function,
    functions_n: *usize,
    implementation_pool: []Implementation,
    implementations_n: *usize,
    slot_pool: []Implementation.Slot,
    slots_n: *usize,
    stored_pool: []Stored,
    stored_n: *usize,

    fn find(m: Making, d: *const TypeDef) ?TypeId {
        var i: usize = d.zig.?.hash;
        while (true) : (i += 1) {
            const at = m.zig[i & (m.zig.len - 1)];
            if (at.key == d.zig.?.key) return at.id;
            if (at.key == null) return null;
        }
    }
    fn know(m: Making, d: *const TypeDef, t: TypeId) Error!void {
        m.zig_n.* += 1;
        if (m.zig_n.* * 2 > m.zig.len) return error.TooLarge;
        var i: usize = d.zig.?.hash;
        while (m.zig[i & (m.zig.len - 1)].key != null) i += 1;
        m.zig[i & (m.zig.len - 1)] = .{ .key = d.zig.?.key, .id = t, .hash = d.zig.?.hash };
    }
    fn opened(m: Making) []Open {
        return m.open[0..m.open_n.*];
    }
    fn enter(m: Making, o: Open) Error!void {
        if (m.open_n.* == m.open.len) return error.TooLarge;
        m.open[m.open_n.*] = o;
        m.open_n.* += 1;
    }
    fn get(m: Making, t: TypeId) *const Info {
        return &m.infos[t.index()];
    }
    fn count(m: Making) usize {
        return m.n.*;
    }
    fn holds(m: Making, t: TypeId) bool {
        return t != .none and m.get(t).holds_refs;
    }
    fn addedInfo(m: Making, t: TypeId) *Info {
        return m.info(t);
    }
    fn info(m: Making, t: TypeId) *Info {
        return &m.infos[t.index()];
    }
    fn add(m: Making, inf: Info) Error!TypeId {
        if (m.n.* == m.infos.len) return error.TooLarge;
        m.infos[m.n.*] = inf;
        m.n.* += 1;
        return @fromBackingInt(@intCast(m.n.* - 1));
    }
    fn list(m: Making, comptime T: type, n: usize) Error![]T {
        const pool, const used = switch (T) {
            Field => .{ m.field_pool, m.fields_n },
            TypeId => .{ m.id_pool, m.ids_n },
            i64 => .{ m.number_pool, m.numbers_n },
            []const u8 => .{ m.name_pool, m.names_n },
            Interface.Function => .{ m.function_pool, m.functions_n },
            Implementation => .{ m.implementation_pool, m.implementations_n },
            Implementation.Slot => .{ m.slot_pool, m.slots_n },
            Stored => .{ m.stored_pool, m.stored_n },
            else => unreachable,
        };
        if (n > pool.len - used.*) return error.TooLarge;
        defer used.* += n;
        return pool[used.*..][0..n];
    }
    /// Enum `t`'s names and values are in the pools.
    fn pooled(m: Making, t: TypeId) Error!void {
        if (m.pooled_n.* == m.pooled_enums.len) return error.TooLarge;
        m.pooled_enums[m.pooled_n.*] = t;
        m.pooled_n.* += 1;
    }
    // Definitions are constants here: what they refer to stays where it is.
    fn text(_: Making, x: []const u8) Error![]const u8 {
        return x;
    }
    fn texts(_: Making, xs: []const []const u8) Error![]const []const u8 {
        return xs;
    }
    fn numbers(_: Making, xs: []const i64) Error![]const i64 {
        return xs;
    }
    fn value(_: Making, ptr: ?*const anyopaque, _: *const Info) Error!?*const anyopaque {
        return ptr;
    }
    fn codec(m: Making, c: Codec) Error!*const Codec {
        if (m.codecs_n.* == m.codecs.len) return error.TooLarge;
        m.codecs[m.codecs_n.*] = c;
        defer m.codecs_n.* += 1;
        return &m.codecs[m.codecs_n.*];
    }
    fn lookup(m: Making, scope: TypeId, name: []const u8) ?TypeId {
        const t: Table = .{ .infos = m.infos, .zig = &.{}, .names = m.names, .methods = &.{} };
        return t.named(scope, name);
    }
    fn enterName(m: Making, scope: TypeId, name: []const u8, t: TypeId) Error!void {
        if (m.lookup(scope, name) != null) return error.Duplicate;
        var i: usize = hashName(@backingInt(scope), name);
        while (m.names[i & (m.names.len - 1)] != .none) i += 1;
        m.names[i & (m.names.len - 1)] = t;
    }
    fn method(m: Making, k: methods.Key, f: methods.Impl) Error!void {
        var i = Table.hashOp(k);
        while (m.methods[i & (m.methods.len - 1)].key != null) i += 1;
        m.methods[i & (m.methods.len - 1)] = .{ .key = k, .impl = f };
    }
};

/// The table of `list`'s classes, at IDs 0, 1, …, then the definitions
/// among `classes`, then `more`'s types, each with every type it is made of;
/// and which definitions got which IDs. Runs at compile time only.
fn tableOf(comptime list: []const type, comptime classes: anytype, comptime more: anytype) struct { table: Table, open: []const Open } {
    comptime {
        @setEvalBranchQuota(1_000_000_000);
        const most = 1 << 13;
        var infos: [most]Info = undefined;
        var field_pool: [2 * most]Field = undefined;
        var id_pool: [most]TypeId = undefined;
        var number_pool: [most]i64 = undefined;
        var name_pool: [most][]const u8 = undefined;
        var pooled_enums: [most / 8]TypeId = undefined;
        var open: [most / 8]Open = undefined;
        var at: At = .{};
        var codecs: [most / 8]Codec = undefined;
        var zig: [2 * most]Table.Keyed = @splat(.{});
        var names: [most]TypeId = @splat(.none);
        var ops: [most]Table.Method = @splat(.{});
        var function_pool: [most / 8]Interface.Function = undefined;
        var implementation_pool: [most / 8]Implementation = undefined;
        var slot_pool: [most / 4]Implementation.Slot = undefined;
        var stored_pool: [most / 8]Stored = undefined;
        var stored_n: usize = 0;
        var functions_n: usize = 0;
        var implementations_n: usize = 0;
        var slots_n: usize = 0;
        var n: usize = 0;
        var fields_n: usize = 0;
        var ids_n: usize = 0;
        var numbers_n: usize = 0;
        var pool_names_n: usize = 0;
        var pooled_n: usize = 0;
        var open_n: usize = 0;
        var codecs_n: usize = 0;
        var zig_n: usize = 0;
        const to: Making = .{
            .infos = &infos,
            .n = &n,
            .field_pool = &field_pool,
            .fields_n = &fields_n,
            .id_pool = &id_pool,
            .ids_n = &ids_n,
            .number_pool = &number_pool,
            .numbers_n = &numbers_n,
            .name_pool = &name_pool,
            .names_n = &pool_names_n,
            .pooled_enums = &pooled_enums,
            .pooled_n = &pooled_n,
            .open = &open,
            .open_n = &open_n,
            .at = &at,
            .codecs = &codecs,
            .codecs_n = &codecs_n,
            .zig = &zig,
            .zig_n = &zig_n,
            .names = &names,
            .methods = &ops,
            .function_pool = &function_pool,
            .functions_n = &functions_n,
            .implementation_pool = &implementation_pool,
            .implementations_n = &implementations_n,
            .slot_pool = &slot_pool,
            .slots_n = &slots_n,
            .stored_pool = &stored_pool,
            .stored_n = &stored_n,
        };
        const T = Intern(Making);
        // The classes' places are kept first: their IDs are known without
        // the table. Each is then filled in its turn.
        for (list) |C| to.know(defOf(C), to.add(.{ .name = "", .size = 0, .alignment = .@"1", .type = .@"opaque" }) catch |e| refuse(@typeName(C), e)) catch |e| refuse(@typeName(C), e);
        for (list) |C| _ = T.takeWhole(to, .of(C)) catch |e| refuse(@typeName(C), e);
        for (.{ classes, more }) |given| for (given) |M| {
            // A Zig type, types built together, or one definition.
            const defs: []const TypeDef = if (@TypeOf(M) == type) defOf(M)[0..1] else if (@TypeOf(M) == Group) M.types else M[0..1];
            at = .{ .group = if (@TypeOf(M) == Group) M.types else &.{} };
            for (defs) |*d| _ = T.take(to, d) catch |e| refused(d.name, e, at);
        };
        T.rest(to) catch |e| refused("", e, at);
        T.implementAll(to, 0) catch |e| refused("", e, at);
        markRefs(to, 0);

        // What was used, as constants that refer to each other.
        const own_codecs = codecs[0..codecs_n].*;
        const own_stored = stored_pool[0..stored_n].*;
        const own_ids = id_pool[0..ids_n].*;
        const own_numbers = number_pool[0..numbers_n].*;
        const own_open = open[0..open_n].*;
        const own_enum_names = name_pool[0..pool_names_n].*;
        for (pooled_enums[0..pooled_n]) |t| {
            const e = &infos[t.index()].type.@"enum";
            if (e.field_names.len == 0) continue;
            e.field_names = own_enum_names[e.field_names.ptr - &name_pool ..][0..e.field_names.len];
            e.field_values = own_numbers[e.field_values.ptr - &number_pool ..][0..e.field_values.len];
        }
        const own_fields = field_pool[0..fields_n].*;
        const own_slots = slot_pool[0..slots_n].*;
        for (implementation_pool[0..implementations_n]) |*m| m.functions = if (m.functions.len == 0) &.{} else own_slots[m.functions.ptr - &slot_pool ..][0..m.functions.len];
        const own_implementations = implementation_pool[0..implementations_n].*;
        for (function_pool[0..functions_n]) |*f| f.signature.param_types = ownIds(&own_ids, &id_pool, f.signature.param_types);
        const own_functions = function_pool[0..functions_n].*;
        for (infos[0..n]) |*inf| {
            if (inf.codec) |c| inf.codec = &own_codecs[c - &codecs[0]];
            switch (inf.type) {
                .@"struct" => |*s| s.fields = if (s.fields.len == 0) &.{} else own_fields[s.fields.ptr - &field_pool ..][0..s.fields.len],
                .@"union" => |*u| {
                    u.fields = if (u.fields.len == 0) &.{} else own_fields[u.fields.ptr - &field_pool ..][0..u.fields.len];
                    if (u.tag_values.len > 0) u.tag_values = own_numbers[u.tag_values.ptr - &number_pool ..][0..u.tag_values.len];
                },
                .class => |*c| {
                    c.ancestors = ownIds(&own_ids, &id_pool, c.ancestors);
                    if (c.stored) |s| c.stored = &own_stored[s - &stored_pool[0]];
                    if (c.interfaces.len > 0) c.interfaces = own_implementations[c.interfaces.ptr - &implementation_pool ..][0..c.interfaces.len];
                },
                .@"fn" => |*g| g.param_types = ownIds(&own_ids, &id_pool, g.param_types),
                .interface => |*i| i.functions = if (i.functions.len == 0) &.{} else own_functions[i.functions.ptr - &function_pool ..][0..i.functions.len],
                else => {},
            }
        }
        const own_infos = infos[0..n].*;

        // The three tables that find things, no longer than they need be.
        var by_key: [room(zig_n)]Table.Keyed = @splat(.{});
        for (zig) |k| if (k.key != null) {
            var i: usize = k.hash;
            while (by_key[i & (by_key.len - 1)].key != null) i += 1;
            by_key[i & (by_key.len - 1)] = k;
        };
        var names_n: usize = 0;
        for (names) |t| names_n += @intFromBool(t != .none);
        var by_name: [room(names_n)]TypeId = @splat(.none);
        for (names) |t| if (t != .none) {
            var i: usize = hashName(@backingInt(infos[t.index()].scope), infos[t.index()].name);
            while (by_name[i & (by_name.len - 1)] != .none) i += 1;
            by_name[i & (by_name.len - 1)] = t;
        };
        var ops_n: usize = 0;
        for (ops) |m| ops_n += @intFromBool(m.key != null);
        var by_op: [room(ops_n)]Table.Method = @splat(.{});
        for (ops) |m| if (m.key) |k| {
            var i = Table.hashOp(k);
            while (by_op[i & (by_op.len - 1)].key != null) i += 1;
            by_op[i & (by_op.len - 1)] = m;
        };
        const own_keys = by_key;
        const own_names = by_name;
        const own_ops = by_op;
        return .{ .table = .{ .infos = &own_infos, .zig = &own_keys, .names = &own_names, .methods = &own_ops }, .open = &own_open };
    }
}

/// What `ids`, in `pool`, is in `own`, the part of it kept.
fn ownIds(comptime own: []const TypeId, comptime pool: [*]const TypeId, comptime ids: []const TypeId) []const TypeId {
    return if (ids.len == 0) &.{} else own[ids.ptr - pool ..][0..ids.len];
}

/// How long an open-addressed table of `n` is: a power of two, at least
/// half of it empty.
fn room(n: usize) usize {
    return std.math.ceilPowerOfTwoAssert(usize, 2 * n + 1);
}

fn refused(comptime name: []const u8, comptime e: Error, comptime at: At) noreturn {
    const p: Problem = .{ .err = e, .type = if (at.type.len > 0) at.type else name, .field = at.field };
    @compileError("static type table: " ++ p.formatText());
}

fn refuse(comptime name: []const u8, comptime e: Error) noreturn {
    @compileError(name ++ " can't be in a static type table: " ++ @errorName(e));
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
    const ext = try r.define(al, &.{ .name = "gridfinity", .kind = .namespace });
    const again: TypeDef = .{ .name = "Bin", .scope = .{ .id = ext }, .kind = .{ .class = .{ .parent = .{ .id = space }, .fields = &.{
        .{ .name = "height", .type = .of(f64) },
        .{ .name = "base", .type = .of(Ref(Space)) },
    } } } };
    const bin = try r.define(al, &again);
    try std.testing.expect(r.isA(bin, space));
    try std.testing.expectEqual(bin, r.lookup(ext, "Bin").?);
    try std.testing.expect(r.lookup(.none, "Bin") == null);
    try std.testing.expectEqual(space, r.resolve(ext, "Space").?);
    var b: [64]u8 = undefined;
    try std.testing.expectEqualStrings("gridfinity.Bin", r.qualifiedName(bin, &b));
    try std.testing.expect(r.get(bin).?.holds_refs);
    // Two extensions may each have a Bin.
    const other: TypeDef = .{ .name = "other", .kind = .namespace };
    _ = try r.define(al, &.{ .name = "Bin", .scope = .{ .def = &other }, .kind = .{ .class = .{ .parent = .{ .id = space } } } });
    const n = r.count();
    try std.testing.expectError(error.Duplicate, r.define(al, &again));
    try std.testing.expectEqual(n, r.count());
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
    const ext = try r.define(al, &.{ .name = "Ext", .kind = .{ .class = .{ .parent = .{ .id = frame }, .fields = &.{.{ .name = "w", .type = .of(f64) }} } } });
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
    try std.testing.expectEqual(@as(TypeId, @fromBackingInt(@intCast(2))), frame_id);

    var r: Registry = .{};
    defer r.deinit(al);
    try S.register(&r);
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
    const ext = try r.define(al, &.{ .name = "Ext", .kind = .{ .class = .{ .parent = .{ .id = frame_id } } } });
    const b = try r.create(al, ext);
    defer r.destroy(al, b);
    S.partAs(&r, Frame, b).?.margin = 9;
    try std.testing.expectEqual(@as(u8, 9), r.partAs(Frame, b).?.margin);

    var other: Registry = .{};
    defer other.deinit(al);
    _ = try other.zigType(al, u8);
    try std.testing.expectError(error.NotEmpty, S.register(&other));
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
    try std.testing.expectEqualStrings("Shape2.kind.tag", r.get(u.tag_type).?.name);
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

test "a static table is the one made at run time, type for type" {
    const al = std.testing.allocator;
    const S = StaticWith(.{ Frame, Sketch, Tree }, .{ Shape, []const Node, fn (f64, *const Space) error{No}!u32 });
    const fixed = S.registry();
    // The same types, taken in one by one.
    var r: Registry = .{};
    defer r.deinit(al);
    inline for (.{ Frame, Sketch, Tree, Shape, []const Node, fn (f64, *const Space) error{No}!u32 }) |T| _ = try r.zigType(al, T);
    try std.testing.expectEqual(r.count(), fixed.count());
    try std.testing.expectEqual(@as(usize, 0), fixed.checkLayouts());
    inline for (.{ Space, Canvas, Frame, Sketch, Tree, Node, Shape, ?[4]f64, []const Ref(Space), Ref(Space), fn (f64, *const Space) error{No}!u32 }) |T| {
        const a = fixed.get(fixed.idOf(T).?).?;
        const b = r.get(r.idOf(T).?).?;
        try std.testing.expectEqualStrings(b.name, a.name);
        try std.testing.expectEqual(b.size, a.size);
        try std.testing.expectEqual(b.holds_refs, a.holds_refs);
        try std.testing.expectEqual(std.meta.activeTag(b.type), std.meta.activeTag(a.type));
    }
    try std.testing.expect(comptime S.find(Shape) != null and S.find(u7) == null);
    try std.testing.expectEqual(fixed.idOf([]const Node).?, comptime S.find([]const Node).?);
    try std.testing.expectEqual(S.id(Frame), fixed.lookup(.none, "WorkArea").?);
    try std.testing.expect(fixed.lookup(.none, "Nothing") == null and fixed.idOf(u7) == null);
}

const Node = struct { children: []const Node = &.{}, to: Ref(Space) = .{} };
const Tree = struct {
    pub const _class = .{};
    root: Node = .{},
};

test "a type that contains itself keeps the references inside it" {
    const al = std.testing.allocator;
    const S = Static(.{Tree});
    inline for (.{ false, true }) |fixed| {
        var r: Registry = if (fixed) S.registry() else .{};
        defer r.deinit(al);
        const o = try r.create(al, try r.class(al, Tree));
        defer r.destroy(al, o);
        const s = try r.create(al, try r.class(al, Space));
        defer r.destroy(al, s);
        const kids = [_]Node{.{ .to = .of(s) }};
        r.partAs(Tree, o).?.root.children = &kids;
        defer r.partAs(Tree, o).?.root.children = &.{};
        var n: usize = 0;
        r.eachRef(o, &n, struct {
            fn f(c: *usize, _: Obj) void {
                c.* += 1;
            }
        }.f);
        try std.testing.expectEqual(@as(usize, 1), n);
    }
}

// Types put together by hand, beside Zig's own: each layer of `TypeDef`.
const by_hand = struct {
    const Fit = enum(u2) { loose, snug, tight };
    const fit: TypeDef = .{ .name = "Fit", .kind = .{ .@"enum" = .{ .field_names = &.{ "loose", "snug", "tight" } } } };
    const Signed = enum(i8) { below = -3, above = 4 };
    const signed: TypeDef = .{ .name = "Signed", .kind = .{ .@"enum" = .{ .field_names = &.{ "below", "above" }, .field_values = &.{ -3, 4 }, .tag_type = .of(i8) } } };
    const Row = extern struct { a: u8, b: f64, c: [3]u16, d: ?*const u8 };
    const row: TypeDef = .{ .name = "Row", .kind = .{ .@"struct" = .{ .fields = &.{
        .{ .name = "a", .type = .{ .def = &.{ .name = "u8", .kind = .{ .int = .{ .signedness = .unsigned, .bits = 8 } } } } },
        .{ .name = "b", .type = .{ .def = &.{ .name = "f64", .kind = .{ .float = .{ .bits = 64 } } } } },
        .{ .name = "c", .type = .{ .def = &.{ .kind = .{ .array = .{ .child = .of(u16), .len = 3 } } } } },
        .{ .name = "d", .type = .{ .def = &.{ .kind = .{ .optional = .{ .child = .{ .def = &.{ .kind = .{ .pointer = .{ .child = .of(u8) } } } } } } } } },
    } } } };
    const Bits = packed struct { on: bool, level: u5, fit: Fit, rest: u12 };
    const bits: TypeDef = .{ .name = "Bits", .kind = .{ .@"struct" = .{ .layout = .@"packed", .fields = &.{
        .{ .name = "on", .type = .of(bool) },
        .{ .name = "level", .type = .of(u5) },
        .{ .name = "fit", .type = .{ .def = &fit } },
        .{ .name = "rest", .type = .of(u12) },
    } } } };
    const Bare = union { a: u32, b: [3]u16, c: void };
    const bare: TypeDef = .{ .name = "Bare", .kind = .{ .@"union" = .{ .fields = &.{
        .{ .name = "a", .type = .of(u32) },
        .{ .name = "b", .type = .of([3]u16) },
        .{ .name = "c", .type = .of(void) },
    } } } };
    const Tagged = union(enum) { a: f64, b: u8, c };
    const tagged: TypeDef = .{ .name = "Tagged", .kind = .{ .@"union" = .{ .tag_type = .auto, .fields = &.{
        .{ .name = "a", .type = .of(f64) },
        .{ .name = "b", .type = .of(u8) },
        .{ .name = "c", .type = .of(void) },
    } } } };
    const Maybe = ?u32;
    const maybe: TypeDef = .{ .kind = .{ .optional = .{ .child = .of(u32) } } };
    // A class and one extending it, each naming the other.
    const ns: TypeDef = .{ .name = "bins", .kind = .namespace };
    const bin: TypeDef = .{ .name = "Bin", .scope = .{ .def = &ns }, .kind = .{ .class = .{ .parent = .of(Space), .fields = &.{
        .{ .name = "width", .type = .of(f64), .default_value_ptr = &@as(f64, 42) },
        .{ .name = "lid", .type = .{ .def = &.{ .kind = .{ .ref = .{ .def = &lidded } } } } },
        .{ .name = "parts", .type = .{ .def = &.{ .kind = .{ .pointer = .{ .child = .{ .def = &node }, .size = .slice } } } } },
    } } } };
    const lidded: TypeDef = .{ .name = "Lidded", .scope = .{ .def = &ns }, .kind = .{ .class = .{ .parent = .{ .def = &bin }, .fields = &.{
        .{ .name = "how", .type = .{ .def = &bits } },
        .{ .name = "fit", .type = .{ .def = &fit } },
    } } } };
    const node: TypeDef = .{ .name = "Node", .kind = .{ .@"struct" = .{ .fields = &.{
        .{ .name = "kids", .type = .{ .def = &.{ .kind = .{ .pointer = .{ .child = .{ .def = &node }, .size = .slice } } } } },
        .{ .name = "to", .type = .{ .def = &.{ .kind = .{ .ref = .{ .def = &bin } } } } },
    } } } };
    const pairs = .{ .{ Fit, &fit }, .{ Signed, &signed }, .{ Row, &row }, .{ Bits, &bits }, .{ Bare, &bare }, .{ Tagged, &tagged }, .{ Maybe, &maybe } };
};

/// (Tests.) Two types of the same shape, all the way in.
pub fn expectSame(a: *const Registry, t: TypeId, b: *const Registry, u: TypeId) !void {
    const x = a.get(t).?;
    const y = b.get(u).?;
    try std.testing.expectEqual(x.size, y.size);
    try std.testing.expectEqual(x.alignment, y.alignment);
    try std.testing.expectEqual(x.holds_refs, y.holds_refs);
    try std.testing.expectEqual(std.meta.activeTag(x.type), std.meta.activeTag(y.type));
    switch (x.type) {
        .int => |i| try std.testing.expectEqual(i, y.type.int),
        .@"enum" => |e| {
            try std.testing.expectEqualSlices(i64, e.field_values, y.type.@"enum".field_values);
            for (e.field_names, y.type.@"enum".field_names) |n, m| try std.testing.expectEqualStrings(n, m);
            try expectSame(a, e.tag_type, b, y.type.@"enum".tag_type);
        },
        inline .@"struct", .@"union" => |s, k| {
            const s2 = @field(y.type, @tagName(k));
            try std.testing.expectEqual(s.fields.len, s2.fields.len);
            for (s.fields, s2.fields) |f, g| {
                try std.testing.expectEqualStrings(f.name, g.name);
                try std.testing.expectEqual(f.offset, g.offset);
                try std.testing.expectEqual(f.bit, g.bit);
                try std.testing.expectEqual(f.notes.unsaved, g.notes.unsaved);
                if (a.get(f.type).?.type != .pointer) try expectSame(a, f.type, b, g.type);
            }
            if (k == .@"union" and s.tag_type != .none) try expectSame(a, s.tag_type, b, s2.tag_type);
            if (k == .@"struct" and s.backing_integer != .none) try expectSame(a, s.backing_integer, b, s2.backing_integer);
        },
        .optional => |o| {
            try std.testing.expectEqual(o.zero_null, y.type.optional.zero_null);
            try expectSame(a, o.child, b, y.type.optional.child);
        },
        .array => |n| try expectSame(a, n.child, b, y.type.array.child),
        .class => |c| {
            const c2 = y.type.class;
            try std.testing.expectEqual(c.part_offset, c2.part_offset);
            try std.testing.expectEqual(c.ancestors.len, c2.ancestors.len);
            try expectSame(a, c.part, b, c2.part);
            if (c.parent != .none) try expectSame(a, c.parent, b, c2.parent);
        },
        else => {},
    }
}

test "types put together by hand are Zig's own" {
    const al = std.testing.allocator;
    var r: Registry = .{};
    defer r.deinit(al);
    inline for (by_hand.pairs) |p| {
        const zig = try r.zigType(al, p[0]);
        const made = try r.define(al, p[1]);
        try std.testing.expect(zig != made);
        try expectSame(&r, zig, &r, made);
    }
    // A union read through its layout alone, as Zig reads it.
    const u = r.get(try r.define(al, &by_hand.tagged)).?.type.@"union";
    var v: by_hand.Tagged = .{ .b = 7 };
    if (by_hand.Tagged != void and u.payload_at == 0) {
        try std.testing.expectEqual(@as(u32, 1), u.active(&v));
        try std.testing.expectEqual(@as(u8, 7), @as(*u8, @ptrCast(u.payload(&v))).*);
    }
}

test "one definition, a constant and at run time" {
    const al = std.testing.allocator;
    const S = StaticWith(.{ Space, &by_hand.lidded }, .{ &by_hand.tagged, &by_hand.fit });
    const fixed = S.registry();
    var r: Registry = .{};
    defer r.deinit(al);
    _ = try r.class(al, Space);
    var ids: [3]TypeId = undefined;
    try r.defineAll(al, &.{ &by_hand.lidded, &by_hand.tagged, &by_hand.fit }, &ids);
    try std.testing.expectEqual(fixed.count(), r.count());
    inline for (.{ &by_hand.lidded, &by_hand.tagged, &by_hand.fit }, 0..) |d, i| try expectSame(&fixed, S.id(d), &r, ids[i]);
    try std.testing.expect(comptime S.find(&by_hand.row) == null);
    // Each names the other: a reference to a class that extends this one.
    const ns = fixed.lookup(.none, "bins").?;
    const bin = fixed.lookup(ns, "Bin").?;
    const lidded = fixed.lookup(ns, "Lidded").?;
    try std.testing.expect(fixed.isA(lidded, bin) and fixed.isA(bin, S.id(Space)));
    var any = S.registry();
    defer any.deinit(al);
    const o = try any.create(al, lidded);
    defer any.destroy(al, o);
    try std.testing.expectEqual(@as(f64, 42), any.number(any.fieldOf(o, "width").?.ptr, any.fieldOf(o, "width").?.type).?);
    // Fields one inside the other are found by where their type is.
    try std.testing.expect(fixed.get(bin).?.holds_refs and fixed.get(S.find(&by_hand.node).?).?.holds_refs);
}

test "a definition that can't be is refused, and leaves nothing" {
    const al = std.testing.allocator;
    var r: Registry = .{};
    defer r.deinit(al);
    const D = struct {
        const loop: TypeDef = .{ .name = "Loop", .kind = .{ .@"struct" = .{ .fields = &.{ .{ .name = "n", .type = .of(u8) }, .{ .name = "me", .type = .{ .def = &loop } } } } } };
        const above: TypeDef = .{ .name = "Above", .kind = .{ .class = .{ .parent = .{ .def = &above } } } };
        const twice: TypeDef = .{ .name = "T", .kind = .{ .@"struct" = .{ .fields = &.{ .{ .name = "a", .type = .of(u8) }, .{ .name = "a", .type = .of(u8) } } } } };
        const small: TypeDef = .{ .name = "S", .layout = .{ .size = 4, .alignment = 4 }, .kind = .{ .@"struct" = .{ .fields = &.{.{ .name = "a", .type = .of(u64) }} } } };
        const narrow: TypeDef = .{ .name = "E", .kind = .{ .@"enum" = .{ .field_names = &.{"a"}, .field_values = &.{300}, .tag_type = .of(u8) } } };
        const no_tag: TypeDef = .{ .name = "U", .kind = .{ .@"union" = .{ .tag_type = .{ .type = .of(by_hand.Fit) }, .fields = &.{.{ .name = "a", .type = .of(u8) }} } } };
        const slice_bits: TypeDef = .{ .name = "P", .kind = .{ .@"struct" = .{ .layout = .@"packed", .fields = &.{.{ .name = "a", .type = .of([]const u8) }} } } };
        const from_int: TypeDef = .{ .name = "C", .scope = .{ .def = &by_hand.ns }, .kind = .{ .class = .{ .parent = .of(u8) } } };
    };
    inline for (.{ &D.loop, &D.above, &D.small, &D.narrow, &D.no_tag, &D.slice_bits }) |d| try std.testing.expectError(error.BadDefinition, r.define(al, d));
    try std.testing.expectError(error.Duplicate, r.define(al, &D.twice));
    try std.testing.expectError(error.NotAClass, r.define(al, &D.from_int));
    try std.testing.expectError(error.NoSuchType, r.define(al, &.{ .kind = .{ .ref = .{ .id = @fromBackingInt(@intCast(900)) } } }));
    try std.testing.expectEqual(@as(usize, 0), r.count());
    try std.testing.expect(r.idOf(u8) == null and r.lookup(.none, "bins") == null);
}
