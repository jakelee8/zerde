//! A value writer has no schema that says that its bytes are 16.
const std = @import("std");
const zerde = @import("zerde");

test "refused" {
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    var writer = zerde.json.valueWriter(std.testing.allocator, &out.writer, .{ .bytes = .uuid });
    writer.writeBytes("0123456789abcdef") catch {};
}
