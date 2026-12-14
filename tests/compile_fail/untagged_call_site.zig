//! `union_repr` belongs to a union type: a call could not choose it for every union it reaches.
const std = @import("std");
const zerde = @import("zerde");

const Plain = union(enum) { number: i64, text: []const u8 };

test "call site" {
    _ = zerde.parseSliceWith(zerde.json, Plain, std.testing.allocator, "{\"number\":1}", .{ .union_repr = .untagged }, .{}) catch {};
}
