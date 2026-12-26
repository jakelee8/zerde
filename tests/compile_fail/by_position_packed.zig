//! A packed struct is one integer and has no members to put in an array.
const std = @import("std");
const zerde = @import("zerde");

const Bad = packed struct(u8) {
    a: u8,
    pub const serde = .{ .struct_repr = .array };
};

test "a read" {
    _ = zerde.parseSlice(zerde.json, Bad, std.testing.allocator, "1") catch {};
}
