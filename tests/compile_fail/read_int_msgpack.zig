//! The public reader of a number reads no other type.
const std = @import("std");
const zerde = @import("zerde");

test "read" {
    var deserializer = try zerde.msgpack.sliceDeserializer(std.testing.allocator, "", .{});
    defer deserializer.deinit(std.testing.allocator);
    _ = try deserializer.readInt(bool);
}
