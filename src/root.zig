// SPDX-License-Identifier: MIT
// Copyright (c) 2026 the Graven authors. MIT-licensed, as Zig's runtime is (Mnemopyx, 2026-12-19): see LICENSE.

//! The Graven Object Model: run-time type information for Zig, opt-in,
//! single inheritance (`model.zig`).

pub const model = @import("model.zig");
pub const Registry = model.Registry;
pub const TypeId = model.TypeId;
pub const Obj = model.Obj;
pub const RefSlot = model.RefSlot;
pub const Info = model.Info;
pub const Type = model.Type;
pub const Field = model.Field;
pub const Ref = model.Ref;
pub const JsonRefs = model.JsonRefs;
pub const isClass = model.isClass;
pub const Instance = model.Instance;
pub const Static = model.Static;
pub const StaticWith = model.StaticWith;
/// A type's definition: what puts one together, for a constant table or a
/// registry (`Registry.define`).
pub const TypeDef = model.TypeDef;
pub const Problem = model.Problem;
/// Types put together step by step, then entered all or none.
pub const builder = @import("builder.zig");
pub const Builder = builder.Builder;
pub const newField = builder.newField;
pub const newFn = builder.newFn;
pub const FieldOptions = builder.FieldOptions;
/// Object-tree serialization through the field tables.
pub const serial = @import("serial.zig");
/// Objects copied whole, as a file written and read would give them.
pub const copy = @import("copy.zig");
pub const Copier = copy.Copier;
/// The identity layer: stable IDs beside the objects.
pub const identity = @import("identity.zig");
pub const Id = identity.Id;
pub const Identity = identity.Identity;
/// The reverse index: what uses this object.
pub const uses = @import("uses.zig");
pub const Uses = uses.Uses;
/// The transaction layer: the propagation boundary, the only place
/// structure changes.
pub const txn = @import("txn.zig");
pub const Txns = txn.Txns;
/// The reactive layer: $state, derived values, steps, push-pull.
pub const react = @import("react.zig");
/// Its definitions, one set for a program, and what it keeps of one
/// document's objects.
pub const React = react.React;
pub const Context = react.Context;
/// Where the reactive layer's threads come from: taken and released.
pub const Queue = @import("queue.zig").Queue;

pub const threads = @import("threads.zig");
pub const Threads = threads.Threads;
/// What the reactive layer records of its work, chosen in the program's root
/// file (`pub const gom4z_options`).
pub const measure = @import("measure.zig");
pub const Options = measure.Options;
/// Signals from one scope to another: links, and the filters that say when.
pub const links = @import("links.zig");
pub const Segment = model.Segment;
pub const layoutOf = model.layoutOf;
/// Layout rules (sizes and alignments as Zig lays types out), checked
/// against `@sizeOf` / `@alignOf` / `@offsetOf`.
pub const layout = @import("layout.zig");
/// The type table as bytes that scripts read in place.
pub const typeinfo = @import("typeinfo.zig");
/// Units: unit types, interfaces over dimension exponents, quantities.
pub const units = @import("units.zig");
/// Points, directions and transformation matrices, in 2D and 3D.
pub const transform = @import("transform.zig");
pub const Point2 = transform.Point2;
pub const Point3 = transform.Point3;
pub const Direction2 = transform.Direction2;
pub const Direction3 = transform.Direction3;
pub const Transform2 = transform.Transform2;
pub const Transform3 = transform.Transform3;
pub const Layout = layout.Layout;

test {
    _ = model;
    _ = layout;
    _ = serial;
    _ = serial.binary;
    _ = serial.kept;
    _ = copy;
    _ = identity;
    _ = uses;
    _ = txn;
    _ = react;
    _ = threads;
    _ = links;
    _ = units;
    _ = transform;
    _ = fns;
    _ = reflect;
    _ = methods;
    _ = builder;
    _ = typeinfo;
}
/// Functions exposed to run-time callers: reflected at compile time,
/// called through generated thunks.
pub const fns = @import("fns.zig");
pub const Functions = fns.Functions;
pub const Fn = fns.Fn;
pub const Dyn = fns.Dyn;
pub const Signature = model.Signature;
/// Run-time reflection shaped like compile-time reflection.
pub const reflect = @import("reflect.zig");
/// Methods with inheritance: operations listed on a base class,
/// implemented by same-named methods, dispatched by class.
pub const methods = @import("methods.zig");
