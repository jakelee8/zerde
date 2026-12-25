//! Bytes under `list` are an array to an untagged union, which a list variant takes too.
const std = @import("std");
const zerde = @import("zerde");

const Bad = union(enum) {
    list: []const u32,
    digest: [4]u8,
    pub const serde = .{ .union_repr = .untagged, .bytes = .list };
};

test "refused" {
    _ = zerde.parseSlice(zerde.json, Bad, std.testing.allocator, "1") catch {};
}
