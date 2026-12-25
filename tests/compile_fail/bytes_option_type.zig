//! The `bytes` of a field that holds none.
const std = @import("std");
const zerde = @import("zerde");

const Bad = struct {
    id: u32,
    pub const serde = .{ .fields = .{ .id = .{ .bytes = .list } } };
};

test "refused" {
    _ = zerde.parseSlice(zerde.cbor, Bad, std.testing.allocator, "1") catch {};
}
