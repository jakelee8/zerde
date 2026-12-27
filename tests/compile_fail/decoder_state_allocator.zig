//! A decoder can move between two calls, so its state holds no address that was made for one.
const std = @import("std");
const zerde = @import("zerde");

const Sink = struct {
    pub fn Of(comptime _: type) type {
        return struct { held: [1]union { one: std.mem.Allocator } };
    }
};

test "state" {
    _ = zerde.resumable.Reading(Sink, u8, .{}, .{ .mode = zerde.cbor.Mode.strict }, .copied);
}
