//! A tuple.
const std = @import("std");
const zerde = @import("zerde");

const Bad = struct { u8, u8 };

test "refused" {
    _ = zerde.parseSlice(zerde.json, Bad, std.testing.allocator, "1") catch {};
}
