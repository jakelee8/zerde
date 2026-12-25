//! A resumable render writes the byte strings of the stored item, so it states `bytes`.
const std = @import("std");
const zerde = @import("zerde");

test "refused" {
    var render = zerde.resumable.Render(.{}).init();
    var window: [128]u8 = undefined;
    _ = render.fill("\x00", &window) catch {};
}
