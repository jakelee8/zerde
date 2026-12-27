//! An inline table has a writer of its own.
const std = @import("std");
const zerde = @import("zerde");
const Nothing = union(enum) {
    nothing: void,
    pub const serde = .{ .union_repr = .untagged };
};
const Doc = struct { x: Nothing };

test "write" {
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try zerde.serialize(zerde.toml, &out.writer, struct { l: []const []const Doc }{ .l = &.{} });
}
