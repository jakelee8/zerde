//! Options of a field that the type does not have.
const std = @import("std");
const zerde = @import("zerde");

const Bad = struct {
    name: []const u8,
    pub const serde = .{ .fields = .{ .nam = .{ .max_len = 8 } } };
};

test "refused" {
    _ = zerde.parseSlice(zerde.json, Bad, std.testing.allocator, "1") catch {};
}
