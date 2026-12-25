//! A literal that an `f64` cannot tell from infinity is not written as that.
const std = @import("std");
const zerde = @import("zerde");

test "typed write" {
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try zerde.serialize(zerde.msgpack, &out.writer, @as(comptime_float, 1e400));
}
