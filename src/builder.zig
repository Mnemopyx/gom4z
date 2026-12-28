// SPDX-License-Identifier: MIT
// Copyright (c) 2026 the Graven authors. MIT-licensed, as Zig's runtime is (Mnemopyx, 2026-12-19): see LICENSE.

//! Types put together step by step, then entered whole (Mnemopyx,
//! 2026-12-28: "Builder interface. Each type built and finalized in
//! transactional style").
//!
//! ```zig
//! var b: gom.Builder = .init(al);
//! defer b.deinit();
//! const gear = b.addClass("Gear", .of(Part));
//! gear.addField(gom.newField(u32, .{ .name = "teeth", .default = 12 }));
//! gear.addField(gom.newField(b.addRef(gear.type), .{ .name = "next" }));
//! try b.finalize(&r);
//! const t = b.getId(gear);
//! ```
//!
//! - **Every kind** has its own `add…`: enums, structs (packed or not),
//!   unions (tagged or not), classes, interfaces. A step a type does not
//!   take mostly does not compile.
//! - **Recording cannot fail.** Each step only writes down what it is given
//!   (`TypeDef`s, which name each other by their place in the builder). The
//!   first problem, memory running out among them, is kept, and `finalize`
//!   returns it; `problem` says in which type and field.
//! - **All or nothing.** The types of one builder are checked, laid out and
//!   entered together, so they may refer to each other. Refused, or never
//!   finalized, they leave the table as it was. Once entered they cannot
//!   change.
//! - **At compile time** the same steps (`var b: Builder = .{};` in a
//!   `comptime` block) end in `makeGroup()`, a constant for a `Static` table.

const std = @import("std");
const Allocator = std.mem.Allocator;
const model = @import("model.zig");
const fns = @import("fns.zig");
const Registry = model.Registry;
const TypeDef = model.TypeDef;
const TypeId = model.TypeId;
const Use = TypeDef.Use;
const Field = TypeDef.Field;
const Given = TypeDef.Implementation.Given;

/// Types built together at compile time, for a `Static` table to list.
pub const Group = struct {
    types: []const TypeDef,

    /// The type named so, to find it by: `S.id(parts.get("Gear"))`.
    pub fn get(comptime g: Group, comptime name: []const u8) *const TypeDef {
        comptime {
            for (g.types) |*d| if (std.mem.eql(u8, d.name, name)) return d;
            @compileError("no type named " ++ name ++ " in this group");
        }
    }
};

/// A field, for `Builder.Type.addField`. `of` is a Zig type, one being built
/// (`fit.type`), one the table has (its `TypeId`), or a definition (`&bin`):
///
/// ```zig
/// gear.addField(newField(u32, .{ .name = "teeth", .default = 12, .was = "count" }));
/// gear.addField(newField(fit.type, .{ .name = "fit" }));
/// gear.addField(newField(t, .{ .name = "bore", .default = &bytes }));
/// ```
pub fn newField(of: anytype, options: FieldOptions(if (@TypeOf(of) == type) of else null)) FieldInfo(if (@TypeOf(of) == type) of else null) {
    return .{ .type = useOf(of), .options = options };
}

/// What a field may be given besides its type; the notes
/// among them are named as in a Zig class's `_fields`. `T` is its Zig type,
/// null where the program knows it by its `Use`, `TypeId` or definition alone.
pub fn FieldOptions(comptime T: ?type) type {
    return struct {
        name: []const u8,
        /// What it starts as (else what its type does, or zeros, so an
        /// optional starts null): a `T`, or, with no Zig type, a pointer to a value of
        /// it, which must last until `finalize`.
        default: ?(T orelse *const anyopaque) = null,
        /// Its place in the struct (else after the field before it).
        offset: ?u32 = null,
        /// In bytes (else its type's).
        @"align": ?u32 = null,
        /// Never saved: made again on reading.
        unsaved: bool = false,
        /// It is the ID of an object of this class.
        id_of: Use = .none,
        /// It is a place in the owner's list of these.
        index_of: Use = .none,
        /// The name it had in older files.
        was: []const u8 = "",
    };
}

/// A field as `newField` gives it.
pub fn FieldInfo(comptime T: ?type) type {
    return struct {
        const Value = T;
        type: Use,
        options: FieldOptions(T),
    };
}

/// A function of an interface, for `Builder.Interface.addFn`: its
/// `name`, what it takes after the object (`param_types`) and what it gives
/// (`return_type`; nothing if left out). A type is a Zig type, or what
/// `newField` takes; given as they come, a slice of `Use`s.
///
/// ```zig
/// shape.addFn(newFn(.{ .name = "scale", .param_types = .{f64} }));
/// ```
pub fn newFn(options: anytype) FnInfo(@TypeOf(options)) {
    const O = @TypeOf(options);
    comptime for (@typeInfo(O).@"struct".field_names) |n| {
        for (.{ "name", "param_types", "return_type" }) |k| {
            if (std.mem.eql(u8, n, k)) break;
        } else @compileError("no field named '" ++ n ++ "': a function has a name, param_types and a return_type");
    };
    if (!@hasField(O, "name")) @compileError("missing struct field: name");
    var out: FnInfo(O) = .{ .name = options.name, .param_types = undefined, .return_type = .of(void) };
    if (@hasField(O, "return_type")) out.return_type = useOf(options.return_type);
    if (@TypeOf(out.param_types) == []const Use) {
        out.param_types = options.param_types;
    } else inline for (&out.param_types, 0..) |*p, i| p.* = useOf(options.param_types[i]);
    return out;
}

pub fn FnInfo(comptime O: type) type {
    const P = if (@hasField(O, "param_types")) @FieldType(O, "param_types") else @TypeOf(.{});
    const T = if (@typeInfo(P) == .pointer and @typeInfo(P).pointer.size == .one) @typeInfo(P).pointer.child else P;
    const n: ?usize = switch (@typeInfo(T)) {
        .@"struct" => |s| s.field_names.len,
        .array => |a| a.len,
        else => null,
    };
    return struct {
        name: []const u8,
        param_types: if (n) |k| [k]Use else []const Use,
        return_type: Use,
    };
}

/// The type `of` names: a Zig type, one being built, the ID of one in the
/// table, or a definition.
fn useOf(of: anytype) Use {
    return switch (@TypeOf(of)) {
        type => .of(of),
        TypeId => .{ .id = of },
        *const TypeDef => .{ .def = of },
        else => of,
    };
}

pub const Builder = struct {
    al: Allocator = undefined,
    arena: std.heap.ArenaAllocator.State = .init,
    types: []const TypeDef = &.{},
    ids: []const TypeId = &.{},
    /// The first thing wrong, and where.
    problem: ?model.Problem = null,

    /// At run time; `al` is the one the registry is given.
    pub fn init(al: Allocator) Builder {
        return .{ .al = al };
    }

    /// Lets go of what was recorded: the types too, unless `finalize`
    /// has entered them.
    pub fn deinit(b: *Builder) void {
        var arena = b.arena.promote(b.al);
        arena.deinit();
        b.* = undefined;
    }

    // -------------------------------------------------------- types begun

    /// A struct, a union or a class being put together. `type` names it in
    /// others, and in itself.
    pub const Type = struct {
        b: *Builder,
        type: Use,

        /// The next field (`newField`).
        pub fn addField(t: Type, field: anytype) void {
            const b = t.b;
            const o = field.options;
            var f: Field = .{ .name = b.copyText(o.name), .type = field.type, .notes = .{
                .unsaved = o.unsaved,
                .id_of = o.id_of,
                .index_of = o.index_of,
                .was = b.copyText(o.was),
            } };
            if (o.offset) |n| f.offset = n;
            if (o.@"align") |n| f.@"align" = n;
            if (o.default) |v| f.default_value_ptr = if (@TypeOf(field).Value) |T| b.keep(T, v) else v;
            var d = b.getDef(t.type);
            switch (d.kind) {
                inline .@"struct", .@"union", .class => |*k| k.fields = b.push(Field, k.fields, f),
                else => return b.refuse(t.type, f.name),
            }
            b.setDef(t.type, d);
        }

        /// A struct's or a union's: `.@"packed"`, its fields are bits, a
        /// struct's one after another from the lowest.
        pub fn setLayout(t: Type, layout: std.builtin.Type.ContainerLayout) void {
            var d = t.b.getDef(t.type);
            switch (d.kind) {
                inline .@"struct", .@"union" => |*k| k.layout = layout,
                else => return t.b.refuse(t.type, ""),
            }
            t.b.setDef(t.type, d);
        }

        /// A packed struct's: worked out if not given.
        pub fn setBackingInteger(t: Type, of: Use) void {
            var d = t.b.getDef(t.type);
            if (d.kind != .@"struct" or d.kind.@"struct".layout != .@"packed") return t.b.refuse(t.type, "");
            d.kind.@"struct".backing_integer = of;
            t.b.setDef(t.type, d);
        }

        /// Makes a union a tagged one, by `.auto`, an enum of its fields,
        /// or by `.{ .type = fit.type }`, one that names them all.
        pub fn setTagType(t: Type, tag: TypeDef.Union.Tag) void {
            var d = t.b.getDef(t.type);
            if (d.kind != .@"union") return t.b.refuse(t.type, "");
            d.kind.@"union".tag_type = tag;
            t.b.setDef(t.type, d);
        }

        /// A class's implementation of an operation (`methods.newMethod`).
        pub fn addMethod(t: Type, m: TypeDef.Method) void {
            var d = t.b.getDef(t.type);
            if (d.kind != .class) return t.b.refuse(t.type, "");
            d.kind.class.methods = t.b.push(TypeDef.Method, d.kind.class.methods, m);
            t.b.setDef(t.type, d);
        }

        /// Says a class has an interface, one being built or `.of(Shape)`,
        /// and how: each function by name, a Zig one taking the object (an
        /// `Obj`) first or one made at run time (`fns.Function`). One left
        /// out is the parent's, if that has the interface.
        ///
        /// ```zig
        /// square.addInterface(shape, .{ .area = getArea, .scale = scaleBy });
        /// ```
        ///
        /// (`functions` may be a slice of `Given`, their names not known to
        /// the compiler.)
        pub fn addInterface(t: Type, interface: anytype, functions: anytype) void {
            const b = t.b;
            const use: Use = if (@TypeOf(interface) == Interface) interface.type else useOf(interface);
            var given: []const Given = &.{};
            if (@TypeOf(functions) == []const Given) {
                for (functions) |f| given = b.push(Given, given, .{ .name = b.copyText(f.name), .signature = f.signature, .thunk = f.thunk, .ctx = f.ctx });
            } else inline for (@typeInfo(@TypeOf(functions)).@"struct".field_names) |n| {
                const f = @field(functions, n);
                given = b.push(Given, given, switch (@TypeOf(f)) {
                    fns.Function, *const fns.Function, *fns.Function => .{ .name = n, .signature = .{ .id = f.type }, .thunk = f.thunk, .ctx = f.ctx },
                    else => |F| .{ .name = n, .signature = .of(F), .thunk = fns.thunkOf(f) },
                });
            }
            var d = b.getDef(t.type);
            if (d.kind != .class) return b.refuse(t.type, "");
            d.kind.class.implements = b.push(TypeDef.Implementation, d.kind.class.implements, .{ .interface = use, .functions = given });
            b.setDef(t.type, d);
        }

        /// The namespace or class a class is named in.
        pub fn setScope(t: Type, scope: Use) void {
            t.b.setScopeOf(t.type, scope);
        }
    };

    /// An interface being put together: what a class may say it does.
    pub const Interface = struct {
        b: *Builder,
        type: Use,

        /// The next function (`newFn`).
        pub fn addFn(t: Interface, function: anytype) void {
            const b = t.b;
            var ps: []const Use = &.{};
            for (function.param_types) |p| ps = b.push(Use, ps, p);
            var d = b.getDef(t.type);
            if (d.kind != .interface) return; // out of memory (`none`)
            d.kind.interface = b.push(TypeDef.Function, d.kind.interface, .{ .name = b.copyText(function.name), .param_types = ps, .return_type = function.return_type });
            b.setDef(t.type, d);
        }

        /// The namespace or class it is named in.
        pub fn setScope(t: Interface, scope: Use) void {
            t.b.setScopeOf(t.type, scope);
        }
    };

    /// An enum being put together.
    pub const Enum = struct {
        b: *Builder,
        type: Use,

        pub const EnumField = struct {
            name: []const u8,
            /// Else one more than the last's, from 0.
            value: ?i64 = null,
        };

        pub fn addField(t: Enum, field: EnumField) void {
            const b = t.b;
            var d = b.getDef(t.type);
            if (d.kind != .@"enum") return; // out of memory (`none`)
            const e = &d.kind.@"enum";
            const v = field.value orelse if (e.field_values.len == 0) 0 else e.field_values[e.field_values.len - 1] +| 1;
            e.field_names = b.push([]const u8, e.field_names, b.copyText(field.name));
            e.field_values = b.push(i64, e.field_values, v);
            b.setDef(t.type, d);
        }

        /// Its integer: the smallest that holds its values if not given.
        pub fn setTagType(t: Enum, of: Use) void {
            var d = t.b.getDef(t.type);
            if (d.kind != .@"enum") return;
            d.kind.@"enum".tag_type = of;
            t.b.setDef(t.type, d);
        }
    };

    fn getDef(b: *const Builder, t: Use) TypeDef {
        return b.types[t.in];
    }

    fn setDef(b: *Builder, t: Use, d: TypeDef) void {
        if (@inComptime()) {
            var all = b.types[0..b.types.len].*;
            all[t.in] = d;
            const done = all;
            b.types = &done;
        } else if (b.types.ptr != &none) @constCast(b.types)[t.in] = d;
    }

    fn setScopeOf(b: *Builder, t: Use, scope: Use) void {
        var d = b.getDef(t);
        d.scope = scope;
        b.setDef(t, d);
    }

    /// A step this kind of type does not take.
    fn refuse(b: *Builder, t: Use, name: []const u8) void {
        b.fail(error.BadDefinition, b.getDef(t).name, b.copyText(name));
    }

    pub fn addEnum(b: *Builder, name: []const u8) Enum {
        return .{ .b = b, .type = b.addType(.{ .name = name, .kind = .{ .@"enum" = .{ .field_names = &.{} } } }).type };
    }

    pub fn addStruct(b: *Builder, name: []const u8) Type {
        return b.addType(.{ .name = name, .kind = .{ .@"struct" = .{} } });
    }

    /// Untagged, unless `setTagType` says otherwise.
    pub fn addUnion(b: *Builder, name: []const u8) Type {
        return b.addType(.{ .name = name, .kind = .{ .@"union" = .{ .fields = &.{} } } });
    }

    /// A class extending `parent` (`.none`: a root).
    pub fn addClass(b: *Builder, name: []const u8, parent: Use) Type {
        return b.addType(.{ .name = name, .kind = .{ .class = .{ .parent = parent } } });
    }

    pub fn addInterface(b: *Builder, name: []const u8) Interface {
        return .{ .b = b, .type = b.addType(.{ .name = name, .kind = .{ .interface = &.{} } }).type };
    }

    /// Any type, begun from a definition of it. (What it refers to must
    /// last until `finalize`.)
    pub fn addType(b: *Builder, d: TypeDef) Type {
        std.debug.assert(b.ids.len == 0); // finalized: its types cannot change
        var own = d;
        own.name = b.copyText(d.name);
        const n = b.types.len;
        b.types = b.push(TypeDef, b.types, own);
        // (Out of memory: some other type stands in; `finalize` refuses.)
        if (b.types.len == n and n == 0) b.types = &none;
        return .{ .b = b, .type = .{ .in = @intCast(@min(n, b.types.len - 1)) } };
    }
    /// What steps are written on when there is no memory for a type: never
    /// changed (`setDef`), never entered.
    var none = [_]TypeDef{.{ .kind = .void }};

    // ------------------------------------------- what is made of one type

    pub fn addNamespace(b: *Builder, name: []const u8) Use {
        return b.addType(.{ .name = name, .kind = .namespace }).type;
    }
    /// A reference to an object of class `of`.
    pub fn addRef(b: *Builder, of: Use) Use {
        return b.addType(.{ .kind = .{ .ref = of } }).type;
    }
    pub fn addSlice(b: *Builder, of: Use) Use {
        return b.addType(.{ .kind = .{ .pointer = .{ .child = of, .size = .slice } } }).type;
    }
    pub fn addPointer(b: *Builder, of: Use) Use {
        return b.addType(.{ .kind = .{ .pointer = .{ .child = of } } }).type;
    }
    pub fn addOptional(b: *Builder, of: Use) Use {
        return b.addType(.{ .kind = .{ .optional = .{ .child = of } } }).type;
    }
    pub fn addArray(b: *Builder, of: Use, len: u32) Use {
        return b.addType(.{ .kind = .{ .array = .{ .child = of, .len = len } } }).type;
    }

    // ------------------------------------------------------------- the end

    /// Checks every type begun, lays it out and enters it in `r`: all of
    /// them, or, with an error, none.
    pub fn finalize(b: *Builder, r: *Registry) model.Error!void {
        std.debug.assert(b.ids.len == 0);
        if (b.problem) |p| return p.err;
        var arena = b.arena.promote(b.al);
        const ids = arena.allocator().alloc(TypeId, b.types.len);
        b.arena = arena.state;
        const out = ids catch {
            b.fail(error.OutOfMemory, "", "");
            return error.OutOfMemory;
        };
        var at: model.Problem = .{};
        r.defineGroup(b.al, b.types, out, &at) catch |e| {
            at.err = e;
            b.problem = at;
            return e;
        };
        b.ids = out;
    }

    /// The ID of a type `finalize` has entered.
    pub fn getId(b: *const Builder, t: anytype) TypeId {
        return b.ids[t.type.in];
    }

    /// At compile time, the end: the types, for a `Static` table to list.
    pub fn makeGroup(comptime b: Builder) Group {
        comptime {
            if (b.problem) |p| @compileError(p.formatText());
            return .{ .types = b.types };
        }
    }

    // ------------------------------------------------------------ recording

    fn fail(b: *Builder, e: model.Error, in_type: []const u8, in_field: []const u8) void {
        if (b.problem == null) b.problem = .{ .err = e, .type = in_type, .field = in_field };
    }

    fn alloc(b: *Builder, comptime T: type, n: usize) ?[]T {
        var arena = b.arena.promote(b.al);
        defer b.arena = arena.state;
        return arena.allocator().alloc(T, n) catch {
            b.fail(error.OutOfMemory, "", "");
            return null;
        };
    }

    fn copyText(b: *Builder, s: []const u8) []const u8 {
        if (@inComptime() or s.len == 0) return s;
        const to = b.alloc(u8, s.len) orelse return "";
        @memcpy(to, s);
        return to;
    }

    fn keep(b: *Builder, comptime T: type, v: T) ?*const anyopaque {
        if (@inComptime()) {
            const x = v;
            return &x;
        }
        const to = b.alloc(T, 1) orelse return null;
        to[0] = v;
        return &to[0];
    }

    /// `list` and `x`. At run time it has room up to the next power of two.
    fn push(b: *Builder, comptime T: type, list: []const T, x: T) []const T {
        if (@inComptime()) return list ++ &[_]T{x};
        const n = list.len;
        if (n > 0 and !std.math.isPowerOfTwo(n)) {
            const at: [*]T = @constCast(list.ptr);
            at[n] = x;
            return at[0 .. n + 1];
        }
        const to = b.alloc(T, @max(1, 2 * n)) orelse return list;
        @memcpy(to[0..n], list);
        to[n] = x;
        return to[0 .. n + 1];
    }
};

// ----------------------------------------------------------------- tests

const testing = std.testing;

const Part = struct {
    pub const _class = .{};
    mass: f64 = 0,
};

/// The same steps at compile time and at run time.
fn build(b: *Builder) struct { gear: Builder.Type, train: Builder.Type, fit: Builder.Enum } {
    const fit = b.addEnum("Fit");
    fit.addField(.{ .name = "loose" });
    fit.addField(.{ .name = "tight" });
    const flags = b.addStruct("Flags");
    flags.setLayout(.@"packed");
    flags.addField(newField(bool, .{ .name = "on" }));
    flags.addField(newField(fit.type, .{ .name = "fit" }));
    const drive = b.addUnion("Drive");
    drive.setTagType(.auto);
    drive.addField(newField(void, .{ .name = "by_hand" }));
    drive.addField(newField(f64, .{ .name = "motor" }));
    const names = b.addNamespace("gears");
    const gear = b.addClass("Gear", .of(Part));
    gear.setScope(names);
    gear.addField(newField(u32, .{ .name = "teeth", .default = 12 }));
    gear.addField(newField(flags.type, .{ .name = "flags" }));
    gear.addField(newField(drive.type, .{ .name = "drive" }));
    gear.addField(newField(b.addRef(gear.type), .{ .name = "next" }));
    const train = b.addClass("Train", gear.type);
    train.setScope(names);
    train.addField(newField(b.addSlice(b.addRef(gear.type)), .{ .name = "gears" }));
    return .{ .gear = gear, .train = train, .fit = fit };
}

test "types built step by step, entered together" {
    const al = testing.allocator;
    var r: Registry = .{};
    defer r.deinit(al);
    var b: Builder = .init(al);
    const made = build(&b);
    try testing.expectEqual(@as(usize, 0), r.count());
    try b.finalize(&r);
    const gear = b.getId(made.gear);
    const train = b.getId(made.train);
    b.deinit(); // The table has its own of everything.
    var buf: [64]u8 = undefined;
    try testing.expectEqualStrings("gears.Gear", r.qualifiedName(gear, &buf));
    try testing.expect(r.isA(train, gear) and r.isA(gear, r.idOf(Part).?));
    const o = try r.create(al, train);
    defer r.destroy(al, o);
    const teeth = r.fieldOf(o, "teeth").?;
    try testing.expectEqual(@as(f64, 12), r.number(teeth.ptr, teeth.type).?);
    try testing.expectEqual(@as(usize, 0), r.checkLayouts());
}

test "a field of a type known by its ID, and all a field can say" {
    const al = testing.allocator;
    var r: Registry = .{};
    defer r.deinit(al);
    const t = try r.zigType(al, f32);
    var b: Builder = .init(al);
    defer b.deinit();
    const c = b.addClass("Bored", .none);
    const five: f32 = 5;
    c.addField(newField(t, .{ .name = "bore", .default = &five }));
    c.addField(newField(u8, .{ .name = "cache", .offset = 8, .@"align" = 8, .unsaved = true, .was = "memo" }));
    try b.finalize(&r);
    const fs = r.get(r.get(b.getId(c)).?.type.class.part).?.type.@"struct".fields;
    try testing.expectEqual(@as(f32, 5), @as(*const f32, @ptrCast(@alignCast(fs[0].default_value_ptr.?))).*);
    try testing.expect(fs[1].offset == 8 and fs[1].@"align" == 8 and fs[1].notes.unsaved);
    try testing.expectEqualStrings("memo", fs[1].notes.was);
}

test "the same steps at compile time make a constant" {
    const al = testing.allocator;
    const parts = comptime blk: {
        var b: Builder = .{};
        _ = build(&b);
        break :blk b.makeGroup();
    };
    const S = model.Static(.{ Part, parts });
    var fixed = S.registry();
    defer fixed.deinit(al);
    var r: Registry = .{};
    defer r.deinit(al);
    var b: Builder = .init(al);
    defer b.deinit();
    const made = build(&b);
    try b.finalize(&r);
    try model.expectSame(&fixed, S.id(parts.get("Train")), &r, b.getId(made.train));
    try model.expectSame(&fixed, S.id(parts.get("Fit")), &r, b.getId(made.fit));
    const o = try fixed.create(al, S.id(parts.get("Gear")));
    defer fixed.destroy(al, o);
    const teeth = fixed.fieldOf(o, "teeth").?;
    try testing.expectEqual(@as(f64, 12), fixed.number(teeth.ptr, teeth.type).?);
}

test "a refused builder says where, and leaves nothing" {
    const al = testing.allocator;
    var r: Registry = .{};
    defer r.deinit(al);
    {
        var b: Builder = .init(al);
        defer b.deinit();
        const good = b.addStruct("Good");
        good.addField(newField(u8, .{ .name = "a" }));
        const bad = b.addStruct("Bad");
        bad.addField(newField(good.type, .{ .name = "good" }));
        bad.addField(newField(bad.type, .{ .name = "me" }));
        try testing.expectError(error.BadDefinition, b.finalize(&r));
        try testing.expectEqualStrings("Bad", b.problem.?.type);
        try testing.expectEqualStrings("me", b.problem.?.field);
    }
    {
        // A step its kind does not take: kept, and said at the end.
        var b: Builder = .init(al);
        defer b.deinit();
        const e = b.addNamespace("E");
        b.addStruct("S").setTagType(.auto);
        (Builder.Type{ .b = &b, .type = e }).addField(newField(u8, .{ .name = "x" }));
        try testing.expectError(error.BadDefinition, b.finalize(&r));
        // The first.
        try testing.expectEqualStrings("S", b.problem.?.type);
    }
    try testing.expectEqual(@as(usize, 0), r.count());
}

test "out of memory at any step: finalize says so, and the table is as it was" {
    try testing.checkAllAllocationFailures(testing.allocator, struct {
        fn run(al: Allocator) !void {
            var r: Registry = .{};
            defer r.deinit(al);
            var b: Builder = .init(al);
            defer b.deinit();
            const made = build(&b);
            b.finalize(&r) catch |e| {
                try testing.expectEqual(@as(usize, 0), r.count());
                try testing.expect(r.lookup(.none, "gears") == null and r.idOf(Part) == null);
                return e;
            };
            try testing.expect(r.get(b.getId(made.gear)).?.type == .class);
        }
    }.run, .{});
}
