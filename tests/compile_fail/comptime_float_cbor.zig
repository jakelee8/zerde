//! The public writer of a float refuses a literal that it would turn into infinity.
const std = @import("std");
const zerde = @import("zerde");

test "write of a float" {
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try zerde.cbor.writeFloat(&out.writer, @as(comptime_float, 1e400));
}
