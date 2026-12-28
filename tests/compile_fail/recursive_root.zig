//! The check of a root follows no pointer of an untagged union, which the union refuses.
const std = @import("std");
const zerde = @import("zerde");

const Chain = union(enum) {
    next: *const Chain,
    end: u8,
    pub const serde = .{ .union_repr = .untagged };
};

test "write" {
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try zerde.serialize(zerde.toml, &out.writer, Chain{ .end = 1 });
}
