//! A type without a form on the wire.
const std = @import("std");
const zerde = @import("zerde");

const Bad = struct { f: *const fn () void };

test "refused" {
    _ = zerde.parseSlice(zerde.json, Bad, std.testing.allocator, "1") catch {};
}
