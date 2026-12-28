//! A list of numbers is written by a path of its own.
const std = @import("std");
const zerde = @import("zerde");

test "write" {
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try zerde.serialize(zerde.msgpack, &out.writer, struct { x: []const f128 }{ .x = &.{0} });
}
