//! A slice with an alignment of its own.
const std = @import("std");
const zerde = @import("zerde");

const Bad = []align(64) const u32;

test "refused" {
    _ = zerde.parseSlice(zerde.json, Bad, std.testing.allocator, "1") catch {};
}
