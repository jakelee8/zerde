//! An untagged union in JSON whose bytes variant has no choice of `bytes`, so it has no kind.
const std = @import("std");
const zerde = @import("zerde");

const Bad = union(enum) {
    digest: [4]u8,
    number: u32,
    pub const serde = .{ .union_repr = .untagged };
};

test "refused" {
    _ = zerde.parseSlice(zerde.json, Bad, std.testing.allocator, "1") catch {};
}
