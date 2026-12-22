//! A comptime field, in a format that reads fields by name.
const std = @import("std");
const zerde = @import("zerde");

const Bad = struct { comptime version: u8 = 1, a: u8 };

test "refused" {
    _ = zerde.parseSlice(zerde.json, Bad, std.testing.allocator, "1") catch {};
}
