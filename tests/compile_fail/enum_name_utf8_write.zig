//! An enum is written by its name.
const std = @import("std");
const zerde = @import("zerde");

const Kind = enum { @"\xff" };

test "write" {
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try zerde.serialize(zerde.yaml, &out.writer, struct { k: Kind }{ .k = .@"\xff" });
}
