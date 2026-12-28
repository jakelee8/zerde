//! The name of a variant with a payload is a key.
const std = @import("std");
const zerde = @import("zerde");

const Choice = union(enum) {
    a: u8,
    pub const serde = .{ .fields = .{ .a = .{ .rename = "a\x00b" } } };
};

test "read" {
    _ = try zerde.parseSlice(zerde.bson, struct { c: Choice }, std.testing.allocator, "");
}
