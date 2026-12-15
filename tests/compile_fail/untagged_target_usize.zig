//! An integer variant read through `usize` beside a float variant: the range of `usize` depends on the target, so would the
//! variant that a number such as 2^40 goes to.
const std = @import("std");
const zerde = @import("zerde");

const Bad = union(enum) {
    count: usize,
    ratio: f64,
    pub const serde = .{ .union_repr = .untagged };
};

test "usize beside a float" {
    _ = zerde.parseSlice(zerde.json, Bad, std.testing.allocator, "1") catch {};
}
