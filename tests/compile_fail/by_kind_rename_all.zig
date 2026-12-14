//! A union read by kind has no variant names on the wire, so `rename_all` has no meaning.
const std = @import("std");
const zerde = @import("zerde");

const Bad = union(enum) {
    number: i64,
    text: []const u8,
    pub const serde = .{ .union_repr = .by_kind, .rename_all = .snake_case };
};

test "rename_all" {
    _ = zerde.parseSlice(zerde.json, Bad, std.testing.allocator, "1") catch {};
}
