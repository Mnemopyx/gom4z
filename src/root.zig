// SPDX-License-Identifier: MIT
// Copyright (c) 2026 the Graven authors. MIT-licensed, as Zig's runtime is (Mnemopyx, 2026-12-19): see LICENSES/MIT.txt.

//! The Graven Object Model: run-time type information for Zig, opt-in,
//! single inheritance (`model.zig`).

pub const model = @import("model.zig");
pub const Registry = model.Registry;
pub const TypeId = model.TypeId;
pub const Header = model.Header;
pub const Info = model.Info;
pub const Kind = model.Kind;
pub const Field = model.Field;
pub const Ref = model.Ref;
pub const isClass = model.isClass;
pub const Instance = model.Instance;
pub const layoutOf = model.layoutOf;

test {
    _ = model;
}
