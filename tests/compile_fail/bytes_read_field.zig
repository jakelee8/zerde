//! A JSON read of a byte field with no choice of `bytes`.
const std = @import("std");
const zerde = @import("zerde");
const Bad = struct { digest: [4]u8 };

test "refused" {
    _ = zerde.parseSlice(zerde.json, Bad, std.testing.allocator, "1") catch {};
}
