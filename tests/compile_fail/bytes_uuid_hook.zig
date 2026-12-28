//! An encode hook writes bytes of any length.
const std = @import("std");
const zerde = @import("zerde");

const Bad = struct {
    pub fn zerdeEncode(_: Bad, encoder: anytype) anyerror!void {
        try encoder.writeBytes("0123456789abcdef");
    }
};

test "refused" {
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    zerde.serializeWith(zerde.json, &out.writer, Bad{}, .{ .bytes = .uuid }, .{}) catch {};
}
