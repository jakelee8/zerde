//! `int_text` on a variant without a payload.
const std = @import("std");
const zerde = @import("zerde");

const Bad = union(enum) {
    none: void,
    pub const serde = .{ .fields = .{ .none = .{ .int_text = true } } };
};

test "refused" {
    var out: std.Io.Writer.Discarding = .init(&.{});
    zerde.serializeWith(zerde.json, &out.writer, @as(Bad, .none), .{}, .{}) catch {};
}
