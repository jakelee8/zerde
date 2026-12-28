//! A `Uuid` has no one kind, so no untagged union holds it.
const std = @import("std");
const zerde = @import("zerde");

const Id = union(enum) {
    id: zerde.Uuid,
    number: u32,
    pub const serde = .{ .union_repr = .untagged };
};

test "refused" {
    _ = zerde.parseSlice(zerde.json, Id, std.testing.allocator, "1") catch {};
}
