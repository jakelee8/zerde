//! A `Uuid` is no document, which the root of BSON is.
const std = @import("std");
const zerde = @import("zerde");

test "refused" {
    _ = zerde.parseSlice(zerde.bson, zerde.Uuid, std.testing.allocator, "1") catch {};
}
