//! A JSON write of a byte payload with no choice of `bytes`.
const std = @import("std");
const zerde = @import("zerde");

const Bad = union(enum) { digest: [4]u8, none };

test "refused" {
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    var value: Bad = .none;
    _ = &value;
    zerde.serialize(zerde.json, &out.writer, value) catch {};
}
