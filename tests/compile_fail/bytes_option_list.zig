//! The `bytes` of the items of a list goes in `.elem`.
const std = @import("std");
const zerde = @import("zerde");

const Bad = struct {
    digests: []const [4]u8,
    pub const serde = .{ .fields = .{ .digests = .{ .bytes = .list } } };
};

test "refused" {
    _ = zerde.parseSlice(zerde.cbor, Bad, std.testing.allocator, "1") catch {};
}
