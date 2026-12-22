//! A limit that the binary format does not have.
const std = @import("std");
const zerde = @import("zerde");

test "refused" {
    _ = zerde.parseSliceWith(zerde.bin, u8, std.testing.allocator, "", .{}, .{ .max_depth = 8 }) catch {};
}
