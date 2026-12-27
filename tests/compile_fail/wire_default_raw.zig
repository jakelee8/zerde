//! A wire read places a default, so an empty Raw, which is no item, is refused where the read is compiled.
const std = @import("std");
const zerde = @import("zerde");

const Bad = struct {
    item: zerde.cbor.Raw = .{ .bytes = "" },
    pub const serde = .{ .deny_unknown_fields = true };
};

test "read" {
    var output: [256]u8 = undefined;
    _ = try zerde.wire.decode(zerde.cbor, Bad, &output, &.{}, 0, "", .{}, .{ .mode = zerde.cbor.Mode.strict });
}
