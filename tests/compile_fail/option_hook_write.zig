//! A misspelled option below a type whose only hook is for the other direction, so a write walks its fields.
const std = @import("std");
const zerde = @import("zerde");

const Child = struct {
    name: []const u8,
    pub const serde = .{ .fields = .{ .name = .{ .max_length = 8 } } };
};

const Bad = struct {
    child: Child,
    pub fn zerdeDecode(_: std.mem.Allocator, _: anytype) anyerror!Bad {
        return error.Unused;
    }
};

test "refused" {
    var out: std.Io.Writer.Discarding = .init(&.{});
    zerde.serialize(zerde.json, &out.writer, Bad{ .child = .{ .name = "" } }) catch {};
}
