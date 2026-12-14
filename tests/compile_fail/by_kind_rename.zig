//! A union read by kind has no variant names on the wire, so a name option has no meaning.
const std = @import("std");
const zerde = @import("zerde");

const Bad = union(enum) {
    number: i64,
    text: []const u8,
    pub const serde = .{ .union_repr = .by_kind, .fields = .{ .number = .{ .rename = "n" } } };
};

test "rename" {
    _ = zerde.parseSlice(zerde.json, Bad, std.testing.allocator, "1") catch {};
}
