//! An array of no structs is always an empty array of tables.
const std = @import("std");
const zerde = @import("zerde");
const Item = struct { a: u8 };
const Doc = struct { x: [0]Item };

test "write" {
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try zerde.serialize(zerde.toml, &out.writer, Doc{ .x = .{} });
}
