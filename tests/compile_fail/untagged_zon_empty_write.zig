//! ZON writes an empty list and a struct without written fields as `.{}`, so a union cannot have both.
const std = @import("std");
const zerde = @import("zerde");

const Bad = union(enum) {
    list: []const u16,
    point: struct { x: i32 = 0 },
    pub const serde = .{ .union_repr = .untagged };
};

test "typed write" {
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try zerde.serialize(zerde.zon, &out.writer, @as(Bad, .{ .list = &.{} }));
}
