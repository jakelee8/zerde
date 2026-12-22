//! A read option in a write.
const std = @import("std");
const zerde = @import("zerde");

test "refused" {
    var out: std.Io.Writer = .fixed(&.{});
    zerde.serializeWith(zerde.json, &out, 1, .{}, .{ .max_depth = 8 }) catch {};
}
