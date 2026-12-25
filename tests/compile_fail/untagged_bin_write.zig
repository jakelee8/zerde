//! The binary format states no kind of value, so it cannot read an untagged union and does not write one.
const std = @import("std");
const zerde = @import("zerde");

const Bad = union(enum) {
    int: u8,
    text: []const u8,
    pub const serde = .{ .union_repr = .untagged };
};

test "typed write" {
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try zerde.serialize(zerde.bin, &out.writer, @as(Bad, .{ .int = 1 }));
}
