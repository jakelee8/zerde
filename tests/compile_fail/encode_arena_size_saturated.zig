//! `encodeArenaSize` has no size for lists whose `max_len`, multiplied once for each level of a recursion, is past any integer,
//! and no `max_items` states less.
const zerde = @import("zerde");

const Tree = struct {
    flags: []const bool,
    kids: []const Tree,
    pub const serde = .{ .deny_unknown_fields = true, .fields = .{ .flags = .{ .max_len = 8 }, .kids = .{ .max_len = 4 } } };
};

test "encodeArenaSize" {
    _ = comptime zerde.wire.encodeArenaSize(zerde.cbor, Tree, .{}, .{ .mode = .strict });
}
