//! A misspelled option of a value writer, which has one more than a write.
const std = @import("std");
const zerde = @import("zerde");

test "refused" {
    var out: std.Io.Writer = .fixed(&.{});
    var first = zerde.cbor.valueWriter(std.testing.allocator, &out, .{ .max_container_bytes = 8 });
    first.deinit();
    _ = zerde.cbor.valueWriter(std.testing.allocator, &out, .{ .determinstic = true });
}
