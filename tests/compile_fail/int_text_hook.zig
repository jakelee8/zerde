//! `int_text` on a type that writes itself, whatever its tag type.
const std = @import("std");
const zerde = @import("zerde");

const Id = enum(u64) {
    _,
    pub const serde = .{ .enum_repr = .integer };
    pub fn zerdeEncode(self: Id, encoder: anytype) anyerror!void {
        try encoder.writeInt(@backingInt(self));
    }
};
const Bad = struct {
    v: Id,
    pub const serde = .{ .fields = .{ .v = .{ .int_text = true } } };
};

test "refused" {
    var out: std.Io.Writer.Discarding = .init(&.{});
    zerde.serializeWith(zerde.json, &out.writer, Bad{ .v = @fromBackingInt(1) }, .{}, .{}) catch {};
}
