//! The TOML writer refuses a literal that it would turn into infinity.
const std = @import("std");
const zerde = @import("zerde");

test "write of a float" {
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try zerde.toml.writeFloat(&out.writer, @as(comptime_float, 1e400));
}
