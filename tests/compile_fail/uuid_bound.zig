//! A bound applies to no `Uuid`.
const std = @import("std");
const zerde = @import("zerde");

const Bad = struct {
    id: zerde.Uuid,
    pub const serde = .{ .fields = .{ .id = .{ .max_len = 16 } } };
};

test "refused" {
    _ = zerde.parseSlice(zerde.json, Bad, std.testing.allocator, "1") catch {};
}
