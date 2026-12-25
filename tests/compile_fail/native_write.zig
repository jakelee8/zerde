//! An item of one format's own is written in that format alone.
const std = @import("std");
const zerde = @import("zerde");

const Bad = struct { id: zerde.bson.ObjectId };

test "typed write" {
    var buffer: [64]u8 = undefined;
    var out = std.Io.Writer.fixed(&buffer);
    try zerde.serialize(zerde.msgpack, &out, Bad{ .id = .{ .bytes = @splat(0) } });
}
