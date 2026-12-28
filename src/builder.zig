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
//! gear.addField(gom.makeField("teeth", u32).setDefault(12));
//! gear.addField(gom.makeField("next", b.addRef(gear.type)));
//! try b.finalize(&r);
//! const t = b.getId(gear);
//! ```
//!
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
const Registry = model.Registry;
const TypeDef = model.TypeDef;
const TypeId = model.TypeId;
const Use = TypeDef.Use;
const Field = TypeDef.Field;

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

/// Begins a field, for `Builder.Type.addField`. `of` is a Zig type, one
/// being built (`fit.type`), one the table has (its `TypeId`), or a
/// definition (`&bin`):
///
/// ```zig
/// gear.addField(makeField("teeth", u32).setDefault(12).setOldName("count"));
/// gear.addField(makeField("fit", fit.type));
/// gear.addField(makeField("bore", t).setDefault(&bytes));
/// ```
pub fn makeField(name: []const u8, of: anytype) FieldBuilder(if (@TypeOf(of) == type) of else void) {
    return .{ .info = .{ .name = name, .type = switch (@TypeOf(of)) {
        type => .of(of),
        TypeId => .{ .id = of },
        *const TypeDef => .{ .def = of },
        else => of,
    } } };
}

/// A field being put together: each step gives it back with one thing more
/// said. `T` is its Zig type, `void` if it is known by its `Use` alone.
pub fn FieldBuilder(comptime T: type) type {
    return struct {
        const Self = @This();
        pub const Value = T;
        info: Field,
        default: ?T = null,

        /// What it starts as: a `T`, or, for a type known by its `Use`, a
        /// pointer to a value of it, which must last until `finalize`.
        pub fn setDefault(f: Self, v: if (T == void) *const anyopaque else T) Self {
            var x = f;
            if (T == void) x.info.default = v else x.default = v;
            return x;
        }
        /// Its place in the struct (else after the field before it).
        pub fn setOffset(f: Self, bytes: u32) Self {
            var x = f;
            x.info.offset = bytes;
            return x;
        }
        pub fn setAlignment(f: Self, bytes: u32) Self {
            var x = f;
            x.info.alignment = bytes;
            return x;
        }
        /// Never saved: made again on reading.
        pub fn setUnsaved(f: Self) Self {
            var x = f;
            x.info.notes.unsaved = true;
            return x;
        }
        /// The name it had in older files.
        pub fn setOldName(f: Self, name: []const u8) Self {
            var x = f;
            x.info.notes.was = name;
            return x;
        }
        /// It is the ID of an object of `class`.
        pub fn setIdOf(f: Self, class: Use) Self {
            var x = f;
            x.info.notes.id_of = class;
            return x;
        }
        /// It is a place in the owner's list of `of`.
        pub fn setIndexOf(f: Self, of: Use) Self {
            var x = f;
            x.info.notes.index_of = of;
            return x;
        }

        /// The field as said so far.
        pub fn getInfo(f: *const Self) Field {
            var x = f.info;
            if (T != void) if (f.default) |*v| {
                x.default = v;
            };
            return x;
        }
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

    /// A type being put together. `type` names it in others, and in itself.
    pub const Type = struct {
        b: *Builder,
        type: Use,

        fn getDef(t: Type) TypeDef {
            return t.b.types[t.type.in];
        }

        /// The next field of a struct, a union or a class, from its own
        /// builder (`makeField`).
        pub fn addField(t: Type, field: anytype) void {
            const b = t.b;
            var f: Field = field.getInfo();
            f.name = b.copyText(f.name);
            f.notes.was = b.copyText(f.notes.was);
            if (@TypeOf(field).Value != void) if (field.default) |v| {
                f.default = b.keep(@TypeOf(field).Value, v);
            };
            var d = t.getDef();
            switch (d.kind) {
                inline .@"struct", .@"union", .class => |*k| k.fields = b.push(Field, k.fields, f),
                else => return t.refuse(f.name),
            }
            t.set(d);
        }

        /// An enum's next name. Its value is one more than the last's.
        pub fn addCase(t: Type, name: []const u8) void {
            const d = t.getDef();
            if (d.kind != .@"enum") return t.refuse(name);
            const vs = d.kind.@"enum".values;
            t.addCaseWithValue(name, if (vs.len == 0) 0 else vs[vs.len - 1] +| 1);
        }

        pub fn addCaseWithValue(t: Type, name: []const u8, v: i64) void {
            var d = t.getDef();
            switch (d.kind) {
                .@"enum" => |*e| {
                    e.names = t.b.push([]const u8, e.names, t.b.copyText(name));
                    e.values = t.b.push(i64, e.values, v);
                },
                else => return t.refuse(name),
            }
            t.set(d);
        }

        /// An enum's integer, a tagged union's enum, a packed struct's
        /// backing integer: worked out if not given.
        pub fn setTag(t: Type, of: Use) void {
            var d = t.getDef();
            switch (d.kind) {
                .@"enum" => |*e| e.tag = of,
                .@"union" => |*u| u.tag = .{ .type = of },
                .@"struct" => |*s| if (s.layout == .@"packed") {
                    s.backing = of;
                } else return t.refuse(""),
                else => return t.refuse(""),
            }
            t.set(d);
        }

        /// A class's implementation of an operation (`methods.makeMethod`).
        pub fn addMethod(t: Type, m: TypeDef.Method) void {
            var d = t.getDef();
            switch (d.kind) {
                .class => |*c| c.methods = t.b.push(TypeDef.Method, c.methods, m),
                else => return t.refuse(""),
            }
            t.set(d);
        }

        /// The namespace or class a class is named in.
        pub fn setScope(t: Type, scope: Use) void {
            var d = t.getDef();
            d.scope = scope;
            t.set(d);
        }

        /// A step this kind of type does not take.
        fn refuse(t: Type, name: []const u8) void {
            t.b.fail(error.BadDefinition, t.getDef().name, t.b.copyText(name));
        }

        fn set(t: Type, d: TypeDef) void {
            const b = t.b;
            if (@inComptime()) {
                var all = b.types[0..b.types.len].*;
                all[t.type.in] = d;
                const done = all;
                b.types = &done;
            } else if (b.types.len > 0) @constCast(b.types)[t.type.in] = d;
        }
    };

    pub fn addEnum(b: *Builder, name: []const u8) Type {
        return b.addType(.{ .name = name, .kind = .{ .@"enum" = .{ .names = &.{} } } });
    }

    pub fn addStruct(b: *Builder, name: []const u8) Type {
        return b.addType(.{ .name = name, .kind = .{ .@"struct" = .{} } });
    }

    /// Its fields are bits, the first the lowest.
    pub fn addPackedStruct(b: *Builder, name: []const u8) Type {
        return b.addType(.{ .name = name, .kind = .{ .@"struct" = .{ .layout = .@"packed" } } });
    }

    pub fn addUnion(b: *Builder, name: []const u8) Type {
        return b.addType(.{ .name = name, .kind = .{ .@"union" = .{ .fields = &.{} } } });
    }

    /// A tagged union: its tag an enum of its fields, unless given one.
    pub fn addTaggedUnion(b: *Builder, name: []const u8) Type {
        return b.addType(.{ .name = name, .kind = .{ .@"union" = .{ .fields = &.{}, .tag = .auto } } });
    }

    /// A class extending `parent` (`.none`: a root).
    pub fn addClass(b: *Builder, name: []const u8, parent: Use) Type {
        return b.addType(.{ .name = name, .kind = .{ .class = .{ .parent = parent } } });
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
    /// changed (`Type.set`), never entered.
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
    pub fn getId(b: *const Builder, t: Type) TypeId {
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
fn build(b: *Builder) struct { gear: Builder.Type, train: Builder.Type, fit: Builder.Type } {
    const fit = b.addEnum("Fit");
    fit.addCase("loose");
    fit.addCase("tight");
    const flags = b.addPackedStruct("Flags");
    flags.addField(makeField("on", bool));
    flags.addField(makeField("fit", fit.type));
    const drive = b.addTaggedUnion("Drive");
    drive.addField(makeField("by_hand", void));
    drive.addField(makeField("motor", f64));
    const names = b.addNamespace("gears");
    const gear = b.addClass("Gear", .of(Part));
    gear.setScope(names);
    gear.addField(makeField("teeth", u32).setDefault(12));
    gear.addField(makeField("flags", flags.type));
    gear.addField(makeField("drive", drive.type));
    gear.addField(makeField("next", b.addRef(gear.type)));
    const train = b.addClass("Train", gear.type);
    train.setScope(names);
    train.addField(makeField("gears", b.addSlice(b.addRef(gear.type))));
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
    c.addField(makeField("bore", t).setDefault(&five));
    c.addField(makeField("cache", u8).setOffset(8).setAlignment(8).setUnsaved().setOldName("memo"));
    try b.finalize(&r);
    const fs = r.get(r.get(b.getId(c)).?.type.class.part).?.type.@"struct".fields;
    try testing.expectEqual(@as(f32, 5), @as(*const f32, @ptrCast(@alignCast(fs[0].default.?))).*);
    try testing.expect(fs[1].offset == 8 and fs[1].alignment == 8 and fs[1].notes.unsaved);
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
        good.addField(makeField("a", u8));
        const bad = b.addStruct("Bad");
        bad.addField(makeField("good", good.type));
        bad.addField(makeField("me", bad.type));
        try testing.expectError(error.BadDefinition, b.finalize(&r));
        try testing.expectEqualStrings("Bad", b.problem.?.type);
        try testing.expectEqualStrings("me", b.problem.?.field);
    }
    {
        // A step its kind does not take: kept, and said at the end.
        var b: Builder = .init(al);
        defer b.deinit();
        const e = b.addEnum("E");
        e.addField(makeField("x", u8));
        e.addCase("a");
        try testing.expectError(error.BadDefinition, b.finalize(&r));
        try testing.expectEqualStrings("E", b.problem.?.type);
        try testing.expectEqualStrings("x", b.problem.?.field);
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
