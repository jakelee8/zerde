//! A time is one value: an option of a call that names its integer names no field of the types that are read.
const std = @import("std");
const zerde = @import("zerde");

const Event = struct { at: zerde.Timestamp };

test "typed read" {
    _ = try zerde.parseSliceWith(zerde.json, Event, std.testing.allocator, "{}", .{ .fields = .{ .nanoseconds = .{ .max = 1 } } }, .{});
}
