//! The bounds that `reflect.fields` gives are no options of a field: below them an `elem` would be lost.
const std = @import("std");
const zerde = @import("zerde");

const Limit = struct {
    name: []const u8,
    pub const serde = .{ .fields = .{ .name = .{ .max_len = 2 } } };
};

const Bad = struct {
    names: []const []const u8,
    pub const serde = .{ .fields = .{ .names = .{ .elem = zerde.reflect.fields(Limit, .{})[0].bounds } } };
};

test "read" {
    zerde.free(std.testing.allocator, try zerde.parseSlice(zerde.json, Bad, std.testing.allocator, "{}"));
}
