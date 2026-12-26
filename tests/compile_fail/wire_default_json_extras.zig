//! The extras of a default are an object that a write takes, in JSON too.
const std = @import("std");
const zerde = @import("zerde");

const Inner = struct {
    a: u8,
    rest: zerde.json.Raw,
    pub const serde = .{ .extras = "rest" };
};

const Bad = struct {
    inner: Inner = .{ .a = 1, .rest = .{ .bytes = "{\"a\":1}" } },
    pub const serde = .{ .deny_unknown_fields = true };
};

test "read" {
    var output: [256]u8 = undefined;
    _ = try zerde.wire.decode(zerde.json, Bad, &output, &.{}, 0, "", .{}, .{});
}
