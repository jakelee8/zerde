//! A struct by position states nothing that needs a key or an absent field.
const std = @import("std");
const zerde = @import("zerde");

const Bad = struct {
    a: u8,
    pub const serde = .{ .struct_repr = .array, .fields = .{ .a = .{ .key = 1 } } };
};

test "a read" {
    _ = try zerde.parseSlice(zerde.cbor, Bad, std.testing.allocator, "");
}
