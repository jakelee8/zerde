//! A slice with a sentinel, which a read does not allocate.
const std = @import("std");
const zerde = @import("zerde");

const Bad = [:0]const u8;

test "refused" {
    _ = zerde.parseSlice(zerde.json, Bad, std.testing.allocator, "1") catch {};
}
