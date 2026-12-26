//! An option of a field named after what a sorted map holds, which is no field: `entries`.
const std = @import("std");
const zerde = @import("zerde");

const Bad = struct { labels: zerde.SortedMap([]const u8) };

test "refused" {
    _ = zerde.parseSliceWith(zerde.json, Bad, std.testing.allocator, "1", .{ .fields = .{ .entries = .{ .max_len = 8 } } }, .{}) catch {};
}
