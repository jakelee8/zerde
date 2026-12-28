//! A field option `.uuid` has to fit the field in a format that ignores `bytes` too.
const std = @import("std");
const zerde = @import("zerde");

const Bad = struct {
    id: [4]u8,
    pub const serde = .{ .fields = .{ .id = .{ .bytes = .uuid } } };
};

test "refused" {
    _ = zerde.parseSlice(zerde.cbor, Bad, std.testing.allocator, "1") catch {};
}
