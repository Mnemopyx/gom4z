//! Typed objects with single inheritance (`model.zig`).

pub const model = @import("model.zig");
pub const Types = model.Types;
pub const TypeId = model.TypeId;
pub const Header = model.Header;

test {
    _ = model;
}
