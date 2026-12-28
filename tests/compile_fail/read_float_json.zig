//! The public reader of a number reads no other type.
const std = @import("std");
const zerde = @import("zerde");

test "read" {
    var deserializer = try zerde.json.sliceDeserializer(std.testing.allocator, "1", .{});
    defer deserializer.deinit(std.testing.allocator);
    _ = try deserializer.readFloat(bool);
}
