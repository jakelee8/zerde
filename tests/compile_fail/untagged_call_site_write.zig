//! `union_repr` belongs to a union type, on a write as on a read.
const std = @import("std");
const zerde = @import("zerde");

const Plain = union(enum) { number: i64, text: []const u8 };

test "call site" {
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    zerde.serializeWith(zerde.json, &out.writer, Plain{ .number = 1 }, .{ .union_repr = .untagged }, .{}) catch {};
}
