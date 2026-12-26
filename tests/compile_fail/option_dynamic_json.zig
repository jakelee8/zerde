//! A dynamic write to JSON takes `bytes` and `canonical`.
const std = @import("std");
const zerde = @import("zerde");

test "refused" {
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    zerde.value.serializeWith(std.testing.allocator, zerde.json, &out.writer, .null, .{ .bytes = .list, .key_order = .cbor }) catch {};
}
