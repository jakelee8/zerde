//! A struct by position and a list both take an array.
const std = @import("std");
const zerde = @import("zerde");

const Pair = struct {
    a: u8,
    pub const serde = .{ .struct_repr = .array };
};

const Bad = union(enum) {
    pair: Pair,
    list: []const u32,
    pub const serde = .{ .union_repr = .untagged };
};

test "a read" {
    _ = try zerde.parseSlice(zerde.json, Bad, std.testing.allocator, "[1]");
}
