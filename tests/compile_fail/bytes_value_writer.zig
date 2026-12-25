//! A JSON value writer that writes bytes and states no `bytes`.
const std = @import("std");
const zerde = @import("zerde");

test "refused" {
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    var writer = zerde.json.valueWriter(std.testing.allocator, &out.writer, .{});
    writer.writeBytes("a") catch {};
}
