//! The same in a type that is only reached, on a write.
const std = @import("std");
const zerde = @import("zerde");

const Bad = struct {
    a: u8,
    pub const serde = .{ .rename = .snake_case };
};
const Outer = struct { list: []const ?Bad };

test "refused" {
    var out: std.Io.Writer = .fixed(&.{});
    zerde.serialize(zerde.json, &out, Outer{ .list = &.{} }) catch {};
}
