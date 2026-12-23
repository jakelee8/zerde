//! An option that an element does not have.
const std = @import("std");
const zerde = @import("zerde");

const Bad = struct {
    names: []const []const u8,
    pub const serde = .{ .fields = .{ .names = .{ .elem = .{ .rename = "x" } } } };
};

test "refused" {
    _ = zerde.parseSlice(zerde.json, Bad, std.testing.allocator, "1") catch {};
}
