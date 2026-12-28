//! `bytes = .uuid` of a type fits no `ByteString`, whose length is known only at run time.
const std = @import("std");
const zerde = @import("zerde");

const Bad = struct {
    id: zerde.ByteString,
    pub const serde = .{ .bytes = .uuid };
};

test "refused" {
    _ = zerde.parseSlice(zerde.json, Bad, std.testing.allocator, "1") catch {};
}
