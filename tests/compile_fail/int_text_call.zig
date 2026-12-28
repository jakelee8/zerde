//! The `int_text` of a call's field that holds no integer.
const std = @import("std");
const zerde = @import("zerde");

const Bad = struct { v: []const u8 };

test "refused" {
    var out: std.Io.Writer.Discarding = .init(&.{});
    zerde.serializeWith(zerde.json, &out.writer, Bad{ .v = "" }, .{ .fields = .{ .v = .{ .int_text = true } } }, .{}) catch {};
}
