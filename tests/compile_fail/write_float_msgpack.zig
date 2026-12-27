//! The public writer of a float takes no other type.
const std = @import("std");
const zerde = @import("zerde");

test "write" {
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try zerde.msgpack.writeFloat(&out.writer, @as(u32, 1));
}
