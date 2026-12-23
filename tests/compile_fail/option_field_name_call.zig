//! Options of a field that no type of the call has.
const std = @import("std");
const zerde = @import("zerde");

const Bad = struct { name: []const u8 };

test "refused" {
    _ = zerde.parseSliceWith(zerde.json, Bad, std.testing.allocator, "1", .{ .fields = .{ .nam = .{ .max_len = 8 } } }, .{}) catch {};
}
