//! `int_text` on a type that reads itself, whatever it is backed by.
const std = @import("std");
const zerde = @import("zerde");

const Id = packed struct(u64) {
    n: u64,
    pub fn zerdeDecode(allocator: std.mem.Allocator, reader: anytype) anyerror!Id {
        return .{ .n = try reader.readTyped(u64, allocator, .{}) };
    }
};
const Bad = struct {
    v: Id,
    pub const serde = .{ .fields = .{ .v = .{ .int_text = true } } };
};

test "refused" {
    _ = zerde.parseSliceWith(zerde.json, Bad, std.testing.allocator, "{}", .{}, .{}) catch {};
}
