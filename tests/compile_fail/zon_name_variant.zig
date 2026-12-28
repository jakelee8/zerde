//! A variant without a payload is an enum literal.
const std = @import("std");
const zerde = @import("zerde");

const Choice = union(enum) {
    a,
    b: u8,
    pub const serde = .{ .fields = .{ .a = .{ .rename = "a\x00b" } } };
};

test "write" {
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try zerde.serialize(zerde.zon, &out.writer, struct { c: Choice }{ .c = .a });
}
