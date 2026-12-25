//! JSON has no byte string, so text and base64 bytes are both strings there and a union cannot tell them apart.
const std = @import("std");
const zerde = @import("zerde");

const Bad = union(enum) {
    text: []const u8,
    blob: zerde.ByteString,
    pub const serde = .{ .union_repr = .untagged, .bytes = .base64 };
};

test "overlap" {
    _ = zerde.parseSlice(zerde.json, Bad, std.testing.allocator, "\"s\"") catch {};
}
