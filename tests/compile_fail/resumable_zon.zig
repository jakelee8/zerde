//! The windowed writer writes JSON or CBOR, and says so to a format whose serializer holds its writer elsewhere.
const std = @import("std");
const zerde = @import("zerde");

test "windowed write" {
    var writer = zerde.resumable.Writer(zerde.zon, u32, .{}, .{}).init();
    var window: [256]u8 = undefined;
    _ = try writer.fill(1, &window);
}
