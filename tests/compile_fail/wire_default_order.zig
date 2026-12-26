//! A sorted map default is in order.
const std = @import("std");
const zerde = @import("zerde");

const Bad = struct {
    m: zerde.SortedMap(u8) = .{ .entries = &.{ .{ .key = "b", .value = 1 }, .{ .key = "a", .value = 2 } } },
    pub const serde = .{ .deny_unknown_fields = true };
};

test "read" {
    var output: [256]u8 = undefined;
    _ = try zerde.wire.decode(zerde.cbor, Bad, &output, &.{}, 0, "", .{}, .{ .mode = zerde.cbor.Mode.strict });
}
