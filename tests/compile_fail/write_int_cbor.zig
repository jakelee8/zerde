//! The public writer of an integer takes no other type.
const std = @import("std");
const zerde = @import("zerde");

test "write" {
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try zerde.cbor.writeInt(&out.writer, true);
}
