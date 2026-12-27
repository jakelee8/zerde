//! No document is a list.
const std = @import("std");
const zerde = @import("zerde");

test "read" {
    _ = try zerde.parseSlice(zerde.bson, []const u32, std.testing.allocator, "");
}
