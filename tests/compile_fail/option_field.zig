//! A misspelled option of a field.
const std = @import("std");
const zerde = @import("zerde");

const Bad = struct {
    name: []const u8,
    pub const serde = .{ .fields = .{ .name = .{ .max_length = 8 } } };
};

test "refused" {
    _ = zerde.parseSlice(zerde.json, Bad, std.testing.allocator, "1") catch {};
}
