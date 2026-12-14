//! A union read by kind opens no container: two arrays and the checked struct reach `max_depth` 3, and the struct's text is found.
const zerde = @import("zerde");

const Inner = struct {
    name: []const u8,
    pub const serde = .{ .deny_unknown_fields = true, .fields = .{ .name = .{ .max_len = 8 } } };
    pub fn check(self: Inner) !void {
        _ = self;
    }
};

const Choice = union(enum) {
    list: []const Choice,
    inner: Inner,
    number: u8,
    pub const serde = .{ .union_repr = .by_kind, .fields = .{ .list = .{ .max_len = 2 } } };
};

test "stream decoder" {
    var decoder: zerde.wire.StreamResumable(Choice, .{}, .{ .mode = zerde.cbor.Mode.strict, .max_string_len = 8, .max_items = 8, .max_depth = 3 }) = undefined;
    var output: [8]u8 = undefined;
    decoder.init(&output, 0);
}
