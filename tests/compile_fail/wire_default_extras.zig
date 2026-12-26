//! The extras of a default are a map that a write takes.
const std = @import("std");
const zerde = @import("zerde");

const Inner = struct {
    a: u8,
    rest: zerde.cbor.Raw,
    pub const serde = .{ .extras = "rest" };
};

const Bad = struct {
    inner: Inner = .{ .a = 1, .rest = .{ .bytes = "\xa1\x61a\x01" } },
    pub const serde = .{ .deny_unknown_fields = true };
};

test "read" {
    var output: [256]u8 = undefined;
    _ = try zerde.wire.decode(zerde.cbor, Bad, &output, &.{}, 0, "", .{}, .{ .mode = zerde.cbor.Mode.strict });
}
