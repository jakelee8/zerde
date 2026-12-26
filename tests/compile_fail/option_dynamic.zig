//! A dynamic write to a format without options takes none.
const std = @import("std");
const zerde = @import("zerde");

test "refused" {
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    zerde.value.serializeWith(std.testing.allocator, zerde.msgpack, &out.writer, .null, .{ .bytes = .list }) catch {};
}
