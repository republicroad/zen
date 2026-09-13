//! Environment re-export shim: Env and Entry now live in value.zig so
//! that function values can capture environments without circular type
//! dependencies.

const value = @import("value.zig");

pub const Env = value.Env;
pub const Entry = value.Entry;

test {
    _ = value;
}
