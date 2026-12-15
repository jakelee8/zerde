//! A Raw item may be of any kind, so it takes none in particular.
const std = @import("std");
const zerde = @import("zerde");

const Bad = union(enum) {
    raw: zerde.json.Raw,
    number: i64,
    pub const serde = .{ .union_repr = .untagged };
};

test "no kind" {
    _ = zerde.parseSlice(zerde.json, Bad, std.testing.allocator, "1") catch {};
}
