//! `bytes = .uuid` of a call reaches the items of a list that it does not fit.
const std = @import("std");
const zerde = @import("zerde");

const Bad = struct { digests: []const [4]u8 };

test "refused" {
    _ = zerde.parseSliceWith(zerde.json, Bad, std.testing.allocator, "1", .{ .bytes = .uuid }, .{}) catch {};
}
