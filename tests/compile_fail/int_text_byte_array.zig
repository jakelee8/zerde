//! `int_text` on a byte array, whose items `bytes = .list` writes.
const std = @import("std");
const zerde = @import("zerde");

const Bad = struct {
    v: [4]u8,
    pub const serde = .{ .fields = .{ .v = .{ .int_text = true } } };
};

test "refused" {
    _ = zerde.parseSliceWith(zerde.json, Bad, std.testing.allocator, "{}", .{}, .{}) catch {};
}
