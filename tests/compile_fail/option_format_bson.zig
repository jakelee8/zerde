//! A misspelled option in an aliased read.
const std = @import("std");
const zerde = @import("zerde");

test "refused" {
    _ = zerde.parseSliceAliasedWith(zerde.bson, struct {}, std.testing.allocator, "", .{}, .{ .trust_text = true }) catch {};
}
