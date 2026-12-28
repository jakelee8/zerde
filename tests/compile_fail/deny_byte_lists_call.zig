//! A call that states both that bytes are lists and that no list is bytes.
const std = @import("std");
const zerde = @import("zerde");

test "refused" {
    _ = zerde.parseSliceWith(zerde.json, [4]u8, std.testing.allocator, "1", .{ .bytes = .list, .deny_byte_lists = true }, .{}) catch {};
}
