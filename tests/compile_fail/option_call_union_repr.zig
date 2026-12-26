//! `union_repr` is a property of a type, also in a call that reaches no union.
const std = @import("std");
const zerde = @import("zerde");

test "refused" {
    _ = zerde.parseSliceWith(zerde.json, u8, std.testing.allocator, "1", .{ .union_repr = .untagged }, .{}) catch {};
}
