//! A non-exhaustive enum in name form is written as a number for a value without a name, so it takes integers too.
const std = @import("std");
const zerde = @import("zerde");

const Bad = union(enum) {
    count: i32,
    code: enum(u8) { a, _ },
    pub const serde = .{ .union_repr = .untagged };
};

test "overlap" {
    _ = zerde.parseSlice(zerde.json, Bad, std.testing.allocator, "1") catch {};
}
