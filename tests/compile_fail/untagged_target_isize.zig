//! The same for `isize`, and for a C integer type, which is target-sized too.
const std = @import("std");
const zerde = @import("zerde");

const Bad = union(enum) {
    offset: isize,
    ratio: f64,
    pub const serde = .{ .union_repr = .untagged };
};

test "isize beside a float" {
    _ = zerde.parseSlice(zerde.json, Bad, std.testing.allocator, "1") catch {};
}
