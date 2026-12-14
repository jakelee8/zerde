//! A format with no union support refuses a union read by kind as it refuses any union.
const std = @import("std");
const zerde = @import("zerde");

const Bad = union(enum) {
    number: i64,
    text: []const u8,
    pub const serde = .{ .union_repr = .by_kind };
};

test "msgpack" {
    _ = zerde.parseSlice(zerde.msgpack, Bad, std.testing.allocator, &.{0x01}) catch {};
}
