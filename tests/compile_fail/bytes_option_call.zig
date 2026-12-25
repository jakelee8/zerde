//! The `bytes` of a call's field that holds none.
const std = @import("std");
const zerde = @import("zerde");

const Bad = struct { id: u32 };

test "refused" {
    _ = zerde.parseSliceWith(zerde.cbor, Bad, std.testing.allocator, "1", .{ .fields = .{ .id = .{ .bytes = .list } } }, .{}) catch {};
}
