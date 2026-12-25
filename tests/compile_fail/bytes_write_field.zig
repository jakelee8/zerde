//! A JSON write of a byte field with no choice of `bytes`.
const std = @import("std");
const zerde = @import("zerde");
const Bad = struct { digest: [4]u8 };

test "refused" {
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    zerde.serialize(zerde.json, &out.writer, Bad{ .digest = @splat(0) }) catch {};
}
