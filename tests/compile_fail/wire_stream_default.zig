//! A span of a text under `StreamResumable` is a position in the stream, and a declared default is not in the stream.
const std = @import("std");
const zerde = @import("zerde");

const Named = struct {
    name: []const u8 = "anon",
    pub const serde = .{ .deny_unknown_fields = true };
};

test "stream resumable" {
    var decoder: zerde.wire.StreamResumable(Named, .{}, .{ .mode = zerde.cbor.Mode.strict }) = undefined;
    var output: [64]u8 = undefined;
    decoder = .init(&output, 0);
    _ = try decoder.feed("\xa0");
}
