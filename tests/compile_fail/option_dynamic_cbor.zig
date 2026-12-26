//! A dynamic write to CBOR takes `deterministic` alone.
const std = @import("std");
const zerde = @import("zerde");

test "refused" {
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    zerde.value.serializeWith(std.testing.allocator, zerde.cbor, &out.writer, .null, .{ .trusted_text = true }) catch {};
}
