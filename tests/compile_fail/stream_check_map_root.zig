//! A sorted map at the root is one level, and the checked struct that is its value is the next, so `max_depth` = 2 reaches it.
const zerde = @import("zerde");

const Inner = struct {
    name: []const u8,
    pub const serde = .{ .deny_unknown_fields = true, .fields = .{ .name = .{ .max_len = 8 } } };
    pub fn check(self: Inner) !void {
        _ = self;
    }
};

test "stream decoder" {
    var decoder: zerde.wire.StreamResumable(zerde.SortedMap(Inner), .{}, .{ .mode = zerde.cbor.Mode.strict, .limits = .{ .max_string_len = 8, .max_items = 8, .max_depth = 2 } }) = undefined;
    var output: [8]u8 = undefined;
    decoder = .init(&output, 0);
}
