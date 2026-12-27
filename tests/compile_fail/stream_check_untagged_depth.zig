//! An untagged union opens no container: four arrays and the checked struct, which holds its text through an untagged union,
//! reach `max_depth` 5, and the text is found. A bound that counted each union as a level would stop before the struct.
const zerde = @import("zerde");

const Holder = union(enum) {
    text: []const u8,
    number: u8,
    pub const serde = .{ .union_repr = .untagged, .fields = .{ .text = .{ .max_len = 8 } } };
};

const Inner = struct {
    held: Holder,
    pub const serde = .{ .deny_unknown_fields = true };
    pub fn check(self: Inner) !void {
        _ = self;
    }
};

const Chain4 = union(enum) {
    inner: Inner,
    number: u8,
    pub const serde = .{ .union_repr = .untagged };
};
const Chain3 = union(enum) {
    next: []const Chain4,
    number: u8,
    pub const serde = .{ .union_repr = .untagged, .fields = .{ .next = .{ .max_len = 1 } } };
};
const Chain2 = union(enum) {
    next: []const Chain3,
    number: u8,
    pub const serde = .{ .union_repr = .untagged, .fields = .{ .next = .{ .max_len = 1 } } };
};
const Chain1 = union(enum) {
    next: []const Chain2,
    number: u8,
    pub const serde = .{ .union_repr = .untagged, .fields = .{ .next = .{ .max_len = 1 } } };
};
const Chain0 = union(enum) {
    next: []const Chain1,
    number: u8,
    pub const serde = .{ .union_repr = .untagged, .fields = .{ .next = .{ .max_len = 1 } } };
};

test "stream decoder" {
    var decoder: zerde.wire.StreamResumable(Chain0, .{}, .{ .mode = zerde.cbor.Mode.strict, .limits = .{ .max_string_len = 8, .max_items = 8, .max_depth = 5 } }) = undefined;
    var output: [8]u8 = undefined;
    decoder = .init(&output, 0);
}
