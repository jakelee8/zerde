//! A union read by kind has no variant keys on the wire, so an integer `key` has no meaning.
const std = @import("std");
const zerde = @import("zerde");

const Bad = union(enum) {
    number: i64,
    text: []const u8,
    pub const serde = .{ .union_repr = .by_kind, .fields = .{ .text = .{ .key = 2 } } };
};

test "key" {
    _ = zerde.parseSlice(zerde.cbor, Bad, std.testing.allocator, &.{0x01}) catch {};
}
