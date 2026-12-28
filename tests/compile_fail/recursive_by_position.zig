//! The checks of a root and of a member follow no pointer of an untagged union, which the union refuses.
const std = @import("std");
const zerde = @import("zerde");

const Expr = union(enum) {
    sum: *const Sum,
    number: i64,
    pub const serde = .{ .union_repr = .untagged };
};

const Sum = struct {
    left: Expr,
    right: Expr,
    pub const serde = .{ .struct_repr = .array };
};

test "write" {
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try zerde.serialize(zerde.toml, &out.writer, struct { e: Expr }{ .e = .{ .number = 1 } });
}
