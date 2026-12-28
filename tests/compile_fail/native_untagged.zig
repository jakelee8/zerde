//! An item of one format's own has no kind, so an untagged union cannot go by it.
const std = @import("std");
const zerde = @import("zerde");

const Id = union(enum) {
    oid: zerde.bson.ObjectId,
    number: u8,

    pub const serde = .{ .union_repr = .untagged };
};

test "typed read" {
    _ = try zerde.parseSlice(zerde.bson, struct { id: Id }, std.testing.allocator, "\x05\x00\x00\x00\x00");
}
