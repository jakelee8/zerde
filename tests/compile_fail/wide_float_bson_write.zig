//! An `f80` would lose digits.
const std = @import("std");
const zerde = @import("zerde");

test "write" {
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try zerde.serialize(zerde.bson, &out.writer, struct { x: f80 }{ .x = 0 });
}
