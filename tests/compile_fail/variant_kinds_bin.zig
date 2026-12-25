//! The binary format states no kind of value.
const std = @import("std");
const zerde = @import("zerde");

const U = union(enum) {
    n: u32,
    pub const serde = .{ .union_repr = .untagged };
};

test "refused" {
    _ = comptime zerde.reflect.variantKinds(zerde.bin, U, .{});
}
