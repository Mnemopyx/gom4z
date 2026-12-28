// SPDX-License-Identifier: MIT
// Copyright (c) 2026 the Graven authors. MIT-licensed, as Zig's runtime is (Mnemopyx, 2026-12-19): see LICENSE.

//! Run-time reflection shaped like Zig's compile-time reflection
//! (Mnemopyx, 2026-12-21: "To what extent can our runtime reflection be
//! made to look like the comptime reflection interface?").
//!
//! Two reflectors, one interface:
//!
//! - `ct` (`Comptime`): over Zig types, at compile time (`@typeInfo`,
//!   `@sizeOf`, `@field` …).
//! - `Runtime`: over the type table (`Registry`), at run time: the same
//!   calls, `TypeId` where the other has `type`, `Value` (address + type)
//!   where the other has a typed pointer.
//!
//! `typeInfo` gives the same tagged union for both, `TypeInfo(H)` (`H` is
//! `type` or `TypeId`), laid out as Zig 0.17's `std.builtin.Type`:
//! `.@"struct"` with `field_names`, `field_types`, `field_attrs`;
//! `.@"enum"` with `tag_type`, `field_names`, `field_values`; and so on.
//! So generic code, given either reflector, is written once:
//!
//!     fn dump(R: anytype, w: *Writer, v: anytype) !void {
//!         switch (R.kindOf(v)) {
//!             .int => try w.print("{d}", .{R.int(v)}),
//!             .@"struct", .@"union" => try R.eachChild(v, &ctx),
//!             …
//!
//! With `ct` the switch is decided at compile time (only the matching
//! prong is compiled, as with `@typeInfo`); with a `Runtime` it runs.
//! (`kindOf(v)` rather than `typeInfo(typeOf(v))`: a function giving a
//! `type` cannot take a run-time `v`, but an `inline` one giving the
//! kind can, and its answer is still known at compile time.)
//!
//! Where the two differ, and why:
//!
//! - **Loops.** `inline for` over a comptime field list cannot be written
//!   over a run-time one, so field, element and payload visits go through
//!   `eachChild(v, ctx)`, which unrolls for `ct` and loops for `Runtime`.
//!   The field lists are still there for code that wants them.
//! - **Classes.** A class (a `_class`-tagged struct and the classes it
//!   extends) reflects as one `.@"struct"` holding every part's fields,
//!   root first, offsets from the object's start, `base` naming the class
//!   it extends: as one flat Zig struct would. A compile-time instance of
//!   a derived class is an `Instance(C)`.
//! - **gom4z's own kinds.** `.ref` (a `Ref(C)`), `.function` (a `Fn(F)`),
//!   `.interface` and `.namespace` have no `std.builtin.Type` counterpart; both
//!   reflectors report them.
//! - **Not in the table.** `comptime` fields, `comptime_int`, `type`,
//!   generic and inline functions, vectors, frames, declarations (only
//!   what is tagged, `_class`/`_fields`/`_fns`, is visible at run time).
//!   `ct` reports what the table cannot hold as `.@"opaque"`, as the table
//!   does. Error sets are their numbers (`.int`).
//! - **Missing fields.** `@offsetOf(T, "nope")` is a compile error; at run
//!   time it is `null`, so both reflectors return optionals.

const std = @import("std");
const model = @import("model.zig");
const Allocator = std.mem.Allocator;
const Registry = model.Registry;
const TypeId = model.TypeId;
const native_endian = @import("builtin").cpu.arch.endian();

// ------------------------------------------------------------ the shape

/// A type described as `@typeInfo` describes it, over type handles `H`
/// (`type` at compile time, `TypeId` at run time).
pub fn TypeInfo(comptime H: type) type {
    return union(enum) {
        void,
        bool,
        int: Int,
        float: Float,
        pointer: Pointer(H),
        array: Array(H),
        @"struct": Struct(H),
        optional: Optional(H),
        @"enum": Enum(H),
        @"union": Union(H),
        @"fn": Fn(H),
        @"opaque",
        // gom4z's own:
        /// A typed reference (`Ref(C)`): the class it refers to.
        ref: H,
        /// A function as a value (`Fn(F)`): its signature (an `.@"fn"`).
        function: H,
        /// What a class may say it does: its functions' names.
        interface: []const []const u8,
        /// A scope for names only.
        namespace,
    };
}

/// A type's kind: `TypeInfo`'s tag, the same names at both times.
pub const Kind = std.meta.Tag(TypeInfo(TypeId));

pub const Int = std.builtin.Type.Int;
pub const Float = std.builtin.Type.Float;

pub fn Pointer(comptime H: type) type {
    return struct {
        size: std.builtin.Type.Pointer.Size,
        attrs: struct { @"const": bool = false },
        /// What it points to (at run time `.none` when the table does not
        /// know: `anyopaque`, a function).
        child: H,
    };
}

pub fn Array(comptime H: type) type {
    return struct {
        len: usize,
        child: H,
        /// Whether a sentinel follows the elements (its value is not in
        /// the table).
        has_sentinel: bool,
    };
}

pub fn Struct(comptime H: type) type {
    return struct {
        field_names: []const []const u8,
        field_types: []const H,
        field_attrs: []const FieldAttributes,
        /// A class: the class it extends (its fields come first in the
        /// lists above); null for a plain struct or a root class.
        base: ?H = null,
        /// Whether it is a class (an object type).
        is_class: bool = false,
    };
}

pub const FieldAttributes = struct {
    @"align": ?usize = null,
    default_value_ptr: ?*const anyopaque = null,
    /// From the start of the value (`@offsetOf`): for a class, of the
    /// object.
    offset: usize,

    pub fn defaultValue(a: FieldAttributes, comptime T: type) ?T {
        const p: *const T = @ptrCast(@alignCast(a.default_value_ptr orelse return null));
        return p.*;
    }
};

pub fn Optional(comptime H: type) type {
    return struct { child: H };
}

pub fn Enum(comptime H: type) type {
    return struct {
        tag_type: H,
        field_names: []const []const u8,
        field_values: []const i64,
    };
}

pub fn Union(comptime H: type) type {
    return struct {
        /// Null: untagged (its active field unknown at run time).
        tag_type: ?H,
        field_names: []const []const u8,
        field_types: []const H,
    };
}

pub fn Fn(comptime H: type) type {
    return struct {
        param_types: []const ?H,
        /// Its result (the payload when it may fail).
        return_type: ?H,
        /// Whether it returns an error union.
        fallible: bool,
    };
}

/// Where `eachChild` found a child: a field (or a union's active field),
/// an element, an optional's payload, a single pointer's target.
pub const Label = union(enum) {
    field: []const u8,
    index: usize,
    some,
    deref,
};

/// A value at run time: where it is and its type (`Obj` for any value,
/// not only objects).
pub const Value = struct {
    ptr: *anyopaque,
    type: TypeId,

    pub fn of(o: model.Obj) Value {
        return .{ .ptr = o.ptr, .type = o.type };
    }
};

// ------------------------------------------------------------ compile time

/// The compile-time reflector (a value, so generic code takes either kind
/// as `R: anytype`).
pub const ct: Comptime = .{};

pub const Comptime = struct {
    /// What `typeInfo` returns.
    pub const Info = TypeInfo(type);
    /// What a type is to this reflector.
    pub const Handle = type;

    pub fn typeInfo(_: Comptime, comptime T: type) Info {
        return comptime infoOf(T);
    }

    /// Which kind of type the value `v` points to is (`typeInfo`'s tag),
    /// known at compile time: a `switch` on it compiles only the matching
    /// prong. (A function returning the `type` itself cannot be called
    /// with a run-time `v`; this one can, being `inline`.)
    pub inline fn kindOf(_: Comptime, v: anytype) Kind {
        return comptime @fromBackingInt(@intCast(@backingInt(std.meta.activeTag(infoOf(Pointee(@TypeOf(v)))))));
    }

    /// Whether `v` points to a slice.
    pub inline fn isSlice(_: Comptime, v: anytype) bool {
        const T = Pointee(@TypeOf(v));
        return comptime @typeInfo(T) == .pointer and @typeInfo(T).pointer.size == .slice;
    }

    pub fn typeName(_: Comptime, comptime T: type) []const u8 {
        return comptime model.shortName(T);
    }

    /// `@sizeOf`; a class's whole instance.
    pub fn sizeOf(_: Comptime, comptime T: type) usize {
        if (comptime model.isClass(T)) return comptime model.layoutOf(T).size;
        return @sizeOf(T);
    }

    pub fn alignOf(_: Comptime, comptime T: type) usize {
        if (comptime model.isClass(T)) return comptime model.layoutOf(T).alignment;
        return @alignOf(T);
    }

    pub fn hasField(_: Comptime, comptime T: type, comptime name: []const u8) bool {
        return comptime fieldIndex(T, name) != null;
    }

    /// `@offsetOf`; a class's from the object's start. Null: no such field.
    pub fn offsetOf(_: Comptime, comptime T: type, comptime name: []const u8) ?usize {
        const i = comptime fieldIndex(T, name) orelse return null;
        return comptime infoOf(T).@"struct".field_attrs[i].offset;
    }

    /// `@FieldType`. Null: no such field.
    pub fn FieldType(_: Comptime, comptime T: type, comptime name: []const u8) ?type {
        const i = comptime fieldIndex(T, name) orelse return null;
        return comptime infoOf(T).@"struct".field_types[i];
    }

    /// Whether `T` is `B` or extends it (any type is itself).
    pub fn isA(_: Comptime, comptime T: type, comptime B: type) bool {
        return comptime extendsOrIs(T, B);
    }

    /// `&@field(v.*, name)`: a pointer to field `name` of the struct (or
    /// object) `v` points to.
    pub fn field(_: Comptime, v: anytype, comptime name: []const u8) FieldPtr(@TypeOf(v), name) {
        const T = Pointee(@TypeOf(v));
        if (comptime model.isClass(T) and isInstance(@TypeOf(v))) {
            const L = comptime model.layoutOf(T);
            inline for (L.chain) |P| {
                if (comptime @hasField(P, name)) return &@field(v.part(P).*, name);
            }
        }
        return &@field(v.*, name);
    }

    /// Calls `ctx.child(label, child)` for each part of `v`: every field
    /// of a struct (or object, root class first), a tagged union's active
    /// field, an array's or slice's elements, an optional's payload, a
    /// single pointer's target. `ctx`'s type declares `Error`.
    pub fn eachChild(_: Comptime, v: anytype, ctx: anytype) ErrorOf(@TypeOf(ctx))!void {
        const P = @TypeOf(v);
        const T = Pointee(P);
        if (comptime isInstance(P)) {
            const L = comptime model.layoutOf(T);
            inline for (L.chain) |Part| {
                inline for (comptime std.meta.fieldNames(Part)) |n| try ctx.child(.{ .field = n }, &@field(v.part(Part).*, n));
            }
            return;
        }
        switch (comptime infoOf(T)) {
            .@"struct" => {
                if (comptime model.isClass(T) and model.layoutOf(T).chain.len > 1)
                    @compileError(@typeName(T) ++ " extends another class: reflect over an Instance(" ++ @typeName(T) ++ ")");
                inline for (comptime std.meta.fieldNames(T)) |n| try ctx.child(.{ .field = n }, &@field(v.*, n));
            },
            .@"union" => |u| if (u.tag_type != null) switch (v.*) {
                inline else => |*p, tag| try ctx.child(.{ .field = @tagName(tag) }, p),
            },
            .optional => if (v.*) |*p| try ctx.child(.some, p),
            .array => for (v, 0..) |*e, i| try ctx.child(.{ .index = i }, e),
            .pointer => |p| switch (p.size) {
                .slice => for (v.*, 0..) |*e, i| try ctx.child(.{ .index = i }, e),
                .one => if (comptime p.child != anyopaque) try ctx.child(.deref, v.*),
                else => {},
            },
            else => {},
        }
    }

    /// An int, enum (its value), bool or error (its number) as an integer.
    pub fn int(_: Comptime, v: anytype) i128 {
        const T = Pointee(@TypeOf(v));
        return switch (@typeInfo(T)) {
            .int => v.*,
            .@"enum" => @backingInt(v.*),
            .bool => @intFromBool(v.*),
            .error_set => @intFromError(v.*),
            else => @compileError(@typeName(T) ++ " is not a number"),
        };
    }

    pub fn float(_: Comptime, v: anytype) f64 {
        const T = Pointee(@TypeOf(v));
        return switch (@typeInfo(T)) {
            .float => @floatCast(v.*),
            .int => @floatFromInt(v.*),
            else => @compileError(@typeName(T) ++ " is not a number"),
        };
    }

    pub fn boolean(_: Comptime, v: anytype) bool {
        return v.*;
    }

    /// An enum value's name; null for an unnamed value.
    pub fn tagName(_: Comptime, v: anytype) ?[]const u8 {
        return std.enums.tagName(Pointee(@TypeOf(v)), v.*);
    }

    /// A slice of bytes (`[]const u8`) as text; null for anything else.
    pub fn bytes(_: Comptime, v: anytype) ?[]const u8 {
        const T = Pointee(@TypeOf(v));
        if (comptime @typeInfo(T) == .pointer and @typeInfo(T).pointer.size == .slice and
            @typeInfo(T).pointer.child == u8) return v.*;
        return null;
    }

    /// What a reference (`Ref(C)`) refers to; null when none.
    pub fn refObj(_: Comptime, v: anytype) ?model.Obj {
        return v.obj();
    }
};

fn extendsOrIs(comptime T: type, comptime B: type) bool {
    var at = T;
    while (true) {
        if (at == B) return true;
        if (!model.isClass(at) or !@hasField(@TypeOf(at._class), "extends")) return false;
        at = at._class.extends;
    }
}

fn isInstance(comptime P: type) bool {
    const T = @typeInfo(P).pointer.child;
    return @typeInfo(T) == .@"struct" and @hasDecl(T, "gom_instance_of");
}

fn Pointee(comptime P: type) type {
    const T = @typeInfo(P).pointer.child;
    if (@typeInfo(T) == .@"struct" and @hasDecl(T, "gom_instance_of")) return T.gom_instance_of;
    return T;
}

fn FieldPtr(comptime P: type, comptime name: []const u8) type {
    const T = Pointee(P);
    const is_const = @typeInfo(P).pointer.attrs.@"const";
    const F = (comptime ct.FieldType(T, name)) orelse @compileError(@typeName(T) ++ " has no field " ++ name);
    return if (is_const) *const F else *F;
}

fn ErrorOf(comptime Ctx: type) type {
    const C = switch (@typeInfo(Ctx)) {
        .pointer => |p| p.child,
        else => Ctx,
    };
    return C.Error;
}

fn fieldIndex(comptime T: type, comptime name: []const u8) ?usize {
    const inf = infoOf(T);
    if (inf != .@"struct") return null;
    for (inf.@"struct".field_names, 0..) |n, i| if (std.mem.eql(u8, n, name)) return i;
    return null;
}

/// `T` as `TypeInfo(type)`: `@typeInfo`'s shape, classes flattened.
fn infoOf(comptime T: type) TypeInfo(type) {
    comptime {
        @setEvalBranchQuota(100_000);
        if (model.isClass(T)) {
            const L = model.layoutOf(T);
            var ns: []const []const u8 = &.{};
            var types: []const type = &.{};
            var attrs: []const FieldAttributes = &.{};
            for (L.chain, L.offsets) |P, off| {
                const s = @typeInfo(P).@"struct";
                for (s.field_names, s.field_types, s.field_attrs) |n, ft, a| {
                    ns = ns ++ &[_][]const u8{n};
                    types = types ++ &[_]type{ft};
                    attrs = attrs ++ &[_]FieldAttributes{.{ .@"align" = a.@"align", .default_value_ptr = a.default_value_ptr, .offset = off + @offsetOf(P, n) }};
                }
            }
            return .{ .@"struct" = .{
                .field_names = ns,
                .field_types = types,
                .field_attrs = attrs,
                .base = if (@hasField(@TypeOf(T._class), "extends")) T._class.extends else null,
                .is_class = true,
            } };
        }
        return switch (@typeInfo(T)) {
            .void => .void,
            .bool => .bool,
            .int => |i| .{ .int = i },
            .float => |f| .{ .float = f },
            .error_set => .{ .int = .{ .signedness = .unsigned, .bits = @bitSizeOf(anyerror) } },
            .pointer => |p| .{ .pointer = .{ .size = p.size, .attrs = .{ .@"const" = p.attrs.@"const" }, .child = p.child } },
            .array => |a| .{ .array = .{ .len = a.len, .child = a.child, .has_sentinel = a.sentinel_ptr != null } },
            .optional => |o| .{ .optional = .{ .child = o.child } },
            .@"enum" => |e| blk: {
                var vals: [e.field_values.len]i64 = undefined;
                for (e.field_values, 0..) |x, i| vals[i] = x;
                const final = vals;
                break :blk .{ .@"enum" = .{ .tag_type = e.tag_type, .field_names = names(e.field_names), .field_values = &final } };
            },
            .@"union" => |u| .{ .@"union" = .{ .tag_type = u.tag_type, .field_names = names(u.field_names), .field_types = u.field_types } },
            .@"fn" => |f| blk: {
                const R = f.return_type;
                const fallible = R != null and @typeInfo(R.?) == .error_union;
                break :blk .{ .@"fn" = .{
                    .param_types = f.param_types,
                    .return_type = if (fallible) @typeInfo(R.?).error_union.payload else R,
                    .fallible = fallible,
                } };
            },
            .@"struct" => |s| blk: {
                if (@hasDecl(T, "gom_ref_target")) break :blk .{ .ref = T.gom_ref_target };
                if (@hasDecl(T, "gom_fn")) break :blk .{ .function = T.gom_fn };
                var attrs: [s.field_names.len]FieldAttributes = undefined;
                for (s.field_names, s.field_attrs, 0..) |n, a, i| attrs[i] = .{ .@"align" = a.@"align", .default_value_ptr = a.default_value_ptr, .offset = @offsetOf(T, n) };
                const final = attrs;
                break :blk .{ .@"struct" = .{ .field_names = names(s.field_names), .field_types = s.field_types, .field_attrs = &final } };
            },
            else => .@"opaque",
        };
    }
}

fn names(comptime ns: []const [:0]const u8) []const []const u8 {
    comptime {
        var out: [ns.len][]const u8 = undefined;
        for (ns, 0..) |n, i| out[i] = n;
        const final = out;
        return &final;
    }
}

// ------------------------------------------------------------ run time

/// The run-time reflector over a registry's type table. `init` (and
/// `sync`, after types are added) build each type's `TypeInfo` once, so
/// `typeInfo` and the rest never allocate or fail, as their compile-time
/// counterparts don't.
pub const Runtime = struct {
    reg: *const Registry,
    al: Allocator,
    infos: std.ArrayList(TypeInfo(TypeId)) = .empty,

    pub const Info = TypeInfo(TypeId);
    pub const Handle = TypeId;

    pub fn init(al: Allocator, reg: *const Registry) Allocator.Error!Runtime {
        var rt: Runtime = .{ .reg = reg, .al = al };
        try rt.sync();
        return rt;
    }

    pub fn deinit(rt: *Runtime) void {
        for (rt.infos.items) |inf| switch (inf) {
            .@"struct" => |s| {
                rt.al.free(s.field_names);
                rt.al.free(s.field_types);
                rt.al.free(s.field_attrs);
            },
            .@"union" => |u| {
                rt.al.free(u.field_names);
                rt.al.free(u.field_types);
            },
            .@"fn" => |f| rt.al.free(f.param_types),
            .interface => |ns| rt.al.free(ns),
            else => {},
        };
        rt.infos.deinit(rt.al);
    }

    /// Describes the types added to the registry since the last call.
    pub fn sync(rt: *Runtime) Allocator.Error!void {
        const n = rt.reg.count();
        try rt.infos.ensureTotalCapacity(rt.al, n);
        while (rt.infos.items.len < n) {
            const t: TypeId = @fromBackingInt(@intCast(rt.infos.items.len));
            rt.infos.appendAssumeCapacity(try rt.describe(t));
        }
    }

    fn describe(rt: *Runtime, t: TypeId) Allocator.Error!Info {
        const r = rt.reg;
        const al = rt.al;
        return switch (r.get(t).?.type) {
            .void => .void,
            .bool => .bool,
            .int => |i| .{ .int = .{ .signedness = i.signedness, .bits = i.bits } },
            .float => |x| .{ .float = .{ .bits = x.bits } },
            .pointer => |p| .{ .pointer = .{ .size = p.size, .attrs = .{ .@"const" = p.attrs.@"const" }, .child = p.child } },
            .array => |a| .{ .array = .{ .len = a.len, .child = a.child, .has_sentinel = a.has_sentinel } },
            .optional => |o| .{ .optional = .{ .child = o.child } },
            .@"enum" => |e| .{ .@"enum" = .{ .tag_type = e.tag_type, .field_names = e.field_names, .field_values = e.field_values } },
            .@"union" => |u| blk: {
                const ns = try al.alloc([]const u8, u.fields.len);
                errdefer al.free(ns);
                const ts = try al.alloc(TypeId, u.fields.len);
                for (u.fields, 0..) |f, i| {
                    ns[i] = f.name;
                    ts[i] = f.type;
                }
                break :blk .{ .@"union" = .{ .tag_type = if (u.reachable()) u.tag_type else null, .field_names = ns, .field_types = ts } };
            },
            .@"fn" => |g| blk: {
                const ps = try al.alloc(?TypeId, g.param_types.len);
                for (g.param_types, 0..) |p, i| ps[i] = p;
                break :blk .{ .@"fn" = .{ .param_types = ps, .return_type = g.return_type, .fallible = g.fallible } };
            },
            .@"struct" => |s| try rt.flatStruct(&.{.{ .fields = s.fields, .at = 0 }}, null, false),
            .class => |c| blk: {
                var buf: [64]TypeId = undefined;
                const chain = r.chain(t, &buf);
                var parts: [64]PartAt = undefined;
                for (chain, 0..) |k, i| {
                    const cc = r.get(k).?.type.class;
                    parts[i] = .{ .fields = r.get(cc.part).?.type.@"struct".fields, .at = cc.part_offset };
                }
                break :blk try rt.flatStruct(parts[0..chain.len], if (c.parent != .none) c.parent else null, true);
            },
            .ref => |c| .{ .ref = c },
            .function => |g| .{ .function = g },
            .interface => |i| blk: {
                const ns = try al.alloc([]const u8, i.functions.len);
                for (i.functions, ns) |f, *n| n.* = f.name;
                break :blk .{ .interface = ns };
            },
            .namespace => .namespace,
            .@"opaque" => .@"opaque",
        };
    }

    const PartAt = struct { fields: []const model.Field, at: u32 };

    fn flatStruct(rt: *Runtime, parts: []const PartAt, base: ?TypeId, is_class: bool) Allocator.Error!Info {
        var n: usize = 0;
        for (parts) |p| n += p.fields.len;
        const ns = try rt.al.alloc([]const u8, n);
        errdefer rt.al.free(ns);
        const ts = try rt.al.alloc(TypeId, n);
        errdefer rt.al.free(ts);
        const ats = try rt.al.alloc(FieldAttributes, n);
        var i: usize = 0;
        for (parts) |p| for (p.fields) |f| {
            ns[i] = f.name;
            ts[i] = f.type;
            ats[i] = .{ .@"align" = if (f.@"align" != 0) f.@"align" else null, .default_value_ptr = f.default_value_ptr, .offset = p.at + f.offset };
            i += 1;
        };
        return .{ .@"struct" = .{ .field_names = ns, .field_types = ts, .field_attrs = ats, .base = base, .is_class = is_class } };
    }

    pub fn typeInfo(rt: *const Runtime, t: TypeId) Info {
        std.debug.assert(t.index() < rt.infos.items.len); // added since the last `sync`
        return rt.infos.items[t.index()];
    }

    pub fn typeOf(_: *const Runtime, v: Value) TypeId {
        return v.type;
    }

    pub fn kindOf(rt: *const Runtime, v: Value) Kind {
        return std.meta.activeTag(rt.typeInfo(v.type));
    }

    pub fn isSlice(rt: *const Runtime, v: Value) bool {
        const inf = rt.typeInfo(v.type);
        return inf == .pointer and inf.pointer.size == .slice;
    }

    pub fn typeName(rt: *const Runtime, t: TypeId) []const u8 {
        return rt.reg.get(t).?.name;
    }

    pub fn sizeOf(rt: *const Runtime, t: TypeId) usize {
        return @intCast(rt.reg.sizeOf(t) orelse 0);
    }

    pub fn alignOf(rt: *const Runtime, t: TypeId) usize {
        return @intCast(rt.reg.alignOf(t) orelse 1);
    }

    pub fn hasField(rt: *const Runtime, t: TypeId, name: []const u8) bool {
        return rt.fieldIndexOf(t, name) != null;
    }

    pub fn offsetOf(rt: *const Runtime, t: TypeId, name: []const u8) ?usize {
        const i = rt.fieldIndexOf(t, name) orelse return null;
        return rt.typeInfo(t).@"struct".field_attrs[i].offset;
    }

    pub fn FieldType(rt: *const Runtime, t: TypeId, name: []const u8) ?TypeId {
        const i = rt.fieldIndexOf(t, name) orelse return null;
        return rt.typeInfo(t).@"struct".field_types[i];
    }

    pub fn isA(rt: *const Runtime, t: TypeId, b: TypeId) bool {
        return t == b or rt.reg.isA(t, b);
    }

    fn fieldIndexOf(rt: *const Runtime, t: TypeId, name: []const u8) ?usize {
        const inf = rt.typeInfo(t);
        if (inf != .@"struct") return null;
        for (inf.@"struct".field_names, 0..) |n, i| if (std.mem.eql(u8, n, name)) return i;
        return null;
    }

    /// Field `name` of the struct (or object) `v`; null: no such field.
    pub fn field(rt: *const Runtime, v: Value, name: []const u8) ?Value {
        const i = rt.fieldIndexOf(v.type, name) orelse return null;
        const s = rt.typeInfo(v.type).@"struct";
        return .{ .ptr = @ptrCast(@as([*]u8, @ptrCast(v.ptr)) + s.field_attrs[i].offset), .type = s.field_types[i] };
    }

    /// As `Comptime.eachChild`, through the type table.
    pub fn eachChild(rt: *const Runtime, v: Value, ctx: anytype) ErrorOf(@TypeOf(ctx))!void {
        const r = rt.reg;
        const base: [*]u8 = @ptrCast(v.ptr);
        switch (r.get(v.type).?.type) {
            .@"struct", .class => {
                const s = rt.typeInfo(v.type).@"struct";
                for (s.field_names, s.field_types, s.field_attrs) |n, ft, a|
                    try ctx.child(.{ .field = n }, Value{ .ptr = @ptrCast(base + a.offset), .type = ft });
            },
            .@"union" => |u| if (u.reachable()) {
                const i = u.active(v.ptr);
                try ctx.child(.{ .field = u.fields[i].name }, Value{ .ptr = u.payload(v.ptr), .type = u.fields[i].type });
            },
            .optional => |o| if (o.get(v.ptr)) |p| try ctx.child(.some, Value{ .ptr = p, .type = o.child }),
            .array => |a| {
                const sz = r.get(a.child).?.size;
                for (0..a.len) |i| try ctx.child(.{ .index = i }, Value{ .ptr = @ptrCast(base + i * sz), .type = a.child });
            },
            .pointer => |p| if (p.child != .none) switch (p.size) {
                .slice => {
                    const sl: *const []u8 = @ptrCast(@alignCast(v.ptr));
                    const sz = r.get(p.child).?.size;
                    for (0..sl.len) |i| try ctx.child(.{ .index = i }, Value{ .ptr = @ptrCast(sl.ptr + i * sz), .type = p.child });
                },
                .one => {
                    const one: *const *anyopaque = @ptrCast(@alignCast(v.ptr));
                    try ctx.child(.deref, Value{ .ptr = one.*, .type = p.child });
                },
                else => {},
            },
            else => {},
        }
    }

    pub fn int(rt: *const Runtime, v: Value) i128 {
        const inf = rt.reg.get(v.type).?;
        return switch (inf.type) {
            .int => |i| readInt(v.ptr, i, inf.size),
            .@"enum" => |e| blk: {
                const tag = rt.reg.get(e.tag_type).?;
                break :blk readInt(v.ptr, tag.type.int, tag.size);
            },
            .bool => @intFromBool(@as(*const bool, @ptrCast(v.ptr)).*),
            else => 0,
        };
    }

    pub fn float(rt: *const Runtime, v: Value) f64 {
        return rt.reg.number(v.ptr, v.type) orelse 0;
    }

    pub fn boolean(_: *const Runtime, v: Value) bool {
        return @as(*const bool, @ptrCast(v.ptr)).*;
    }

    pub fn tagName(rt: *const Runtime, v: Value) ?[]const u8 {
        const e = rt.reg.get(v.type).?.type.@"enum";
        return e.nameOf(@truncate(rt.int(v)));
    }

    pub fn bytes(rt: *const Runtime, v: Value) ?[]const u8 {
        const p = switch (rt.reg.get(v.type).?.type) {
            .pointer => |p| p,
            else => return null,
        };
        if (p.size != .slice or p.child == .none) return null;
        const c = rt.reg.get(p.child).?;
        if (c.type != .int or c.size != 1) return null;
        return @as(*const []const u8, @ptrCast(@alignCast(v.ptr))).*;
    }

    pub fn refObj(_: *const Runtime, v: Value) ?model.Obj {
        return @as(*const model.RefSlot, @ptrCast(@alignCast(v.ptr))).get();
    }

    // ------------------------------------------------ between the two

    /// `v` (a pointer to a Zig value whose type is in the table, or to an
    /// `Instance`) as a run-time value.
    pub fn valueOf(rt: *const Runtime, v: anytype) ?Value {
        const T = Pointee(@TypeOf(v));
        const id = rt.reg.idOf(T) orelse return null;
        return .{ .ptr = @ptrCast(@constCast(v)), .type = id };
    }

    /// `v` as a `*T`, if its type is `T`'s in the table (or, for a
    /// class, extends it: the object's start).
    pub fn as(rt: *const Runtime, comptime T: type, v: Value) ?*T {
        const id = rt.reg.idOf(T) orelse return null;
        if (!rt.isA(v.type, id)) return null;
        return @ptrCast(@alignCast(v.ptr));
    }

    /// From run time back to compile time: calls `ctx.on(T)` with the one
    /// of `types` (a tuple of Zig types) whose table entry is `t`, and
    /// returns its result; null when none is. Inside `on`, `T` is a
    /// compile-time type again (`ct` reflects it, `@field` works).
    pub fn toComptime(rt: *const Runtime, comptime types: anytype, t: TypeId, ctx: anytype) ?ResultOf(@TypeOf(ctx)) {
        inline for (types) |T| if (rt.reg.idOf(T) == t) return ctx.on(T);
        return null;
    }
};

fn ResultOf(comptime Ctx: type) type {
    const C = switch (@typeInfo(Ctx)) {
        .pointer => |p| p.child,
        else => Ctx,
    };
    return C.Result;
}

fn readInt(p: *anyopaque, i: model.Int, size: u32) i128 {
    const src: [*]const u8 = @ptrCast(p);
    const u = std.mem.readVarInt(u128, src[0..@min(size, 16)], native_endian);
    if (i.signedness == .unsigned or i.bits == 0 or i.bits >= 128) return @bitCast(u);
    const shift: u7 = @intCast(128 - @as(u8, @intCast(i.bits)));
    return @as(i128, @bitCast(u << shift)) >> shift;
}

// ------------------------------------------------------------ tests

/// Written once, run with either reflector: a value as text.
fn dump(R: anytype, w: *std.Io.Writer, v: anytype) std.Io.Writer.Error!void {
    switch (R.kindOf(v)) {
        .void => try w.writeAll("{}"),
        .bool => try w.print("{}", .{R.boolean(v)}),
        .int => try w.print("{d}", .{R.int(v)}),
        .float => try w.print("{d}", .{R.float(v)}),
        .@"enum" => try w.print(".{s}", .{R.tagName(v) orelse "?"}),
        .ref => try w.writeAll(if (R.refObj(v) != null) "->obj" else "->null"),
        .optional => {
            var c: Dumper(@TypeOf(R)) = .{ .R = R, .w = w };
            try R.eachChild(v, &c);
            if (c.n == 0) try w.writeAll("null");
        },
        .pointer => if (R.bytes(v)) |b| try w.print("\"{s}\"", .{b}) else if (R.isSlice(v)) {
            try w.writeAll("[");
            var c: Dumper(@TypeOf(R)) = .{ .R = R, .w = w };
            try R.eachChild(v, &c);
            try w.writeAll(" ]");
        } else try w.writeAll("(ptr)"),
        .array => {
            try w.writeAll("[");
            var c: Dumper(@TypeOf(R)) = .{ .R = R, .w = w };
            try R.eachChild(v, &c);
            try w.writeAll(" ]");
        },
        .@"struct", .@"union" => {
            try w.writeAll("{");
            var c: Dumper(@TypeOf(R)) = .{ .R = R, .w = w };
            try R.eachChild(v, &c);
            try w.writeAll(" }");
        },
        else => try w.writeAll("(?)"),
    }
}

fn Dumper(comptime RT: type) type {
    return struct {
        R: RT,
        w: *std.Io.Writer,
        n: usize = 0,
        pub const Error = std.Io.Writer.Error;
        pub fn child(c: *@This(), label: Label, v: anytype) Error!void {
            c.n += 1;
            switch (label) {
                .field => |n| try c.w.print(" .{s} = ", .{n}),
                .index => try c.w.writeAll(" "),
                .some, .deref => {},
            }
            try dump(c.R, c.w, v);
        }
    };
}

/// Field names and types (by name) of a type: for either reflector.
fn describeFields(R: anytype, w: *std.Io.Writer, t: anytype) !void {
    const s = R.typeInfo(t).@"struct";
    var c: struct {
        R: @TypeOf(R),
        w: *std.Io.Writer,
        pub const Error = std.Io.Writer.Error;
    } = .{ .R = R, .w = w };
    _ = &c;
    for (s.field_names, s.field_attrs) |n, a| try w.print("{s}@{d} ", .{ n, a.offset });
    try w.print("size {d}", .{R.sizeOf(t)});
}

const Colour = enum(u8) { red, green, blue };
const Shape = union(enum) { circle: f64, square: struct { side: f32, turned: bool }, none };
const Sample = struct {
    n: i32 = -7,
    big: u64 = 1 << 40,
    x: f64 = 2.5,
    on: bool = true,
    colour: Colour = .green,
    name: []const u8 = "cell",
    maybe: ?u16 = null,
    some: ?u16 = 9,
    pair: [2]i8 = .{ 1, -1 },
    shape: Shape = .{ .square = .{ .side = 3, .turned = true } },
    list: []const Colour = &.{ .red, .blue },
};

fn render(R: anytype, v: anytype) ![]u8 {
    var buf: std.Io.Writer.Allocating = .init(std.testing.allocator);
    errdefer buf.deinit();
    try dump(R, &buf.writer, v);
    return buf.toOwnedSlice();
}

test "one dump, written once, gives the same text at compile time and at run time" {
    const al = std.testing.allocator;
    var r: Registry = .{};
    defer r.deinit(al);
    _ = try r.zigType(al, Sample);
    var rt = try Runtime.init(al, &r);
    defer rt.deinit();

    var s: Sample = .{};
    const a = try render(ct, &s);
    defer al.free(a);
    const b = try render(&rt, rt.valueOf(&s).?);
    defer al.free(b);
    try std.testing.expectEqualStrings(a, b);
    try std.testing.expectEqualStrings("{ .n = -7 .big = 1099511627776 .x = 2.5 .on = true .colour = .green .name = \"cell\" .maybe = null .some = 9 .pair = [ 1 -1 ] .shape = { .square = { .side = 3 .turned = true } } .list = [ .red .blue ] }", a);
}

test "the same type facts from both reflectors" {
    const al = std.testing.allocator;
    var r: Registry = .{};
    defer r.deinit(al);
    const id = try r.zigType(al, Sample);
    var rt = try Runtime.init(al, &r);
    defer rt.deinit();

    const c = ct.typeInfo(Sample).@"struct";
    const d = rt.typeInfo(id).@"struct";
    try std.testing.expectEqual(c.field_names.len, d.field_names.len);
    inline for (c.field_names, c.field_attrs, 0..) |n, a, i| {
        try std.testing.expectEqualStrings(n, d.field_names[i]);
        try std.testing.expectEqual(a.offset, d.field_attrs[i].offset);
        try std.testing.expectEqual(ct.sizeOf(c.field_types[i]), rt.sizeOf(d.field_types[i]));
        try std.testing.expectEqual(ct.offsetOf(Sample, n), rt.offsetOf(id, n));
    }
    try std.testing.expectEqual(ct.sizeOf(Sample), rt.sizeOf(id));
    try std.testing.expectEqual(ct.alignOf(Sample), rt.alignOf(id));
    try std.testing.expect(ct.hasField(Sample, "x") and rt.hasField(id, "x"));
    try std.testing.expect(!ct.hasField(Sample, "y") and !rt.hasField(id, "y"));
    try std.testing.expectEqual(@as(?usize, null), rt.offsetOf(id, "y"));

    // An enum's names and values; a union's fields.
    const ce = ct.typeInfo(Colour).@"enum";
    const re = rt.typeInfo(rt.FieldType(id, "colour").?).@"enum";
    for (ce.field_names, ce.field_values, re.field_names, re.field_values) |a, x, b, y| {
        try std.testing.expectEqualStrings(a, b);
        try std.testing.expectEqual(x, y);
    }
    const ru = rt.typeInfo(rt.FieldType(id, "shape").?).@"union";
    try std.testing.expectEqual(ct.typeInfo(Shape).@"union".field_names.len, ru.field_names.len);
    try std.testing.expect(ru.tag_type != null);

    // Fields by name, read and written through either.
    var s: Sample = .{};
    ct.field(&s, "x").* = 4;
    const v = rt.field(rt.valueOf(&s).?, "x").?;
    try std.testing.expectEqual(@as(f64, 4), rt.float(v));
    rt.as(f64, v).?.* = 5;
    try std.testing.expectEqual(@as(f64, 5), s.x);
}

const Base = struct {
    pub const _class = .{};
    name: []const u8 = "",
    serial: u32 = 0,
};
const Derived = struct {
    pub const _class = .{ .extends = Base };
    width: f64 = 0,
    colour: Colour = .red,
};

test "a class reflects as one struct of all its parts, at both times" {
    const al = std.testing.allocator;
    var r: Registry = .{};
    defer r.deinit(al);
    const id = try r.class(al, Derived);
    var rt = try Runtime.init(al, &r);
    defer rt.deinit();

    const c = ct.typeInfo(Derived).@"struct";
    const d = rt.typeInfo(id).@"struct";
    try std.testing.expect(c.is_class and d.is_class);
    try std.testing.expect(c.base.? == Base and d.base.? == r.idOf(Base).?);
    inline for (c.field_names, c.field_attrs, 0..) |n, a, i| {
        try std.testing.expectEqualStrings(n, d.field_names[i]);
        try std.testing.expectEqual(a.offset, d.field_attrs[i].offset);
    }
    try std.testing.expectEqual(ct.sizeOf(Derived), rt.sizeOf(id));
    try std.testing.expect(ct.isA(Derived, Base) and rt.isA(id, r.idOf(Base).?));

    var inst = model.Instance(Derived).init(.{ Base{ .name = "plate", .serial = 3 }, Derived{ .width = 12.5, .colour = .blue } });
    const a = try render(ct, &inst);
    defer al.free(a);
    const b = try render(&rt, Value.of(inst.obj(&r)));
    defer al.free(b);
    try std.testing.expectEqualStrings(a, b);
    try std.testing.expectEqualStrings("{ .name = \"plate\" .serial = 3 .width = 12.5 .colour = .blue }", a);
    try std.testing.expectEqual(@as(u32, 3), ct.field(&inst, "serial").*);
    try std.testing.expectEqual(@as(i128, 3), rt.int(rt.field(Value.of(inst.obj(&r)), "serial").?));
}

test "a class defined at run time reflects like a Zig one" {
    const al = std.testing.allocator;
    var r: Registry = .{};
    defer r.deinit(al);
    const base = try r.class(al, Base);
    const bin = try r.define(al, &.{ .name = "Bin", .kind = .{ .class = .{ .parent = .{ .id = base }, .fields = &.{
        .{ .name = "depth", .type = .of(f64) },
        .{ .name = "slots", .type = .of(u8) },
    } } } });
    var rt = try Runtime.init(al, &r);
    defer rt.deinit();

    const o = try r.create(al, bin);
    defer r.destroy(al, o);
    r.partAs(Base, o).?.serial = 42;
    rt.as(f64, rt.field(Value.of(o), "depth").?).?.* = 6;
    const text = try render(&rt, Value.of(o));
    defer al.free(text);
    try std.testing.expectEqualStrings("{ .name = \"\" .serial = 42 .depth = 6 .slots = 0 }", text);
    try std.testing.expectEqualStrings("Bin", rt.typeName(bin));
}

test "a run-time type id back to a compile-time type" {
    const al = std.testing.allocator;
    var r: Registry = .{};
    defer r.deinit(al);
    _ = try r.zigType(al, Sample);
    _ = try r.zigType(al, Colour);
    var rt = try Runtime.init(al, &r);
    defer rt.deinit();

    const Ctx = struct {
        pub const Result = usize;
        pub fn on(_: @This(), comptime T: type) usize {
            // T is a compile-time type here: this is compiled once per type.
            return switch (ct.typeInfo(T)) {
                .@"struct" => |st| st.field_names.len,
                .@"enum" => |e| e.field_names.len,
                else => 0,
            };
        }
    };
    const types = .{ Colour, Sample };
    try std.testing.expectEqual(@as(?usize, 11), rt.toComptime(types, r.idOf(Sample).?, Ctx{}));
    try std.testing.expectEqual(@as(?usize, null), rt.toComptime(.{Sample}, r.idOf(Colour).?, Ctx{}));
    var w: std.Io.Writer.Allocating = .init(al);
    defer w.deinit();
    try describeFields(ct, &w.writer, Sample);
    const a = try al.dupe(u8, w.written());
    defer al.free(a);
    w.clearRetainingCapacity();
    try describeFields(&rt, &w.writer, r.idOf(Sample).?);
    try std.testing.expectEqualStrings(a, w.written());
}
