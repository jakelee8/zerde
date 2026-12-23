//! A misspelled limit of a pull reader.
const std = @import("std");
const zerde = @import("zerde");

test "refused" {
    _ = zerde.json.pullReader(std.testing.allocator, "", .{ .depth = 8 }) catch {};
}
