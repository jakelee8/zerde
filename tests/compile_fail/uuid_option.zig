//! A UUID is one value: an option of a call that names its bytes names no field of the types that are read.
const std = @import("std");
const zerde = @import("zerde");

const Event = struct { id: zerde.Uuid };

test "typed read" {
    _ = try zerde.parseSliceWith(zerde.json, Event, std.testing.allocator, "{}", .{ .fields = .{ .bytes = .{ .max_len = 1 } } }, .{});
}
