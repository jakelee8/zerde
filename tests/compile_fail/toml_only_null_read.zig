//! No document holds the field, which has no default.
const std = @import("std");
const zerde = @import("zerde");

const Nothing = union(enum) {
    nothing: void,
    pub const serde = .{ .union_repr = .untagged };
};
const Doc = struct { x: Nothing };

test "read" {
    _ = try zerde.parseSlice(zerde.toml, Doc, std.testing.allocator, "");
}
