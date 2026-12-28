//! `int_text` of a list, which goes in its `.elem`.
const std = @import("std");
const zerde = @import("zerde");

const Bad = struct {
    v: []const u64,
    pub const serde = .{ .fields = .{ .v = .{ .int_text = true } } };
};

test "refused" {
    _ = zerde.parseSliceWith(zerde.json, Bad, std.testing.allocator, "{}", .{}, .{}) catch {};
}
