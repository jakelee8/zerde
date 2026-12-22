//! A length on an integer.
const std = @import("std");
const zerde = @import("zerde");

const Bad = struct {
    n: u32,
    pub const serde = .{ .fields = .{ .n = .{ .max_len = 8 } } };
};

test "refused" {
    _ = zerde.parseSlice(zerde.json, Bad, std.testing.allocator, "1") catch {};
}
