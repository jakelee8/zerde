//! A misspelled limit.
const std = @import("std");
const zerde = @import("zerde");

test "refused" {
    _ = zerde.parseSliceWith(zerde.cbor, u8, std.testing.allocator, "", .{}, .{ .limits = .{ .max_item = 8 } }) catch {};
}
