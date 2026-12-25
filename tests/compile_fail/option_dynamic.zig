//! A dynamic write to a format other than JSON takes no option.
const std = @import("std");
const zerde = @import("zerde");

test "refused" {
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    zerde.value.serializeWith(std.testing.allocator, zerde.cbor, &out.writer, .null, .{ .bytes = .list }) catch {};
}
