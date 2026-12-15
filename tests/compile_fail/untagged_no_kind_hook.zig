//! A type that decides its own wire form with hooks has no kind the typed layer can know.
const std = @import("std");
const zerde = @import("zerde");

const Hooked = struct {
    value: i64,
    pub fn zerdeDecode(allocator: std.mem.Allocator, reader: anytype) anyerror!Hooked {
        _ = allocator;
        _ = reader;
        return .{ .value = 0 };
    }
    pub fn zerdeEncode(self: Hooked, encoder: anytype) anyerror!void {
        _ = self;
        _ = encoder;
    }
};

const Bad = union(enum) {
    hooked: Hooked,
    text: []const u8,
    pub const serde = .{ .union_repr = .untagged };
};

test "no kind" {
    _ = zerde.parseSlice(zerde.json, Bad, std.testing.allocator, "\"s\"") catch {};
}
