//! A recursive type whose lists have a `max_len` multiplies it once for each level, past any integer: without `max_items` no
//! limit bounds the arrays of its lists, so it has no size.
const zerde = @import("zerde");

const Tree = struct {
    kids: []const Tree,
    pub const serde = .{ .deny_unknown_fields = true, .fields = .{ .kids = .{ .max_len = 4 } } };
};

test "sizes" {
    _ = comptime zerde.wire.sizes(.resumable, Tree, .{}, .{ .mode = .strict });
}
