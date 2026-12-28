//! A field that is read from a list alone, in a type that refuses one.
const std = @import("std");
const zerde = @import("zerde");

const Bad = struct {
    id: [4]u8,
    pub const serde = .{ .deny_byte_lists = true, .fields = .{ .id = .{ .bytes = .list } } };
};

test "refused" {
    _ = zerde.parseSlice(zerde.json, Bad, std.testing.allocator, "1") catch {};
}
