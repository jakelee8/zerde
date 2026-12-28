//! A variant with `int_text` takes a string, so a variant of text cannot stand beside it.
const std = @import("std");
const zerde = @import("zerde");

const Bad = union(enum) {
    id: u64,
    text: []const u8,
    pub const serde = .{ .union_repr = .untagged, .fields = .{ .id = .{ .int_text = true } } };
};

test "refused" {
    _ = zerde.parseSliceWith(zerde.json, Bad, std.testing.allocator, "1", .{}, .{}) catch {};
}
