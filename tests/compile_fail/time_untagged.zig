//! A time is a text in some formats and an item of its own in others, so an untagged union cannot go by its kind.
const std = @import("std");
const zerde = @import("zerde");

const When = union(enum) {
    at: zerde.Timestamp,
    number: u8,

    pub const serde = .{ .union_repr = .untagged };
};

test "typed read" {
    _ = try zerde.json.parseSlice(When, std.testing.allocator, "1");
}
