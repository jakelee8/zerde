//! `extras` names a field of one type, so a call cannot give it.
const std = @import("std");
const zerde = @import("zerde");

const Bad = struct { a: u8, rest: ?zerde.json.Raw = null };

test "refused" {
    _ = zerde.parseSliceWith(zerde.json, Bad, std.testing.allocator, "1", .{ .extras = "rest" }, .{}) catch {};
}
