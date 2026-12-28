//! A `Value` holds bytes of any length.
const std = @import("std");
const zerde = @import("zerde");

test "refused" {
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    zerde.value.serializeWith(std.testing.allocator, zerde.json, &out.writer, .null, .{ .bytes = .uuid }) catch {};
}
