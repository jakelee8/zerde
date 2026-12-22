//! A list with a capacity, which would come from the input.
const std = @import("std");
const zerde = @import("zerde");

const Bad = std.ArrayList(u32);

test "refused" {
    _ = zerde.parseSlice(zerde.json, Bad, std.testing.allocator, "1") catch {};
}
