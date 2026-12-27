//! A deterministic write has a float writer of its own.
const std = @import("std");
const zerde = @import("zerde");

test "write" {
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try zerde.serializeWith(zerde.cbor, &out.writer, struct { x: f80 }{ .x = 0 }, .{}, .{ .mode = zerde.cbor.Mode.deterministic });
}
