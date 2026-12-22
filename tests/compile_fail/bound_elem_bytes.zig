//! Element bounds on a byte string.
const std = @import("std");
const zerde = @import("zerde");

const Bad = struct {
    name: zerde.ByteString,
    pub const serde = .{ .fields = .{ .name = .{ .elem = .{ .max = 8 } } } };
};

test "refused" {
    _ = zerde.parseSlice(zerde.json, Bad, std.testing.allocator, "1") catch {};
}
