//! `int_text` in the `.elem` of a byte array.
const std = @import("std");
const zerde = @import("zerde");

const Bad = struct {
    v: [4]u8,
    pub const serde = .{ .fields = .{ .v = .{ .elem = .{ .int_text = true } } } };
};

test "refused" {
    _ = zerde.parseSliceWith(zerde.json, Bad, std.testing.allocator, "{}", .{}, .{}) catch {};
}
