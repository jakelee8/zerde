//! A canonical write streams and has no memory to sort a SortedMap in, which is stored in length-first order.
const std = @import("std");
const zerde = @import("zerde");

const Labels = zerde.SortedMap(u8);

test "canonical sorted map" {
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    const labels: Labels = .{ .entries = &.{} };
    zerde.json.serializeWith(&out.writer, labels, .{}, .{ .canonical = true }) catch {};
}
