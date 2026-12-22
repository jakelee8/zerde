//! A limit that MessagePack does not have.
const std = @import("std");
const zerde = @import("zerde");

test "refused" {
    _ = zerde.parseSliceWith(zerde.msgpack, u8, std.testing.allocator, "", .{}, .{ .max_items = 8 }) catch {};
}
