//! `int_text` on a struct.
const std = @import("std");
const zerde = @import("zerde");

const Bad = struct {
    v: struct { a: u8 },
    pub const serde = .{ .fields = .{ .v = .{ .int_text = true } } };
};

test "refused" {
    _ = zerde.parseSliceWith(zerde.json, Bad, std.testing.allocator, "{}", .{}, .{}) catch {};
}
