//! A variant without a payload is written by its name.
const std = @import("std");
const zerde = @import("zerde");

const Choice = union(enum) { @"\xff", b: u8 };

test "write" {
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try zerde.serialize(zerde.toml, &out.writer, struct { c: Choice }{ .c = .{ .b = 1 } });
}
