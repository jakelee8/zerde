//! A misspelled limit of a resumable read.
const std = @import("std");
const zerde = @import("zerde");

test "refused" {
    _ = zerde.resumable.Decoder(u8, .{}, .{ .mode = zerde.cbor.Mode.strict, .max_strings = 8 }).init(.{}, std.testing.allocator);
}
