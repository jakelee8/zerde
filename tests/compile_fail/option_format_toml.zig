//! A misspelled option of a slice read.
const std = @import("std");
const zerde = @import("zerde");

test "refused" {
    _ = zerde.parseSliceWith(zerde.toml, struct {}, std.testing.allocator, "", .{}, .{ .max_bytes = 8 }) catch {};
}
