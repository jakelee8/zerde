//! The form of a struct is a property of its type.
const std = @import("std");
const zerde = @import("zerde");

const Bad = struct { a: u8 };

test "a write" {
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try zerde.serializeWith(zerde.json, &out.writer, Bad{ .a = 1 }, .{ .struct_repr = .array }, .{});
}
