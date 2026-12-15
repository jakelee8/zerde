//! A variant that holds an untagged union takes that union's kinds, so a text variant beside it overlaps.
const std = @import("std");
const zerde = @import("zerde");

const Inner = union(enum) {
    number: i64,
    text: []const u8,
    pub const serde = .{ .union_repr = .untagged };
};

const Bad = union(enum) {
    inner: Inner,
    more_text: []const u8,
    pub const serde = .{ .union_repr = .untagged };
};

test "overlap" {
    _ = zerde.parseSlice(zerde.json, Bad, std.testing.allocator, "1") catch {};
}
