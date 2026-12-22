//! A misspelled option of a call.
const std = @import("std");
const zerde = @import("zerde");

const Bad = struct { a: u8 };

test "refused" {
    _ = zerde.parseSliceWith(zerde.json, Bad, std.testing.allocator, "1", .{ .omit_nulls = true }, .{}) catch {};
}
