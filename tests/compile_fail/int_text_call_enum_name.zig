//! `int_text` on an enum that the call puts in name form.
const std = @import("std");
const zerde = @import("zerde");

const Name = enum {
    a,
    pub const serde = .{ .enum_repr = .integer };
};
const Bad = struct {
    v: Name,
    pub const serde = .{ .fields = .{ .v = .{ .int_text = true } } };
};

test "refused" {
    _ = zerde.parseSliceWith(zerde.json, Bad, std.testing.allocator, "{}", .{ .enum_repr = .name }, .{}) catch {};
}
