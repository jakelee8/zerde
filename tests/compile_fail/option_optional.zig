//! An optional policy of a field that is not optional.
const std = @import("std");
const zerde = @import("zerde");

const Bad = struct {
    name: []const u8,
    pub const serde = .{ .fields = .{ .name = .{ .optional = .absent } } };
};

test "refused" {
    _ = zerde.parseSlice(zerde.json, Bad, std.testing.allocator, "1") catch {};
}
