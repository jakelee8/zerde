//! MessagePack writes an enum as its number, so an untagged union cannot have an enum and an integer there.
const std = @import("std");
const zerde = @import("zerde");

const Bad = union(enum) {
    color: enum { red, green },
    int: i64,
    pub const serde = .{ .union_repr = .untagged };
};

test "typed read" {
    _ = try zerde.parseSlice(zerde.msgpack, Bad, std.testing.allocator, "\x01");
}
