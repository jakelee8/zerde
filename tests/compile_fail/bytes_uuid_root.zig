//! `bytes = .uuid` of a call fits no `ByteString` at the root.
const std = @import("std");
const zerde = @import("zerde");

test "refused" {
    _ = zerde.parseSliceWith(zerde.json, zerde.ByteString, std.testing.allocator, "1", .{ .bytes = .uuid }, .{}) catch {};
}
