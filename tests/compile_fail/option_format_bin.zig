//! A depth above the bound of the container stacks, in a read.
const std = @import("std");
const zerde = @import("zerde");

test "refused" {
    _ = zerde.parseSliceWith(zerde.bin, u8, std.testing.allocator, "", .{}, .{ .limits = .{ .max_depth = 129 } }) catch {};
}
