//! An encode hook that writes bytes to JSON with no choice of `bytes` that reaches its type.
const std = @import("std");
const zerde = @import("zerde");

const Bad = struct {
    pub fn zerdeEncode(_: Bad, encoder: anytype) anyerror!void {
        try encoder.writeBytes("a");
    }
};

test "refused" {
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    zerde.serialize(zerde.json, &out.writer, Bad{}) catch {};
}
