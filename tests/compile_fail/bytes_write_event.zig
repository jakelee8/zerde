//! An event can be bytes, so a JSON value writer that takes events states `bytes`.
const std = @import("std");
const zerde = @import("zerde");

test "refused" {
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    var writer = zerde.json.valueWriter(std.testing.allocator, &out.writer, .{});
    writer.writeEvent(.null) catch {};
}
