//! A `Uuid` is no table, which the root of a TOML document is.
const std = @import("std");
const zerde = @import("zerde");

test "refused" {
    _ = zerde.parseSlice(zerde.toml, zerde.Uuid, std.testing.allocator, "1") catch {};
}
