//! The windowed writer writes JSON or CBOR: a step of a binary write would repeat a presence byte.
const std = @import("std");
const zerde = @import("zerde");

test "windowed write" {
    var writer = zerde.resumable.Writer(zerde.bin, []const ?u32, .{}, .{}).init();
    var window: [256]u8 = undefined;
    _ = try writer.fill(&.{1}, &window);
}
