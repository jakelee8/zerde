//! A Raw default of JSON is one item too.
const std = @import("std");
const zerde = @import("zerde");

const Bad = struct {
    item: zerde.json.Raw = .{ .bytes = "1 2" },
    pub const serde = .{ .deny_unknown_fields = true };
};

test "read" {
    var output: [256]u8 = undefined;
    _ = try zerde.wire.decode(zerde.json, Bad, &output, &.{}, 0, "", .{}, .{});
}
