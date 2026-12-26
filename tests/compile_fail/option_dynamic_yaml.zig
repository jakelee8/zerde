//! A dynamic write to YAML takes the options of a YAML write alone.
const std = @import("std");
const zerde = @import("zerde");

test "refused" {
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    zerde.value.serializeWith(std.testing.allocator, zerde.yaml, &out.writer, .null, .{ .indent = 4 }) catch {};
}
