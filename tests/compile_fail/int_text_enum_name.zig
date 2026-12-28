//! `int_text` on an enum that is written as its name.
const std = @import("std");
const zerde = @import("zerde");

const Name = enum { a };
const Bad = struct {
    v: Name,
    pub const serde = .{ .fields = .{ .v = .{ .int_text = true } } };
};

test "refused" {
    var out: std.Io.Writer.Discarding = .init(&.{});
    zerde.serializeWith(zerde.json, &out.writer, Bad{ .v = .a }, .{}, .{}) catch {};
}
