//! An option of a type that its kind does not have.
const std = @import("std");
const zerde = @import("zerde");

const Bad = struct {
    a: u8,
    pub const serde = .{ .enum_repr = .integer };
};

test "refused" {
    _ = zerde.parseSlice(zerde.json, Bad, std.testing.allocator, "1") catch {};
}
