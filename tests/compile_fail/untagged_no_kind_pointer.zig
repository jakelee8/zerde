//! A pointer to one value is not followed, so a recursive union goes through a slice or a SortedMap.
const std = @import("std");
const zerde = @import("zerde");

const Bad = union(enum) {
    boxed: *const i64,
    text: []const u8,
    pub const serde = .{ .union_repr = .untagged };
};

test "no kind" {
    _ = zerde.parseSlice(zerde.json, Bad, std.testing.allocator, "\"s\"") catch {};
}
