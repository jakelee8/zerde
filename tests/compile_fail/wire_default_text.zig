//! A resumable read places a default too.
const std = @import("std");
const zerde = @import("zerde");

const Inner = struct {
    t: []const u8 = "\xff",
    pub const serde = .{ .deny_unknown_fields = true };
};

const Bad = struct {
    items: []const Inner,
    pub const serde = .{ .deny_unknown_fields = true };
};

test "read" {
    var output: [256]u8 = undefined;
    var decoder: zerde.wire.Resumable(Bad, .{}, .{ .mode = zerde.cbor.Mode.strict }) = .init(&output, 0);
    _ = try decoder.feed("");
}
