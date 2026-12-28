//! The limits of a rebuild are those of a wire read, which takes CBOR or JSON.
const std = @import("std");
const zerde = @import("zerde");

test "Limited" {
    var arena = std.heap.FixedBufferAllocator.init(&.{});
    _ = try zerde.wire.fromWire(u32, zerde.wire.Limited(zerde.bson, .{}, .{}), arena.allocator(), .{ .base = 0, .regions = &.{} }, 0);
}
