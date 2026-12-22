//! A BSON key is a C string, so a name with a NUL byte would be written short.
const std = @import("std");
const zerde = @import("zerde");

const Renamed = struct {
    value: u8 = 0,
    pub const serde = .{ .fields = .{ .value = .{ .rename = "va\x00lue" } } };
};

test "typed write" {
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try zerde.serialize(zerde.bson, &out.writer, Renamed{});
}
