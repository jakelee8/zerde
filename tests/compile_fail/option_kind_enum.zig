//! A representation of structs on an enum.
const std = @import("std");
const zerde = @import("zerde");

const Bad = enum {
    a,
    pub const serde = .{ .struct_repr = .array };
};

test "refused" {
    _ = zerde.parseSlice(zerde.json, Bad, std.testing.allocator, "1") catch {};
}
