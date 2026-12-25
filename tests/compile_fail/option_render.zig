//! A resumable render takes the options of a JSON write and `bytes`.
const std = @import("std");
const zerde = @import("zerde");

test "refused" {
    var render = zerde.resumable.Render(.{ .bytes = .list, .indent = 2 }).init();
    var window: [128]u8 = undefined;
    _ = render.fill("\x00", &window) catch {};
}
