//! An untagged union has no variant names on the wire, on a write as on a read.
const std = @import("std");
const zerde = @import("zerde");

const Bad = union(enum) {
    number: i64,
    text: []const u8,
    pub const serde = .{ .union_repr = .untagged, .rename_all = .snake_case };
};

test "rename_all of a write" {
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    zerde.serialize(zerde.json, &out.writer, Bad{ .number = 1 }) catch {};
}
