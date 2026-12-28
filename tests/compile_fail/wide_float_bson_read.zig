//! No write puts out an `f128`, so no read takes one.
const std = @import("std");
const zerde = @import("zerde");

test "read" {
    _ = try zerde.parseSlice(zerde.bson, struct { x: f128 }, std.testing.allocator, "");
}
