//! An enum read as its number goes by the range of its tag type, which is `usize` here: refused beside a float variant.
const std = @import("std");
const zerde = @import("zerde");

const Level = enum(usize) {
    low = 1,
    pub const serde = .{ .enum_repr = .integer };
};

const Bad = union(enum) {
    level: Level,
    ratio: f64,
    pub const serde = .{ .union_repr = .untagged };
};

test "an enum of usize beside a float" {
    _ = zerde.parseSlice(zerde.json, Bad, std.testing.allocator, "1") catch {};
}
