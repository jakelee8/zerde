//! ZON's `.{}` is an empty list and an empty struct, so a union cannot have both.
const std = @import("std");
const zerde = @import("zerde");

const Bad = union(enum) {
    list: []const u16,
    point: struct { x: i32 = 0 },
    pub const serde = .{ .union_repr = .untagged };
};

test "typed read" {
    _ = try zerde.parseSlice(zerde.zon, Bad, std.testing.allocator, ".{}");
}
