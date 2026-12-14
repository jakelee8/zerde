//! Two variants that take an integer: the kind of a value cannot say which one reads it.
const std = @import("std");
const zerde = @import("zerde");

const Bad = union(enum) {
    small: i32,
    large: i64,
    pub const serde = .{ .union_repr = .untagged };
};

test "overlap" {
    _ = zerde.parseSlice(zerde.json, Bad, std.testing.allocator, "1") catch {};
}
