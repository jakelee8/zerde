//! An option of a struct's members on a union.
const std = @import("std");
const zerde = @import("zerde");

const Bad = union(enum) {
    a: u8,
    pub const serde = .{ .deny_unknown_fields = true };
};

test "refused" {
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    zerde.serialize(zerde.json, &out.writer, Bad{ .a = 1 }) catch {};
}
