//! `wire.Hooked` places the defaults that a typed read fills.
const std = @import("std");
const zerde = @import("zerde");

const Bad = struct {
    a: u8,
    t: []const u8 = "\xff",
};

test "read" {
    var buffer: [256]u8 = undefined;
    var fixed = std.heap.FixedBufferAllocator.init(&buffer);
    _ = try zerde.cbor.parseSlice(zerde.wire.Hooked(Bad), fixed.allocator(), "\xa0");
}
