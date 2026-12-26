//! A write walks a type with a decode hook alone as usual, so the options of the structs inside it are checked.
const std = @import("std");
const zerde = @import("zerde");

const Inner = struct {
    name: []const u8,
    pub const serde = .{ .rename_al = .camelCase };
};

const Bad = struct {
    inner: Inner,
    pub fn zerdeDecode(_: std.mem.Allocator, reader: anytype) !Bad {
        _ = reader;
        return error.UnexpectedType;
    }
};

test "refused" {
    var buffer: [64]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buffer);
    try zerde.serialize(zerde.json, &writer, Bad{ .inner = .{ .name = "a" } });
}
