//! No text spells the name.
const std = @import("std");
const zerde = @import("zerde");

const Renamed = struct {
    a: u8,
    pub const serde = .{ .fields = .{ .a = .{ .rename = "" } } };
};

test "read" {
    _ = try zerde.parseSlice(zerde.zon, Renamed, std.testing.allocator, ".{}");
}
