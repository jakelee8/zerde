//! A ZON read takes no such name.
const std = @import("std");
const zerde = @import("zerde");
const Renamed = struct {
    a: u8,
    pub const serde = .{ .fields = .{ .a = .{ .rename = "a\x00b" } } };
};

test "write" {
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try zerde.serialize(zerde.zon, &out.writer, Renamed{ .a = 1 });
}
