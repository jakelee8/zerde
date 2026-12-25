//! A JSON read of bytes that no type holds, with no choice of `bytes`.
const std = @import("std");
const zerde = @import("zerde");

test "refused" {
    _ = zerde.parseSlice(zerde.json, []const zerde.ByteString, std.testing.allocator, "1") catch {};
}
