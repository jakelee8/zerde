//! A packed struct is one integer and takes no option, not even one that no struct has.
const std = @import("std");
const zerde = @import("zerde");

const Bad = packed struct(u8) {
    bits: u8,
    pub const serde = .{ .bytes = .base64 };
};

test "refused" {
    _ = zerde.parseSlice(zerde.json, Bad, std.testing.allocator, "1") catch {};
}
