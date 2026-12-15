//! An optional of a union that takes null cannot be written either: its null and the variant's would be one.
const std = @import("std");
const zerde = @import("zerde");

const Scalar = union(enum) {
    none: void,
    number: i64,
    pub const serde = .{ .union_repr = .untagged };
};

test "optional" {
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    const value: ?Scalar = null;
    zerde.serialize(zerde.json, &out.writer, value) catch {};
}
