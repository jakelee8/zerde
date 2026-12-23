//! A misspelled option of a format.
const std = @import("std");
const zerde = @import("zerde");

const Bad = u8;

test "refused" {
    _ = zerde.parseSliceWith(zerde.zon, Bad, std.testing.allocator, "1", .{}, .{ .max_input = 8 }) catch {};
}
