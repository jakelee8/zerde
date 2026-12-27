//! A default opens at most 128 containers.
const std = @import("std");
const zerde = @import("zerde");

const Node = struct {
    kids: []const @This(),
    pub const serde = .{ .deny_unknown_fields = true };
};

fn chain() Node {
    var node: Node = .{ .kids = &.{} };
    for (0..64) |_| {
        const held = node;
        node = .{ .kids = &.{held} };
    }
    return node;
}

const Bad = struct {
    root: Node = chain(),
    pub const serde = .{ .deny_unknown_fields = true };
};

test "read" {
    var output: [256]u8 = undefined;
    _ = try zerde.wire.decode(zerde.cbor, Bad, &output, &.{}, 0, "", .{}, .{ .mode = zerde.cbor.Mode.strict });
}
