//! A misspelled option below a type whose only hook is for the other direction, so a read walks its fields.
const std = @import("std");
const zerde = @import("zerde");

const Child = struct {
    name: []const u8,
    pub const serde = .{ .fields = .{ .name = .{ .max_length = 8 } } };
};

const Bad = struct {
    child: Child,
    pub fn zerdeEncode(self: Bad, encoder: anytype) anyerror!void {
        try encoder.writeText(self.child.name);
    }
};

test "refused" {
    _ = zerde.parseSlice(zerde.json, Bad, std.testing.allocator, "1") catch {};
}
