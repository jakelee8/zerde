//! The same from a call.
const std = @import("std");
const zerde = @import("zerde");

const Bad = struct { name: []const u8 };

test "refused" {
    _ = zerde.parseSliceWith(zerde.json, Bad, std.testing.allocator, "1", .{ .fields = .{ .name = .{ .optional = .absent } } }, .{}) catch {};
}
