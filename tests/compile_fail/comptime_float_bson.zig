//! The BSON writer refuses a literal that it would turn into infinity.
const std = @import("std");
const zerde = @import("zerde");

test "write of a float" {
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    const Doc = struct { x: comptime_float };
    try zerde.serialize(zerde.bson, &out.writer, Doc{ .x = 1e400 });
}
