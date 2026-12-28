//! The typed walk into a sink, which a caller reaches with a deserializer of its own, refuses the same roots.
const std = @import("std");
const zerde = @import("zerde");

test "read" {
    var deserializer = try zerde.bson.sliceDeserializer(std.testing.allocator, "", .{});
    _ = try zerde.typed.deserializeInto(zerde.typed.TypedSink{}, u32, std.testing.allocator, &deserializer, .{});
}
