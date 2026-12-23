//! An option of a write that YAML does not have.
const std = @import("std");
const zerde = @import("zerde");

test "refused" {
    var out: std.Io.Writer = .fixed(&.{});
    zerde.serializeWith(zerde.yaml, &out, 1, .{}, .{ .indent = 4 }) catch {};
}
