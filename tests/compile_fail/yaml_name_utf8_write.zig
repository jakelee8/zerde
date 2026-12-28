//! A name from an identifier can be any bytes.
const std = @import("std");
const zerde = @import("zerde");
const Named = struct { @"\xff": u8 };

test "write" {
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try zerde.serialize(zerde.yaml, &out.writer, Named{ .@"\xff" = 1 });
}
