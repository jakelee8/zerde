//! An optional of a union that takes null: Some(null variant) would be written as null and read back as none.
const std = @import("std");
const zerde = @import("zerde");

const Scalar = union(enum) {
    none: void,
    number: i64,
    pub const serde = .{ .union_repr = .untagged };
};

test "optional" {
    _ = zerde.parseSlice(zerde.json, ?Scalar, std.testing.allocator, "null") catch {};
}
