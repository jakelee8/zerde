//! A dynamic value can hold bytes, so its write to JSON takes options.
const std = @import("std");
const zerde = @import("zerde");

test "refused" {
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    zerde.value.serialize(zerde.json, &out.writer, .null) catch {};
}
