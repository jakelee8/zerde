//! `int_text` on a text.
const std = @import("std");
const zerde = @import("zerde");

const Bad = struct {
    v: []const u8,
    pub const serde = .{ .fields = .{ .v = .{ .int_text = true } } };
};

test "refused" {
    _ = zerde.parseSliceWith(zerde.json, Bad, std.testing.allocator, "{}", .{}, .{}) catch {};
}
