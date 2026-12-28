//! A struct that is written inline only is refused too.
const std = @import("std");
const zerde = @import("zerde");
const Named = struct { @"\xff": u8 };

test "write" {
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try zerde.serialize(zerde.toml, &out.writer, struct { l: []const []const Named }{ .l = &.{} });
}
