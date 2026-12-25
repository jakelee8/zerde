//! A dynamic write to JSON states `bytes`.
const std = @import("std");
const zerde = @import("zerde");

test "refused" {
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    zerde.value.serializeWith(std.testing.allocator, zerde.json, &out.writer, .null, .{ .canonical = true }) catch {};
}
