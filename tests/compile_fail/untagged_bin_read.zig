//! The binary format states no kind of value, so it cannot read an untagged union.
const std = @import("std");
const zerde = @import("zerde");

const Bad = union(enum) {
    int: u8,
    text: []const u8,
    pub const serde = .{ .union_repr = .untagged };
};

test "typed read" {
    _ = try zerde.parseSlice(zerde.bin, Bad, std.testing.allocator, "\x00");
}
