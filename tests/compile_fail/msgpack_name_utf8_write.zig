//! A declared name is written as it is, so it must be UTF-8.
const std = @import("std");
const zerde = @import("zerde");

const Named = struct {
    @"\xff": u8 = 0,
};

test "typed write" {
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try zerde.serialize(zerde.msgpack, &out.writer, Named{});
}
