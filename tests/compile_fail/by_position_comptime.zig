//! A struct by position states nothing that needs a key or an absent field.
const std = @import("std");
const zerde = @import("zerde");

const Bad = struct {
    comptime version: u8 = 1,
    pub const serde = .{ .struct_repr = .array };
};

test "a write" {
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try zerde.serialize(zerde.json, &out.writer, Bad{});
}
