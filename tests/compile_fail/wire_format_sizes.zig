//! A size is of a wire read, which takes CBOR or JSON.
const std = @import("std");
const zerde = @import("zerde");

test "sizes" {
    _ = comptime zerde.wire.sizes(.{ .whole = zerde.msgpack }, u32, .{}, .{});
}
