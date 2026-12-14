//! An optional payload would take null a second time: a variant without payload takes null.
const std = @import("std");
const zerde = @import("zerde");

const Bad = union(enum) {
    maybe: ?i64,
    text: []const u8,
    pub const serde = .{ .union_repr = .untagged };
};

test "no kind" {
    _ = zerde.parseSlice(zerde.json, Bad, std.testing.allocator, "\"s\"") catch {};
}
