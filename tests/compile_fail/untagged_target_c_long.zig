//! A C integer type is target-sized, so it is refused beside a float variant as `usize` is.
const std = @import("std");
const zerde = @import("zerde");

const Bad = union(enum) {
    count: c_long,
    ratio: f64,
    pub const serde = .{ .union_repr = .untagged };
};

test "c_long beside a float" {
    _ = zerde.parseSlice(zerde.json, Bad, std.testing.allocator, "1") catch {};
}
