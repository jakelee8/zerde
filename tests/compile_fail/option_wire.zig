//! A misspelled limit of a region size.
const std = @import("std");
const zerde = @import("zerde");

test "refused" {
    _ = zerde.wire.sizes(.{ .whole = zerde.json }, struct { a: u8 }, .{}, .{ .max_input = 8 });
}
