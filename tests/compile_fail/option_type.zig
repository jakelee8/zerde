//! A misspelled option of a type's `serde`.
const std = @import("std");
const zerde = @import("zerde");

const Bad = struct {
    a: u8,
    pub const serde = .{ .deny_unknown_field = true };
};

test "refused" {
    _ = zerde.parseSlice(zerde.json, Bad, std.testing.allocator, "1") catch {};
}
