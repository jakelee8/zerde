//! A resumable read reads CBOR.
const std = @import("std");
const zerde = @import("zerde");

const Wide = struct {
    x: f80,
    pub const serde = .{ .deny_unknown_fields = true };
};

test "read" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var decoder: zerde.resumable.Decoder(Wide, .{}, .{ .mode = zerde.cbor.Mode.strict }) = .init(.{}, arena.allocator());
    _ = try decoder.feed("");
}
