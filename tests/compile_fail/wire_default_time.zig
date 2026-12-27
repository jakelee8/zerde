//! A time default is in range.
const std = @import("std");
const zerde = @import("zerde");

const Bad = struct {
    at: zerde.Timestamp = .{ .nanoseconds = std.math.maxInt(i96) },
    pub const serde = .{ .deny_unknown_fields = true };
};

test "read" {
    var output: [256]u8 = undefined;
    _ = try zerde.wire.decode(zerde.cbor, Bad, &output, &.{}, 0, "", .{}, .{ .mode = zerde.cbor.Mode.strict });
}
