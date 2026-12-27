//! A serializer that the caller made takes the same roots as a call.
const std = @import("std");
const zerde = @import("zerde");

test "write" {
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    var serializer = zerde.bson.serializer(&out.writer, .{});
    defer serializer.deinit();
    try zerde.typed.serializeInto(&serializer, @as([]const u8, "a"), .{}, zerde.bson, .{});
}
