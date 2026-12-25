//! An `elem` below the bytes of a field.
const std = @import("std");
const zerde = @import("zerde");

const Bad = struct {
    digests: []const [4]u8,
    pub const serde = .{ .fields = .{ .digests = .{ .elem = .{ .elem = .{ .bytes = .list } } } } };
};

test "refused" {
    _ = zerde.parseSlice(zerde.cbor, Bad, std.testing.allocator, "1") catch {};
}
