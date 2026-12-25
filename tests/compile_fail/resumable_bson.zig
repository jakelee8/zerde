//! The windowed writer writes JSON or CBOR: BSON writes its whole document at the end.
const std = @import("std");
const zerde = @import("zerde");

const Doc = struct { a: ?u32, b: struct { c: f64 } };

test "windowed write" {
    var writer = zerde.resumable.Writer(zerde.bson, Doc, .{}, .{}).init();
    var window: [256]u8 = undefined;
    _ = try writer.fill(.{ .a = 1, .b = .{ .c = 2 } }, &window);
}
