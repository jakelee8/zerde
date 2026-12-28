//! A resumable render writes byte strings of any length.
const std = @import("std");
const zerde = @import("zerde");

test "refused" {
    var render = zerde.resumable.Render(.{ .bytes = .uuid }).init();
    var window: [128]u8 = undefined;
    _ = render.fill("\x00", &window) catch {};
}
